import Foundation

/// 앱키(계좌)별로 1초 안에 보낸 요청 수를 세어 한도를 넘기지 않게 기다리는 장치.
/// 클라이언트는 호출할 때마다 새로 만들어지므로 한도는 클라이언트가 아니라 앱키 단위로 함께 센다.
actor RequestRateLimiter {
    static let shared = RequestRateLimiter()
    private var sent: [String: [UInt64]] = [:]

    private static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    /// 지난 1초 동안 `perSecond` 건 미만이 될 때까지 기다린 뒤 한 건을 센다.
    func wait(key: String, perSecond: Int) async {
        let window: UInt64 = 1_000_000_000
        while true {
            let t = Self.now()
            var stamps = (sent[key] ?? []).filter { t - $0 < window }
            if stamps.count < perSecond {
                stamps.append(t)
                sent[key] = stamps
                return
            }
            sent[key] = stamps
            // 가장 오래된 요청이 1초 창 밖으로 나갈 때까지
            let delay = window - (t - stamps[0]) + 1_000_000
            try? await Task.sleep(nanoseconds: delay)
        }
    }
}

/// 토큰이 없을 때 여러 호출이 동시에 들어와도 앱키마다 토큰 요청을 한 번만 보내게 한다.
/// 토큰 요청도 호출 한도에 들어가므로 호출 수만큼 요청하면 한도를 낭비하고 서버가 거절할 수 있다.
actor TokenRequestGate {
    static let shared = TokenRequestGate()
    private var inFlight: [String: Task<String, Error>] = [:]

    func token(key: String, fetch: @escaping () async throws -> String) async throws -> String {
        if let task = inFlight[key] { return try await task.value }
        let task = Task { try await fetch() }
        inFlight[key] = task
        defer { inFlight[key] = nil }
        return try await task.value
    }
}

/// 메리츠증권 Open API 클라이언트 (https://openapi.imeritz.com:9443).
/// 앱키에 계좌가 묶여 있어 요청에 계좌번호·비밀번호를 넣지 않는다(넣으면 오히려 실패한다).
/// 인증과 잔고, 주식 주문·정정·취소·주문내역·주문가능 조회를 지원한다.
///
/// 호출 한도(공지): REST 는 계좌(앱키) 하나당 초당 10건이며 모든 API 를 합산한다. 넘기면 EGW00200 으로 거절된다.
/// 실시간(WebSocket)은 HTS ID 하나당 2세션이고 세션당 구독은 체결가·호가를 합쳐 20건이다. 이 앱은 관심종목의 미국 종목 현재가에만 쓴다(`MeritzWebSocket`).
public final class MeritzClient: TradingBroker {
    public static let baseURL = URL(string: "https://openapi.imeritz.com:9443")!
    /// REST 초당 호출 한도 (앱키당)
    public static let maxRequestsPerSecond = 10
    private let limiterKey: String
    /// 서버 거래소 구분(주문·정정·취소): 01 KRX, 02 NXT, 03 SOR(메리츠가 고름)
    static let routedExchange = "03"
    static let maxPages = 10

    /// 성공으로 보는 응답 코드. 0001 주문 접수, 5762 다음 페이지 있음, 5766 조회 완료, 5820·5822 자료 없음.
    static let okCodes: Set<String> = ["0000", "0001", "5620", "5762", "5766", "5820", "5822"]
    /// 토큰이 무효가 됐다는 코드. 캐시를 버리고 한 번 다시 받는다.
    static let tokenDeadCodes: Set<String> = ["EGW00121", "EGW00123"]
    /// 초당 호출 한도 초과(앱키당 초당 10건)
    static let rateLimitCodes: Set<String> = ["EGW00200", "EGW00201"]

    let account: BrokerAccount
    private let session: URLSession
    private let tokens: BrokerTokenCache
    private let retryDelay: UInt64

    public init(account: BrokerAccount, session: URLSession = .shared, tokenStore: JSONStore = JSONStore("tokens.json"),
                retryDelayNanos: UInt64 = 250_000_000) {
        self.account = account
        self.session = session
        self.tokens = BrokerTokenCache(store: tokenStore, key: "meritz:" + String(account.appKey.prefix(12)))
        self.limiterKey = account.appKey
        self.retryDelay = retryDelayNanos
    }

