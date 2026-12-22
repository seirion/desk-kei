import Foundation

/// 미국 종목. 거래소는 메리츠 해외시세의 구분(OQ 나스닥 · NY 뉴욕 · AX 아멕스)을 쓴다.
public struct UsSymbol: Hashable {
    public static let exchanges = ["OQ", "NY", "AX"]

    public let exchange: String
    public let symbol: String

    public init(exchange: String, symbol: String) {
        self.exchange = exchange
        self.symbol = symbol
    }

    /// 관심종목 파일에 적는 코드. 국내 종목 코드와 섞이지 않도록 거래소를 앞에 붙인다. 예: `OQ:AAPL`
    public var code: String { "\(exchange):\(symbol)" }

    /// `code` 를 되돌린다. 국내 종목 코드처럼 형식이 다르면 nil.
    public init?(code: String) {
        let parts = code.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, Self.exchanges.contains(String(parts[0])), !parts[1].isEmpty else { return nil }
        self.init(exchange: String(parts[0]), symbol: String(parts[1]))
    }

    /// 시세 API 에 보내는 심볼. 마스터의 클래스 구분 `/` 는 API 에서 `.` 이다(BRK/B → BRK.B).
    public var apiSymbol: String { symbol.replacingOccurrences(of: "/", with: ".") }

    public var exchangeName: String {
        switch exchange {
        case "OQ": return "나스닥"
        case "NY": return "뉴욕"
        case "AX": return "아멕스"
        default: return exchange
        }
    }
}

/// 미국 종목 마스터의 한 종목
public struct UsStockInfo: Codable, Equatable {
    public var exchange: String
    public var symbol: String
    public var nameKr: String
    public var nameEn: String
    public var isEtf: Bool

    public init(exchange: String, symbol: String, nameKr: String, nameEn: String, isEtf: Bool) {
        self.exchange = exchange
        self.symbol = symbol
        self.nameKr = nameKr
        self.nameEn = nameEn
        self.isEtf = isEtf
    }

    public var us: UsSymbol { UsSymbol(exchange: exchange, symbol: symbol) }
}

/// KIS 해외 종목 마스터 파일(나스닥·뉴욕·아멕스) 다운로드·파싱·캐시. 종목 검색에만 쓴다.
///
/// - URL: https://new.real.download.dws.co.kr/common/master/{nas|nys|ams}mst.cod.zip (국내 마스터와 같은 곳)
/// - CP949, 탭으로 나뉜 한 줄이 한 종목: [2] 거래소, [4] 심볼, [6] 한글명, [7] 영문명, [8] 종류(1 지수 2 주식 3 ETF 4 워런트)
public enum UsMaster {
    struct Cache: Codable {
        var timestamp: Date
        var stocks: [UsStockInfo]
    }

    /// 캐시를 다시 받는 간격
    static let maxAge: TimeInterval = 24 * 3600

    static let files: [(file: String, exchange: String)] = [("nasmst.cod.zip", "OQ"), ("nysmst.cod.zip", "NY"), ("amsmst.cod.zip", "AX")]

    /// 하루 안에 받은 캐시가 있으면 그대로 쓰고, 아니면 새로 받는다. 새로 받지 못하면 오래된 캐시로 대신한다(`force` 면 오류).
    public static func load(store: JSONStore = JSONStore("us_master.json"), now: Date = Date(),
                            force: Bool = false) async throws -> [UsStockInfo] {
        let cache = store.load(Cache.self)
        if !force, let cache, now.timeIntervalSince(cache.timestamp) < maxAge { return cache.stocks }
        do {
            var all: [UsStockInfo] = []
            for (file, exchange) in files { all += try await download(file: file, exchange: exchange) }
            guard !all.isEmpty else { throw KisError("미국 종목 마스터가 비어 있습니다.") }
            store.save(Cache(timestamp: now, stocks: all))
            return all
        } catch {
            if !force, let cache { return cache.stocks }
            throw error
        }
    }

    public static func cachedAt(store: JSONStore = JSONStore("us_master.json")) -> Date? {
        store.load(Cache.self)?.timestamp
    }

