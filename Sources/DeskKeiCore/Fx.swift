import Foundation

/// 원/달러 환율. 종목 코드 자리에 `code` 를 넣어 차트 화면에서 종목처럼 다룬다.
public enum FxSymbol {
    public static let code = "FX:USDKRW"
    public static let name = "원/달러"
    public static let pair = "USD/KRW"

    private static let keywords = ["원/달러", "원달러", "달러", "환율", "usd", "usdkrw", "usd/krw"]

    public static func matches(_ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        // 영문 한 글자는 미국 티커 검색으로 본다.
        guard !q.isEmpty, q.count > 1 || !q.allSatisfy(\.isASCII) else { return false }
        return keywords.contains { $0.hasPrefix(q) }
    }
}

public struct FxQuote: Equatable {
    public var price: Double
    /// 전일 대비와 등락률은 절댓값이고 방향은 `sign` 이다.
    public var change: Double
    public var sign: String
    public var rate: Double

    public init(price: Double, change: Double, sign: String, rate: Double) {
        self.price = price
        self.change = change
        self.sign = sign
        self.rate = rate
    }

    public var changeText: (text: String, direction: PriceDirection) {
        let direction = priceDirection(sign: sign)
        if change == 0 { return ("0.00 (0.00%)", .flat) }
        let prefix = direction == .up ? "+" : direction == .down ? "-" : ""
        return ("\(prefix)\(fmtDecimal(change, decimals: 2)) (\(prefix)\(String(format: "%.2f", rate))%)", direction)
    }

    static func parse(_ o: [String: Any]) -> FxQuote? {
        let price = BrokerNumber.double(o["ovrs_nmix_prpr"])
        guard price > 0 else { return nil }
        return FxQuote(price: price, change: abs(BrokerNumber.double(o["ovrs_nmix_prdy_vrss"])),
                       sign: str(o["prdy_vrss_sign"]), rate: abs(BrokerNumber.double(o["prdy_ctrt"])))
    }
}

extension KisClient {
    /// 원/달러 현재값. 같은 API 의 분봉 목록(`output2`)은 환율에는 비어 온다.
    public func usdKrwQuote() async throws -> FxQuote {
        let json = try await call(path: "/uapi/overseas-price/v1/quotations/inquire-time-indexchartprice", trId: "FHKST03030200", query: [
            "FID_COND_MRKT_DIV_CODE": "X",
            "FID_INPUT_ISCD": "FX@KRW",
            "FID_HOUR_CLS_CODE": "0",
            "FID_PW_DATA_INCU_YN": "Y",
        ])
        try check(json, fallback: "환율 조회 실패")
        guard let output = json["output1"] as? [String: Any], let quote = FxQuote.parse(output) else {
            throw KisError("환율 값이 없습니다.")
        }
        return quote
    }
}

/// 현재값을 모아 만드는 1분봉.
public enum FxCandles {
    public static let retention: TimeInterval = 7 * 24 * 3600
    /// 값이 이 시간 넘게 그대로면 장이 쉬는 것으로 보고 새 봉을 만들지 않는다.
    static let idleLimit: TimeInterval = 600

    /// 새 값을 반영한다. 봉이 새로 생기면 true.
    @discardableResult
    public static func apply(price: Double, at date: Date, unchangedFor: TimeInterval, to bars: inout [Candle]) -> Bool {
        let minute = Int(date.timeIntervalSince1970) / 60 * 60_000
        if var last = bars.last, last.timestamp >= minute {
            guard last.timestamp == minute else { return false }
            last.high = max(last.high, price)
            last.low = min(last.low, price)
            last.close = price
            bars[bars.count - 1] = last
            return false
        }
        if let last = bars.last, last.close == price, unchangedFor > idleLimit { return false }
        bars.append(Candle(timestamp: minute, open: price, high: price, low: price, close: price, volume: 0))
        let oldest = minute - Int(retention) * 1000
        bars.removeAll { $0.timestamp < oldest }
        return true
    }
}