    // MARK: 인증

    public func verify() async throws { _ = try await accessToken() }

    /// 저장된 토큰을 버린다. 서버가 무효라고 답했을 때 다음 요청에서 새로 받게 한다.
    func invalidateToken() { tokens.clear() }

    func accessToken() async throws -> String {
        guard account.hasCredentials else { throw KisError.notConfigured }
        if let t = tokens.load() { return t }
        return try await TokenRequestGate.shared.token(key: limiterKey) { [self] in
            if let t = tokens.load() { return t }
            return try await requestToken()
        }
    }

    private func requestToken() async throws -> String {
        await RequestRateLimiter.shared.wait(key: limiterKey, perSecond: Self.maxRequestsPerSecond)
        let (json, http) = try await BrokerHTTP.request(session: session, method: "POST", url: Self.baseURL.appendingPathComponent("oauth2/token"),
                                                       headers: [:], form: [
            "grant_type": "client_credentials",
            "client_id": account.appKey,
            "client_secret": account.appSecret,
            "scope": "login",
        ])
        guard http.statusCode == 200, let token = json["access_token"] as? String, !token.isEmpty else {
            let code = str(json["rsp_cd"]).isEmpty ? str(json["error"]) : str(json["rsp_cd"])
            let msg = Self.message(json).isEmpty ? str(json["error_description"]) : Self.message(json)
            let detail = [code, msg].filter { !$0.isEmpty }.joined(separator: " ")
            throw KisError(detail.isEmpty ? "메리츠 토큰 발급 실패: HTTP \(http.statusCode)" : "메리츠 토큰 오류: \(detail)", code: code)
        }
        let ttl = TimeInterval(BrokerNumber.int(json["expires_in"]))
        tokens.save(token, expiresAt: Date().addingTimeInterval(ttl > 0 ? ttl : 43_200))
        return token
    }

