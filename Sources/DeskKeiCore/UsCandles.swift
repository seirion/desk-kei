import Foundation

/// 미국 종목 차트용 봉. 메리츠 해외 분봉·일봉 응답을 `Candle` 로 바꾸고 주봉·월봉을 만든다.
///
/// 응답의 특성(AAPL 실측):
/// - 분봉의 `korea_date`/`korea_hour` 는 봉이 **끝나는** 한국 시각이다(개장 체결이 09:30 ET 가 아니라 09:31 ET 행에 들어 있다).
/// - 분봉에는 야간거래(20:00~04:00 ET)도 섞여 오는데, 거래일이 다르고 거래가 드물어 04:00~20:00 ET 만 쓴다.
/// - 확장시간 봉의 고가·저가에 주변과 동떨어진 값이 섞여 있다(전일 종가나 5% 넘게 벗어난 값).
public enum UsCandleSeries {
    private static var calendar: Calendar { UsMarketClock.calendar }

    /// 분봉 응답 행(최신순)을 시간순 봉으로. `seconds` 는 봉 간격.
    static func minuteCandles(from rows: [[String: Any]], seconds: Int) -> [Candle] {
        let cal = calendar
        let candles: [Candle] = rows.compactMap { r in
            guard let end = MarketClock.date(fromYmd: str(r["korea_date"]), hhmmss: str(r["korea_hour"])) else { return nil }
            let start = end.addingTimeInterval(-Double(seconds))
            let c = cal.dateComponents([.hour, .minute], from: start)
            guard let h = c.hour, let m = c.minute,
                  (UsMarketClock.startMinute..<UsMarketClock.endMinute).contains(h * 60 + m) else { return nil }
            return candle(timestamp: start, row: r, open: "oprc", high: "hprc", low: "lprc", close: "prpr", volume: "cntg_vol")
        }
        return sanitize(CandleSeries.merge(candles), minutes: max(seconds / 60, 1))
    }

    /// 일봉 응답 행을 시간순 봉으로. 시각은 그날 동부시간 자정이다.
    static func dayCandles(from rows: [[String: Any]]) -> [Candle] {
        let cal = calendar
        let candles: [Candle] = rows.compactMap { r in
            let ymd = str(r["date"])
            guard ymd.count == 8, let y = Int(ymd.prefix(4)), let m = Int(ymd.dropFirst(4).prefix(2)), let d = Int(ymd.suffix(2)),
                  let day = cal.date(from: DateComponents(year: y, month: m, day: d)) else { return nil }
            return candle(timestamp: day, row: r, open: "oprc", high: "hprc", low: "lprc", close: "prpr", volume: "acml_vol")
        }
        return CandleSeries.merge(candles)
    }

    private static func candle(timestamp: Date, row r: [String: Any], open: String, high: String, low: String,
                               close: String, volume: String) -> Candle? {
        let c = BrokerNumber.double(r[close])
        guard c > 0 else { return nil }
        var o = BrokerNumber.double(r[open])
        if o <= 0 { o = c }
        let h = max(BrokerNumber.double(r[high]), o, c)
        var l = BrokerNumber.double(r[low])
        if l <= 0 { l = min(o, c) }
        return Candle(timestamp: Int(timestamp.timeIntervalSince1970 * 1000), open: o, high: h, low: min(l, o, c), close: c,
                      volume: Int(BrokerNumber.double(r[volume])))
    }

    /// 주변 봉이 간 적 없는 가격까지 뻗은 꼬리를 잘라낸다. 이 봉과 앞뒤 봉의 시가·종가에서 봉 간격에 비례한 폭
    /// (1분 0.25%, 60분 약 1.9%)을 넘는 고가·저가는 그 폭까지만 인정한다. `candles` 는 시간순이어야 한다.
    public static func sanitize(_ candles: [Candle], minutes: Int) -> [Candle] {
        let tolerance = 0.0025 * Double(max(minutes, 1)).squareRoot()
        return candles.indices.map { i in
            var c = candles[i]
            var seen = [c.open, c.close]
            if i > 0 { seen.append(candles[i - 1].close) }
            if i + 1 < candles.count { seen.append(candles[i + 1].open) }
            c.high = min(c.high, seen.max()! * (1 + tolerance))
            c.low = max(c.low, seen.min()! * (1 - tolerance))
            return c
        }
    }