    static func download(file: String, exchange: String) async throws -> [UsStockInfo] {
        let url = URL(string: "\(StockMaster.baseURL)/\(file)")!
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw KisError("미국 종목 마스터 다운로드 실패: \(http.statusCode)")
        }
        return parse(cod: try StockMaster.unzipFirst(data), exchange: exchange)
    }

    /// 주식(2)과 ETF(3)만 남긴다. 지수·워런트와 심볼이 빈 줄은 건너뛴다.
    static func parse(cod: Data, exchange: String) -> [UsStockInfo] {
        var result: [UsStockInfo] = []
        for line in StockMaster.decodeCP949(cod).split(whereSeparator: \.isNewline) {
            let c = line.split(separator: "\t", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard c.count > 8, !c[4].isEmpty, c[8] == "2" || c[8] == "3" else { continue }
            result.append(UsStockInfo(exchange: exchange, symbol: c[4], nameKr: c[6], nameEn: c[7], isEtf: c[8] == "3"))
        }
        return result
    }

    /// 심볼·한글명·영문명 검색. 심볼이 같으면 먼저, 이름이 같으면 그다음, 심볼로 시작하면, 이름으로 시작하면, 포함하면 마지막이다.
    /// 같은 순위에서는 주식이 ETF 보다 앞이고 심볼이 짧은 것이 앞이다.
    public static func search(_ stocks: [UsStockInfo], query: String, limit: Int) -> [UsStockInfo] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return [] }
        var scored: [(rank: Int, info: UsStockInfo)] = []
        for s in stocks {
            let sym = s.us.apiSymbol.lowercased()
            let kr = s.nameKr.lowercased(), en = s.nameEn.lowercased()
            let rank: Int
            if sym == q { rank = 0 }
            else if kr == q || en == q { rank = 1 }
            else if sym.hasPrefix(q) { rank = 2 }
            else if kr.hasPrefix(q) || en.hasPrefix(q) { rank = 3 }
            else if kr.contains(q) || en.contains(q) || sym.contains(q) { rank = 4 }
            else { continue }
            scored.append((rank, s))
        }
        scored.sort {
            if $0.rank != $1.rank { return $0.rank < $1.rank }
            if $0.info.isEtf != $1.info.isEtf { return !$0.info.isEtf }
            if $0.info.symbol.count != $1.info.symbol.count { return $0.info.symbol.count < $1.info.symbol.count }
            return $0.info.symbol < $1.info.symbol
        }
        return scored.prefix(limit).map(\.info)
    }
}

/// 미국 종목 현재가
public struct UsQuote: Equatable {
    public var price: Double
    public var prevClose: Double
    /// 전일 대비(부호 있음)
    public var change: Double
    /// 전일 대비율 %(부호 있음)
    public var rate: Double
    public var sign: String
    public var currency: String
    public var nameKr: String
    /// 가격과 등락이 주간거래 값인지
    public var daytime: Bool

    public init(price: Double, prevClose: Double = 0, change: Double = 0, rate: Double = 0,
                sign: String = "3", currency: String = "USD", nameKr: String = "", daytime: Bool = false) {
        self.price = price
        self.prevClose = prevClose
        self.change = change
        self.rate = rate
        self.sign = sign
        self.currency = currency
        self.nameKr = nameKr
        self.daytime = daytime
    }

    public var direction: PriceDirection { priceDirection(sign: sign) }

    /// 해외 현재가 응답의 `data`. 없는 종목은 오류 없이 심볼이 비고 값이 0 으로 오므로 nil 로 돌린다.
    static func parse(_ d: [String: Any]) -> UsQuote? {
        let price = BrokerNumber.double(d["prpr"])
        guard !str(d["iscd"]).isEmpty, price > 0 else { return nil }
        return UsQuote(price: price,
                       prevClose: BrokerNumber.double(d["prdy_clpr"]),
                       change: BrokerNumber.double(d["prdy_vrss"]),
                       rate: BrokerNumber.double(d["prdy_ctrt"]),
                       sign: str(d["prdy_vrss_sign"]).isEmpty ? "3" : str(d["prdy_vrss_sign"]),
                       currency: str(d["crnc_code"]).isEmpty ? "USD" : str(d["crnc_code"]),
                       nameKr: str(d["kor_isnm"]))
    }
}

/// 1일 선차트의 한 점. minute 은 봉이 시작하는 시각으로, 미국 동부시간 자정부터의 분.
public struct UsBar: Equatable {
    public var minute: Int
    public var price: Double
    public init(minute: Int, price: Double) {
        self.minute = minute
        self.price = price
    }
}

public enum UsMarketClock {
    public enum Session { case premarket, regular, after, closed }

    public static let newYork = TimeZone(identifier: "America/New_York")!
    public static let seoul = TimeZone(identifier: "Asia/Seoul")!