    /// 단말 MAC 주소 12자리(대문자 16진수). 서버는 값을 대조하지 않지만 헤더가 없으면 거절한다.
    static func macAddress() -> String {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return "000000000000" }
        defer { freeifaddrs(ifaddr) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            defer { p = cur.pointee.ifa_next }
            guard String(cString: cur.pointee.ifa_name) == "en0",
                  let addr = cur.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK) else { continue }
            return addr.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { dl -> String in
                let len = Int(dl.pointee.sdl_alen)
                guard len == 6 else { return "000000000000" }
                let nlen = Int(dl.pointee.sdl_nlen)
                return withUnsafePointer(to: &dl.pointee.sdl_data) { raw in
                    raw.withMemoryRebound(to: UInt8.self, capacity: nlen + len) { bytes in
                        (0..<6).map { String(format: "%02X", bytes[nlen + $0]) }.joined()
                    }
                }
            }
        }
        return "000000000000"
    }

    // MARK: 호출

    /// rsp_msg 와 rsp_sub_msg 를 함께 쓴다. 실제 조치 정보는 rsp_sub_msg 에 담긴다.
    static func message(_ body: [String: Any]) -> String {
        let main = str(body["rsp_msg"]).trimmingCharacters(in: .whitespaces)
        let sub = str(body["rsp_sub_msg"]).trimmingCharacters(in: .whitespaces)
        return [main, sub].filter { !$0.isEmpty }.joined(separator: " — ")
    }

    /// 한 번 호출하고 본문을 돌려준다. 오류는 HTTP 500 으로 오므로 상태코드가 아니라 rsp_cd 로 가른다.
    /// 토큰이 무효하면 버리고 새로 받아 한 번, 초당 한도를 넘으면 잠깐 쉬고 두 번까지 다시 시도한다.
    func call(method: String = "GET", path: String, query: [String: String] = [:], body: [String: Any]? = nil) async throws -> [String: Any] {
        var tokenRetried = false
        var rateRetries = 0
        while true {
            let token = try await accessToken()
            // 한도를 넘기기 전에 기다린다. 그래도 서버가 한도 초과로 답하면 아래에서 다시 시도한다.
            await RequestRateLimiter.shared.wait(key: limiterKey, perSecond: Self.maxRequestsPerSecond)
            let (json, http) = try await BrokerHTTP.request(
                session: session, method: method, url: Self.baseURL.appendingPathComponent(path), query: query,
                headers: ["authorization": "Bearer \(token)", "mac_address": Self.macAddress()], json: body)
            let code = str(json["rsp_cd"])
            if Self.tokenDeadCodes.contains(code), !tokenRetried {
                tokenRetried = true
                tokens.clear()
                continue
            }
            if Self.rateLimitCodes.contains(code), rateRetries < 2 {
                rateRetries += 1
                try? await Task.sleep(nanoseconds: retryDelay)
                continue
            }
            guard Self.okCodes.contains(code) else {
                let msg = Self.message(json)
                let fallback = "메리츠 요청 실패: HTTP \(http.statusCode)"
                throw KisError(msg.isEmpty ? fallback : "메리츠 오류: \(msg)", code: code)
            }
            return json
        }
    }

    /// 연속조회(tr_cont "1" + tr_cont_key)를 끝까지 따라가며 data 를 이어 붙인다.
    /// 키는 오른쪽 공백까지 그대로 보내야 하고, 같은 키가 다시 오면 멈춘다.
    func callPaged(path: String, query: [String: String]) async throws -> [[String: Any]] {
        var rows: [[String: Any]] = []
        var seen = Set<String>()
        var next: [String: String] = [:]
        for _ in 0..<Self.maxPages {
            let body = try await call(path: path, query: query.merging(next) { a, _ in a })
            rows += (body["data"] as? [[String: Any]]) ?? []
            let key = str(body["tr_cont_key"])
            guard str(body["tr_cont"]) == "1", !key.isEmpty, seen.insert(key).inserted else { break }
            next = ["tr_cont": "1", "tr_cont_key": key]
        }
        return rows
    }

    // MARK: 잔고

    public func balance() async throws -> (assets: [AssetItem], summary: AccountSummary) {
        // 계좌 평가(요약) + 종목별 평가. 국내주식과 해외주식이 섞여 내려오므로 국내분만 쓴다.
        let valuation = try await call(path: "accounts/v1/me/valuation")["data"] as? [String: Any] ?? [:]
        let rows = try await callPaged(path: "accounts/v1/me/holdings", query: ["nthn_rmnd_incu_yn": "N"])
        return Self.makeBalance(valuation: valuation, holdings: rows)
    }

    static func makeBalance(valuation v: [String: Any], holdings rows: [[String: Any]]) -> (assets: [AssetItem], summary: AccountSummary) {
        // 같은 종목이 잔고 유형(일반·신용)별로 여러 행으로 오면 합친다.
        struct Acc { var name = ""; var qty = 0; var purchase = 0; var eval = 0; var pnl = 0; var price = 0; var prev = 0 }
        var order: [String] = []
        var byCode: [String: Acc] = [:]
        for r in rows {
            let iscd = str(r["iscd"]).trimmingCharacters(in: .whitespaces)
            guard str(r["pros_trgt_cls_code"]) == "1", iscd.hasPrefix("A") else { continue }
            let qty = BrokerNumber.int(r["rmnd_qty"])
            guard qty > 0 else { continue }
            let code = iscd.removingPrefix("A")
            var a = byCode[code] ?? Acc()
            if byCode[code] == nil { order.append(code) }
            a.name = str(r["isnm"]).trimmingCharacters(in: .whitespaces)
            a.qty += qty
            a.purchase += BrokerNumber.int(r["byng_amt"])
            a.eval += BrokerNumber.int(r["vltn_amt"])
            a.pnl += BrokerNumber.int(r["vltn_prls_amt"])
            a.price = BrokerNumber.int(r["psnt_prc"])
            a.prev = BrokerNumber.int(r["prdy_last_prc"])
            byCode[code] = a
        }
        let assets: [AssetItem] = order.compactMap { code in
            guard let a = byCode[code] else { return nil }
            let change = a.prev > 0 && a.price > 0 ? a.price - a.prev : 0
            return AssetItem(
                code: code,
                nameKr: a.name,
                holdingQty: a.qty,
                purchaseAvgPrice: a.qty > 0 ? Double(a.purchase) / Double(a.qty) : 0,
                purchaseAmount: a.purchase,
                currentPrice: a.price,
                priceChange: change,
                priceChangeRate: a.prev > 0 ? Double(change) / Double(a.prev) * 100 : 0,
                evaluationAmount: a.eval,
                profitLossAmount: a.pnl,
                profitLossRate: a.purchase > 0 ? Double(a.pnl) / Double(a.purchase) * 100 : 0
            )
        }

        var summary = AccountSummary()
        summary.stockEvaluationAmount = BrokerNumber.int(v["mksc_vltn_amt"])
        summary.totalEvaluationAmount = BrokerNumber.int(v["aset_vltn_amt"])
        summary.netAssetAmount = BrokerNumber.int(v["vltn_amt"])
        summary.purchaseAmountTotal = BrokerNumber.int(v["byng_amt"])
        summary.profitLossTotal = summary.stockEvaluationAmount - summary.purchaseAmountTotal
        summary.depositAmount = BrokerNumber.int(v["d2_aft_tfam"])
        return (assets, summary)
    }

    // MARK: 주문

    /// 주문 본문. 종목코드는 시세와 달리 "A" + 6자리이고, 신규 주문에는 원주문이 없다.
    static func orderBody(code: String, qty: Int, price: Int, market: Bool, original: Int, whole: Bool, exchange: String) -> [String: Any] {
        [
            "iscd": "A" + code.removingPrefix("A"),
            "oder_unpr": market ? 0 : price,
            "odqt": qty,
            "oder_cls_code": market ? "05" : "01",
            "oder_cond_cls_code": "0",
            "orgl_oder_no": original,
            "whol_rctf_cncl_yn": whole ? "Y" : "N",
            "warn_cnfr_yn": "N",
            "exch_kind_code": exchange,
        ]
    }

    /// 주문 응답 판정. 응답 코드가 접수여도 경고(warn_cls_code 가 "0" 이 아님)면 주문이 접수되지 않은 것이다.
    static func acceptedOrder(_ body: [String: Any]) throws -> OrderResult {
        let data = body["data"] as? [String: Any] ?? [:]
        let warn = str(data["warn_cls_code"]).trimmingCharacters(in: .whitespaces)
        if !warn.isEmpty, warn != "0" {
            let msg = str(data["warn_msg"]).trimmingCharacters(in: .whitespaces)
            throw KisError("주문이 접수되지 않았습니다" + (msg.isEmpty ? "(경고 \(warn))." : ": \(msg)"), code: warn)
        }
        return OrderResult(orderNo: str(data["oder_no"]).trimmingCharacters(in: .whitespaces), time: MarketClock.timeString())
    }

    public func placeOrder(_ req: OrderRequest) async throws -> OrderResult {
        let body = Self.orderBody(code: req.code, qty: req.qty, price: req.price, market: req.type == .market,
                                  original: 0, whole: false, exchange: Self.routedExchange)
        let json = try await call(method: "POST", path: req.side == .buy ? "trading/v1/orders/buy" : "trading/v1/orders/sell", body: body)
        return try Self.acceptedOrder(json)
    }

    /// 거래소 코드. 주문내역 응답에 거래소가 없어 값을 모르면 SOR 로 보낸다.
    private func exchangeCode(_ exchange: String) -> String {
        switch exchange {
        case "KRX": return "01"
        case "NXT": return "02"
        default: return Self.routedExchange
        }
    }

    public func modify(_ item: DailyOrderItem, qty: Int, price: Int) async throws -> OrderResult {
        guard price > 0 else { throw KisError("정정할 단가를 입력해 주세요.") }
        guard qty > 0 else { throw KisError("정정할 수량을 입력해 주세요.") }
        let body = Self.orderBody(code: item.code, qty: qty, price: price, market: false,
                                  original: Int(item.orderNo) ?? 0, whole: qty >= item.remainQty,
                                  exchange: exchangeCode(item.exchange))
        let json = try await call(method: "POST", path: "trading/v1/orders/modify", body: body)
        return try Self.acceptedOrder(json)
    }

    public func cancel(_ item: DailyOrderItem) async throws -> OrderResult {
        let body = Self.orderBody(code: item.code, qty: item.remainQty, price: item.orderPrice, market: false,
                                  original: Int(item.orderNo) ?? 0, whole: true, exchange: exchangeCode(item.exchange))
        let json = try await call(method: "POST", path: "trading/v1/orders/cancel", body: body)
        return try Self.acceptedOrder(json)
    }

    /// 매수 가능 수량·금액(현금 기준). 시장가는 단가 0 으로 조회한다.
    public func buyableInfo(code: String, price: Int) async throws -> BuyableInfo? {
        let market = price == 0
        let json = try await call(path: "trading/v1/orders/estimate", query: [
            "iscd": "A" + code.removingPrefix("A"),
            "oder_unpr": String(market ? 0 : price),
            "oder_cls_code": market ? "05" : "01",
        ])
        let d = json["data"] as? [String: Any] ?? [:]
        return BuyableInfo(maxBuyQty: BrokerNumber.int(d["cash_oder_able_qty"]), buyableAmount: BrokerNumber.int(d["cash_oder_able_amt"]))
    }

    // MARK: 주문내역

    public func dailyOrders(_ filter: CcldFilter) async throws -> [DailyOrderItem] {
        let clsf: String
        switch filter {
        case .all: clsf = "0"
        case .executed: clsf = "1"
        case .pending: clsf = "2"
        }
        let rows = try await callPaged(path: "trading/v1/orders/history", query: [
            "oder_date": MarketClock.todayString(),
            "deal_cls_code": "0",
            "cntg_cls_code": clsf,
            "sort_stnd_code": "1",
        ])
        return Self.makeOrders(rows)
    }

    static let orderTypeNames: [String: String] = [
        "01": "지정가", "05": "시장가", "06": "조건부지정가", "12": "최유리지정가", "13": "최우선지정가",
        "61": "장전시간외", "71": "장후시간외", "81": "시간외단일가", "83": "스톱지정가", "84": "중간가",
    ]

    static func makeOrders(_ rows: [[String: Any]]) -> [DailyOrderItem] {
        rows.compactMap { o in
            // 취소 요청 행은 건너뛴다: 취소된 수량은 원주문 행(cncl_qty)에 나타난다.
            let kind = str(o["rctf_cncl_cls_code"])
            guard kind != "3" else { return nil }
            let orderQty = BrokerNumber.int(o["odqt"])
            let execQty = BrokerNumber.int(o["total_cntg_qty"])
            let remain = BrokerNumber.int(o["ncnt_qty"])
            let cancelQty = BrokerNumber.int(o["cncl_qty"])
            let avg = BrokerNumber.double(o["cntg_unpr"])
            let rejected = str(o["oder_pros_stat_cls_code"]) == "3"
            let canceled = cancelQty > 0 && remain == 0 && execQty < orderQty
            let status: String
            if rejected { status = "거부" }
            else if execQty > 0 { status = remain > 0 ? "일부체결" : "체결" }
            else if remain > 0 { status = kind == "2" ? "정정 미체결" : "미체결" }
            else if canceled { status = "취소" }
            else if BrokerNumber.int(o["rctf_qty"]) > 0 { status = "정정" }
            else { status = "접수" }
            let time = str(o["oder_pros_sta_time"]).trimmingCharacters(in: .whitespaces)
            let orderNo = String(BrokerNumber.int(o["oder_no"]))
            return DailyOrderItem(
                orderNo: orderNo,
                code: str(o["iscd"]).trimmingCharacters(in: .whitespaces).removingPrefix("A"),
                nameKr: str(o["kor_issu_abwr_name"]).trimmingCharacters(in: .whitespaces),
                side: str(o["deal_cls_code"]) == "2" ? .buy : .sell,
                orderQty: orderQty,
                orderPrice: BrokerNumber.int(o["oder_unpr"]),
                execQty: execQty,
                execAvgPrice: avg,
                execAmount: Int((avg * Double(execQty)).rounded()),
                remainQty: rejected ? 0 : remain,
                orderTime: String(time.prefix(6)),
                status: status,
                orderType: orderTypeNames[str(o["oder_cls_code"])] ?? "",
                exchange: "",
                canceled: canceled
            )
        }
    }
}