    /// 일봉을 주봉(월요일 시작)·월봉으로 합친다. 동부시간 기준이다.
    public static func aggregate(days: [Candle], period: ChartPeriod) -> [Candle] {
        let component: Calendar.Component
        switch period {
        case .week: component = .weekOfYear
        case .month: component = .month
        default: return days
        }
        let cal = calendar
        var result: [Candle] = []
        for day in days {
            let date = Date(timeIntervalSince1970: Double(day.timestamp) / 1000)
            guard let start = cal.dateInterval(of: component, for: date)?.start else { continue }
            let bucket = Int(start.timeIntervalSince1970 * 1000)
            if var last = result.last, last.timestamp == bucket {
                last.high = max(last.high, day.high)
                last.low = min(last.low, day.low)
                last.close = day.close
                last.volume += day.volume
                result[result.count - 1] = last
            } else {
                result.append(Candle(timestamp: bucket, open: day.open, high: day.high, low: day.low, close: day.close, volume: day.volume))
            }
        }
        return result
    }

    /// 연속조회 키에 쓰는 동부시간 `yyyyMMddHHmmss`
    static func easternStamp(_ date: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d%02d%02d%02d%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }
}

extension MeritzClient {
    /// 분봉(`minutes` 분 간격). `before` 가 있으면 그 시각(봉 시작) 앞쪽부터, 없으면 지금부터 과거로.
    /// 한 쪽이 40봉이라 `pages` 쪽까지 이어 받고, 더 과거가 남았는지를 함께 돌려준다.
    /// 시간순이며 04:00~20:00(동부) 봉만 담는다.
    public func usMinuteCandles(_ s: UsSymbol, minutes: Int, before: Date? = nil, pages: Int = 6) async throws -> (candles: [Candle], more: Bool) {
        var rows: [[String: Any]] = []
        // 연속조회 키는 `0000` + 다음 쪽 첫 봉의 끝 시각(동부)이다. 가장 오래된 봉의 시작이 그 앞 봉의 끝이다.
        var key = before.map { "0000" + UsCandleSeries.easternStamp($0) }
        var seen = Set<String>()
        var more = true
        for _ in 0..<pages {
            var extra = ["hour_cls_code": String(minutes * 60)]
            if let key { extra["tr_cont"] = "1"; extra["tr_cont_key"] = key }
            let body = try await usCall(path: "market/v1/overseas/candles/minutes", s, extra: extra)
            let data = (body["data"] as? [[String: Any]]) ?? []
            rows += data
            let next = str(body["tr_cont_key"])
            more = str(body["tr_cont"]) == "1" && !next.isEmpty && !data.isEmpty
            guard more, seen.insert(next).inserted else { break }
            key = next
        }
        var candles = UsCandleSeries.minuteCandles(from: rows, seconds: minutes * 60)
        if let before { candles = candles.filter { $0.timestamp < Int(before.timeIntervalSince1970 * 1000) } }
        return (candles, more)
    }

    /// 일봉. 기본은 상장 이후 전부(2016년부터 보관, 한 번에 2천여 봉)이고, `latestOnly` 면 최근 40봉만 받는다.
    /// 수정주가(분할 반영)이며 오늘 진행 중인 봉도 온다.
    public func usDayCandles(_ s: UsSymbol, latestOnly: Bool = false) async throws -> [Candle] {
        var extra = ["mod_stpr_cls_code": "0"]
        if !latestOnly {
            extra["from"] = "19800101"
            extra["to"] = String(UsCandleSeries.easternStamp(Date()).prefix(8))
        }
        var rows: [[String: Any]] = []
        var seen = Set<String>()
        for _ in 0..<(latestOnly ? 1 : 5) {
            let body = try await usCall(path: "market/v1/overseas/candles/days", s, extra: extra)
            rows += (body["data"] as? [[String: Any]]) ?? []
            let key = str(body["tr_cont_key"])
            guard str(body["tr_cont"]) == "1", !key.isEmpty, seen.insert(key).inserted else { break }
            extra["tr_cont"] = "1"
            extra["tr_cont_key"] = key
        }
        return UsCandleSeries.dayCandles(from: rows)
    }
}
