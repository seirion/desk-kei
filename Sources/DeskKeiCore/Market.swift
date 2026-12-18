import Foundation

/// 장 시간 판단 (한국 시간 기준)
public enum MarketClock {
    static let calendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Seoul")!
        return cal
    }()

    public static func minutes(_ date: Date) -> Int {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return (c.hour ?? 0) * 60 + (c.minute ?? 0)
    }

    /// NXT 운영 시간: 08:00~09:00, 15:30~20:00
    public static func isNxtHour(_ date: Date = Date()) -> Bool {
        let m = minutes(date)
        return (m >= 8 * 60 && m < 9 * 60) || (m >= 15 * 60 + 30 && m < 20 * 60)
    }

    /// NXT 프리마켓: 08:00~08:50. 이 시간에는 관심종목이 NXT 가격만 보여 준다.
    public static func isNxtPremarket(_ date: Date = Date()) -> Bool {
        let m = minutes(date)
        return m >= 8 * 60 && m < 8 * 60 + 50
    }

    /// 정규장: 09:00~15:30
    public static func isRegularHour(_ date: Date = Date()) -> Bool {
        let m = minutes(date)
        return m >= 9 * 60 && m < 15 * 60 + 30
    }

    /// 정규장 종료 뒤 애프터마켓이 시작된 시각부터 자정까지(16:00~). 관심종목이 15:30 종가와 애프터 가격을 두 줄로 보여 주는 구간.
    public static func isAfterSession(_ date: Date = Date()) -> Bool {
        minutes(date) >= 16 * 60
    }

    /// KRX 애프터마켓: 16:00~20:00. 시장가 주문이 없고 지정가는 주문구분 41 을 쓴다.
    public static func isKrxAfterMarket(_ date: Date = Date()) -> Bool {
        let m = minutes(date)
        return m >= 16 * 60 && m < 20 * 60
    }

    /// 지정가 주문구분 코드. 애프터마켓에서는 00 대신 41.
    public static func limitOrderDivision(_ date: Date = Date()) -> String {
        isKrxAfterMarket(date) ? "41" : "00"
    }

    /// 시각 HHmmss (한국 시간)
    public static func timeString(_ date: Date = Date()) -> String {
        let c = calendar.dateComponents([.hour, .minute, .second], from: date)
        return String(format: "%02d%02d%02d", c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }

    /// "yyyyMMdd" (+ "HHmmss") 를 한국 시간 기준 Date 로. 시각이 없으면 그날 0시.
    static func date(fromYmd ymd: String, hhmmss: String = "000000") -> Date? {
        guard ymd.count == 8, hhmmss.count == 6,
              let y = Int(ymd.prefix(4)), let mo = Int(ymd.dropFirst(4).prefix(2)), let d = Int(ymd.suffix(2)),
              let h = Int(hhmmss.prefix(2)), let mi = Int(hhmmss.dropFirst(2).prefix(2)), let s = Int(hhmmss.suffix(2))
        else { return nil }
        return calendar.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi, second: s))
    }

    /// 오늘 날짜 yyyyMMdd (한국 시간)
    public static func todayString(_ date: Date = Date()) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}

/// 국내 주식 호가 단위
public func tickSize(_ price: Int) -> Int {
    switch price {
    case ..<2_000: return 1
    case ..<5_000: return 5
    case ..<20_000: return 10
    case ..<50_000: return 50
    case ..<100_000: return 100
    case ..<500_000: return 500
    default: return 1_000
    }
}

public func stepPrice(_ price: Int, up: Bool) -> Int {
    let tick = tickSize(price)
    return max(1, up ? price + tick : price - tick)
}

private let groupingFormatter: NumberFormatter = {
    let f = NumberFormatter()
    f.numberStyle = .decimal
    f.groupingSeparator = ","
    f.usesGroupingSeparator = true
    f.locale = Locale(identifier: "en_US")
    return f
}()

public func fmt(_ n: Int) -> String {
    groupingFormatter.string(from: NSNumber(value: n)) ?? String(n)
}

/// 소수 `decimals` 자리까지 천 단위 구분해 표시한다(`1,234.50`).
public func fmtDecimal(_ v: Double, decimals: Int) -> String {
    groupingFormatter.minimumFractionDigits = decimals
    groupingFormatter.maximumFractionDigits = decimals
    defer {
        groupingFormatter.minimumFractionDigits = 0
        groupingFormatter.maximumFractionDigits = 0
    }
    return groupingFormatter.string(from: NSNumber(value: v)) ?? String(v)
}

public func fmtSigned(_ n: Int) -> String {
    n > 0 ? "+\(fmt(n))" : fmt(n)
}

public func fmtRate(_ r: Double, signed: Bool = true) -> String {
    let s = String(format: "%.2f", abs(r))
    if !signed { return "\(s)%" }
    return "\(r > 0 ? "+" : r < 0 ? "-" : "")\(s)%"
}

/// 등락 표시 문자열: "+1,000 (+1.23%)"
public func formatChange(change: Int, sign: String, rate: Double?) -> (text: String, direction: PriceDirection) {
    let dir = priceDirection(sign: sign)
    if change == 0 { return ("0", .flat) }
    let prefix = dir == .up ? "+" : dir == .down ? "-" : ""
    var text = "\(prefix)\(fmt(abs(change)))"
    if let rate { text += " (\(prefix)\(String(format: "%.2f", abs(rate)))%)" }
    return (text, dir)
}

/// 체결 시각 HHMMSS → HH:MM:SS
public func formatOrderTime(_ t: String) -> String {
    guard t.count >= 6 else { return t }
    let chars = Array(t)
    return "\(String(chars[0..<2])):\(String(chars[2..<4])):\(String(chars[4..<6]))"
}

/// 거래량 축약 표시
public func formatVolume(_ v: Int) -> String {
    if v >= 1_000_000 { return String(format: "%.1fM", Double(v) / 1_000_000) }
    if v >= 1_000 { return String(format: "%.0fK", Double(v) / 1_000) }
    return fmt(v)
}