    /// 차트의 가로축: 프리마켓 시작(04:00) ~ 애프터마켓 종료(20:00), 동부시간
    public static let startMinute = 4 * 60
    public static let endMinute = 20 * 60
    public static let regularOpen = 9 * 60 + 30
    public static let regularClose = 16 * 60

    /// 동부시간 달력. 주는 월요일에 시작한다.
    static var calendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = newYork
        cal.firstWeekday = 2
        return cal
    }

    /// 주간거래(한국 낮)가 열리는 시간대: 동부시간 20:00~04:00 중 다음 날이 평일인 밤. 공휴일은 구분하지 않는다.
    public static func isDaytime(_ now: Date = Date()) -> Bool {
        let c = calendar.dateComponents([.weekday, .hour, .minute], from: now)
        guard let wd = c.weekday, let h = c.hour, let m = c.minute else { return false }
        let minute = h * 60 + m
        if minute >= endMinute { return (1...5).contains(wd) }   // 일~목 저녁
        if minute < startMinute { return (2...6).contains(wd) }  // 월~금 새벽
        return false
    }

    /// 동부시간 기준 평일의 프리·정규·애프터 구간. 공휴일은 구분하지 않는다.
    public static func session(_ now: Date = Date()) -> Session {
        let c = calendar.dateComponents([.weekday, .hour, .minute], from: now)
        guard let wd = c.weekday, (2...6).contains(wd), let h = c.hour, let m = c.minute else { return .closed }
        let minute = h * 60 + m
        switch minute {
        case startMinute..<regularOpen: return .premarket
        case regularOpen..<regularClose: return .regular
        case regularClose..<endMinute: return .after
        default: return .closed
        }
    }

    /// 한국 날짜·시각(`20261216`, `201000`)을 동부시간의 (날짜 `yyyyMMdd`, 자정부터의 분)으로 바꾼다.
    static func easternTime(koreaDate: String, koreaHour: String) -> (day: String, minute: Int)? {
        guard koreaDate.count == 8, koreaHour.count == 6,
              let y = Int(koreaDate.prefix(4)), let mo = Int(koreaDate.dropFirst(4).prefix(2)), let d = Int(koreaDate.suffix(2)),
              let h = Int(koreaHour.prefix(2)), let mi = Int(koreaHour.dropFirst(2).prefix(2)) else { return nil }
        var kst = Calendar(identifier: .gregorian)
        kst.timeZone = seoul
        guard let date = kst.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi)) else { return nil }
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        guard let ey = c.year, let em = c.month, let ed = c.day, let eh = c.hour, let emin = c.minute else { return nil }
        return (String(format: "%04d%02d%02d", ey, em, ed), eh * 60 + emin)
    }
}

extension UsBar {
    /// 분봉 응답 행(최신순)에서 가장 최근 거래일의 04:00~20:00(동부) 봉만 시간순으로 돌려준다.
    /// 그 앞의 야간거래(20:00~04:00)는 거래일이 달라 누적거래량이 이어지지 않으므로 뺀다.
    /// 응답의 시각은 봉이 끝나는 시각이라 `minutes` 만큼 빼서 봉 시작 시각으로 쓴다.
    static func bars(from rows: [[String: Any]], minutes: Int = 10) -> [UsBar] {
        let points: [(day: String, minute: Int, price: Double)] = rows.compactMap { r in
            guard let t = UsMarketClock.easternTime(koreaDate: str(r["korea_date"]), koreaHour: str(r["korea_hour"])) else { return nil }
            let price = BrokerNumber.double(r["prpr"])
            return price > 0 ? (t.day, t.minute - minutes, price) : nil
        }
        guard let day = points.map(\.day).max() else { return [] }
        var byMinute: [Int: Double] = [:]
        for p in points where p.day == day && (UsMarketClock.startMinute..<UsMarketClock.endMinute).contains(p.minute) {
            byMinute[p.minute] = p.price
        }
        return byMinute.keys.sorted().map { UsBar(minute: $0, price: byMinute[$0]!) }
    }

    /// 수집을 더 이어 갈지: 받은 행 중 가장 오래된 것이 최근 거래일의 04:00 보다 앞서면 충분하다.
    static func coversSessionStart(_ rows: [[String: Any]], minutes: Int = 10) -> Bool {
        let times = rows.compactMap { UsMarketClock.easternTime(koreaDate: str($0["korea_date"]), koreaHour: str($0["korea_hour"])) }
        guard let newest = times.map(\.day).max() else { return true }
        return times.contains { $0.day < newest || ($0.day == newest && $0.minute - minutes < UsMarketClock.startMinute) }
    }
}

