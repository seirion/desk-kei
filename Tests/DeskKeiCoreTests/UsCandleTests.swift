import Testing
import Foundation
@testable import DeskKeiCore

@Suite struct UsCandleTests {
    private func minuteRow(_ date: String, _ hour: String, o: String, h: String, l: String, c: String, v: Int = 100) -> [String: Any] {
        ["korea_date": date, "korea_hour": hour, "oprc": o, "hprc": h, "lprc": l, "prpr": c, "cntg_vol": v]
    }

    private func dayRow(_ date: String, _ o: Double, _ h: Double, _ l: Double, _ c: Double, _ v: Int) -> [String: Any] {
        ["date": date, "oprc": String(o), "hprc": String(h), "lprc": String(l), "prpr": String(c), "acml_vol": v]
    }

    private func stamp(_ c: Candle) -> String {
        UsCandleSeries.easternStamp(Date(timeIntervalSince1970: Double(c.timestamp) / 1000))
    }

    @Test func minuteLabelIsTheEndOfTheBar() {
        // 한국 21:33 1분봉은 동부 07:32 에 시작한다(겨울).
        let one = UsCandleSeries.minuteCandles(from: [minuteRow("20261218", "213300", o: "329.7104", h: "329.7399", l: "329.6168", c: "329.7399", v: 69)], seconds: 60)
        #expect(one.count == 1 && stamp(one[0]) == "20261218073200")
        #expect(one[0].open == 329.7104 && one[0].volume == 69)
        // 개장 체결(09:30 ET)은 한국 23:31 행에 들어 있고 09:30 시작 봉이다.
        let open = UsCandleSeries.minuteCandles(from: [minuteRow("20261201", "233100", o: "350.93", h: "351.27", l: "348.45", c: "348.55", v: 868342)], seconds: 60)
        #expect(stamp(open[0]) == "20261201093000")
    }

    @Test func overnightSessionIsDropped() {
        let rows = ["100000", "110000", "170000", "180000", "190000"].map { minuteRow("20261218", $0, o: "330", h: "331", l: "329", c: "330.5") }
        // 1시간봉: 한국 10:00 행은 동부 19:00 시작(남김), 11:00~18:00 행은 20:00~03:00 시작(뺌), 19:00 행은 04:00 시작(남김)
        #expect(UsCandleSeries.minuteCandles(from: rows, seconds: 3600).map(stamp) == ["20261217190000", "20261218040000"])
    }

    @Test func sanitizeTrimsWicksNoNeighborTraded() {
        // 저가에 전일 종가(328.73)가 섞인 1분봉
        let minutes = UsCandleSeries.minuteCandles(from: [
            minuteRow("20261218", "210200", o: "329.9000", h: "330.2682", l: "329.8100", c: "330.0000"),
            minuteRow("20261218", "210100", o: "330.3600", h: "330.4000", l: "328.7300", c: "329.9100"),
            minuteRow("20261218", "210000", o: "330.3255", h: "330.4344", l: "330.1500", c: "330.1900"),
        ], seconds: 60)
        #expect(minutes[1].low > 329.0 && minutes[1].low <= 329.91)
        #expect(minutes[0].low == 330.15 && minutes[2].high == 330.2682)
        // 고가가 348.51 로 찍힌 1시간봉(주변 가격은 약 328)
        let hours = UsCandleSeries.minuteCandles(from: [
            minuteRow("20261218", "080000", o: "328.50", h: "329.70", l: "328.36", c: "329.5044"),
            minuteRow("20261218", "070000", o: "328.73", h: "348.51", l: "326.48", c: "328.40"),
            minuteRow("20261218", "060000", o: "328.82", h: "329.115", l: "327.47", c: "328.67"),
        ], seconds: 3600)
        #expect(hours[1].high < 336 && hours[1].high >= 328.73)
        #expect(hours[1].low == 326.48)
    }

    @Test func weeksStartOnMondayAndMonthsOnTheFirst() {
        let days = UsCandleSeries.dayCandles(from: [
            dayRow("20261221", 15, 16, 14, 15.5, 100),
            dayRow("20261218", 14, 15, 13, 14.5, 10),
            dayRow("20261217", 13, 14.5, 12, 14, 20),
            dayRow("20261214", 10, 13.5, 9, 13, 30),
            dayRow("20261201", 9, 10, 8, 9.5, 5),
            dayRow("20261130", 8, 9, 7, 8.5, 7),
        ])
        #expect(days.count == 6 && stamp(days[0]) == "20261130000000")
        let weeks = UsCandleSeries.aggregate(days: days, period: .week)
        #expect(weeks.map(stamp) == ["20261130000000", "20261214000000", "20261221000000"])
        #expect(weeks[1] == Candle(timestamp: weeks[1].timestamp, open: 10, high: 15, low: 9, close: 14.5, volume: 60))
        let months = UsCandleSeries.aggregate(days: days, period: .month)
        #expect(months.map(stamp) == ["20261101000000", "20261201000000"])
        #expect(months[1] == Candle(timestamp: months[1].timestamp, open: 9, high: 16, low: 8, close: 15.5, volume: 165))
        #expect(UsCandleSeries.aggregate(days: days, period: .day) == days)
    }

    @Test func formatsPricesWithDecimals() {
        #expect(fmtDecimal(1234.5, decimals: 2) == "1,234.50")
        #expect(fmtDecimal(0.4321, decimals: 4) == "0.4321")
        #expect(fmt(1234) == "1,234")   // 자릿수 설정이 다른 표시에 남지 않는다
    }
}