extension MeritzClient {
    /// 해외 현재가(프리·애프터 포함). 실시간 시세 권한이 없으면 지연 시세로 다시 시도한다.
    public func usQuote(_ s: UsSymbol) async throws -> UsQuote {
        let body = try await usCall(path: "market/v1/overseas/prices", s, extra: [:])
        guard let quote = UsQuote.parse((body["data"] as? [String: Any]) ?? [:]) else {
            throw KisError("미국 종목 시세를 찾지 못했습니다: \(s.symbol)")
        }
        return quote
    }

    /// 화면에 보일 현재가. 주간거래 시간대에 주간장이 열려 있으면 주간거래 가격과 등락을, 아니면 일반 현재가를 돌려준다.
    /// `base` 는 이미 받아 둔 시세로, 주간거래 동안 이름·전일 종가를 다시 조회하지 않으려고 넘긴다.
    public func usCurrentQuote(_ s: UsSymbol, base: UsQuote? = nil, now: Date = Date()) async throws -> UsQuote {
        if UsMarketClock.isDaytime(now), let tick = try? await usDaytimeTick(s) {
            if let base { return base.applying(tick) }
            return try await usQuote(s).applying(tick)
        }
        return try await usQuote(s)
    }

    /// 주간거래 현재가. 주간장이 아니거나(`dytm_mkt_yn` ≠ 1) 값이 없으면 nil.
    func usDaytimeTick(_ s: UsSymbol) async throws -> UsTick? {
        let body = try await usCall(path: "market/v1/overseas/prices/daytime", s, extra: [:])
        return UsTick.daytime((body["data"] as? [String: Any]) ?? [:], symbol: s)
    }

    /// 오늘(최근 거래일) 10분봉 종가를 시간순으로. 한 페이지가 40봉이라 프리마켓 시작까지 3~4쪽을 받는다.
    public func usBars(_ s: UsSymbol) async throws -> [UsBar] {
        var rows: [[String: Any]] = []
        var next: [String: String] = [:]
        var seenKeys = Set<String>()
        for _ in 0..<5 {
            let body = try await usCall(path: "market/v1/overseas/candles/minutes", s, extra: ["hour_cls_code": "600"].merging(next) { a, _ in a })
            rows += (body["data"] as? [[String: Any]]) ?? []
            let key = str(body["tr_cont_key"])
            guard str(body["tr_cont"]) == "1", !key.isEmpty, seenKeys.insert(key).inserted, !UsBar.coversSessionStart(rows) else { break }
            next = ["tr_cont": "1", "tr_cont_key": key]
        }
        return UsBar.bars(from: rows)
    }

    func usCall(path: String, _ s: UsSymbol, extra: [String: String]) async throws -> [String: Any] {
        func query(_ realtime: String) -> [String: String] {
            ["mrkt_div_code": "OV", "mrkt_cls_code": s.exchange, "iscd": s.apiSymbol, "dely_rltm_cls_code": realtime].merging(extra) { a, _ in a }
        }
        do { return try await call(path: path, query: query("0")) }
        catch let e as KisError where !e.isTokenError { return try await call(path: path, query: query("1")) }
    }
}

private let usdFormatter: NumberFormatter = {
    let f = NumberFormatter()
    f.numberStyle = .decimal
    f.usesGroupingSeparator = true
    f.locale = Locale(identifier: "en_US")
    return f
}()

/// 달러 가격 표시. 소수 둘째 자리까지, 1달러 미만 종목은 넷째 자리까지: `$1,234.56`, `$0.4321`
public func fmtUsd(_ v: Double) -> String {
    let digits = abs(v) < 1 ? 4 : 2
    usdFormatter.minimumFractionDigits = digits
    usdFormatter.maximumFractionDigits = digits
    return "$" + (usdFormatter.string(from: NSNumber(value: v)) ?? String(v))
}

extension UsQuote {
    /// 등락 표시 문자열: `+1.30 (+0.40%)`. 변동이 없으면 `0.00`.
    public var changeText: (text: String, direction: PriceDirection) {
        let dir = direction
        if change == 0 || dir == .flat { return ("0.00", .flat) }
        let prefix = dir == .up ? "+" : "-"
        let digits = price < 1 ? 4 : 2
        return ("\(prefix)\(String(format: "%.\(digits)f", abs(change))) (\(prefix)\(String(format: "%.2f", abs(rate)))%)", dir)
    }
}
