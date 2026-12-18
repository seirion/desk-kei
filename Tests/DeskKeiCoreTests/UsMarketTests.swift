import Testing
import Foundation
@testable import DeskKeiCore

@Suite struct UsMarketTests {
    @Test func symbolCodeRoundTrips() {
        let s = UsSymbol(exchange: "OQ", symbol: "AAPL")
        #expect(s.code == "OQ:AAPL")
        #expect(UsSymbol(code: "OQ:AAPL") == s)
        #expect(UsSymbol(code: "005930") == nil)
        #expect(UsSymbol(code: "XX:AAPL") == nil)
        #expect(UsSymbol(code: "OQ:") == nil)
        #expect(UsSymbol(exchange: "NY", symbol: "BRK/B").apiSymbol == "BRK.B")
    }

    @Test func masterKeepsStocksAndEtfsOnly() {
        func line(_ symbol: String, _ kr: String, _ en: String, _ type: String) -> String {
            ["US", "22", "NAS", "나스닥", symbol, "NAS" + symbol, kr, en, type, "USD", "4", "", "1.0", "1", "1", "930", "1600", "N"].joined(separator: "\t")
        }
        let text = [line("AAPL", "애플", "APPLE INC", "2"), line("SPY", "SS SPDR", "SPDR ETF", "3"), line("NDX", "나스닥100", "NASDAQ 100", "1"),
                    line("WARR", "워런트", "WARRANT", "4")].joined(separator: "\n")
        let list = UsMaster.parse(cod: Data(text.utf8), exchange: "OQ")
        #expect(list.map(\.symbol) == ["AAPL", "SPY"])
        #expect(list[0].nameKr == "애플" && !list[0].isEtf)
        #expect(list[1].isEtf)
    }

    @Test func searchRanksExactTickerThenNameThenPrefix() {
        let stocks = [
            UsStockInfo(exchange: "NY", symbol: "AFL", nameKr: "애플락", nameEn: "AFLAC INC", isEtf: false),
            UsStockInfo(exchange: "OQ", symbol: "AAPL", nameKr: "애플", nameEn: "APPLE INC", isEtf: false),
            UsStockInfo(exchange: "AX", symbol: "AAPB", nameKr: "AAPL 2X 롱 ETF", nameEn: "GRANITESHARES 2X LONG AAPL", isEtf: true),
            UsStockInfo(exchange: "NY", symbol: "BRK/B", nameKr: "버크셔 해서웨이 B", nameEn: "BERKSHIRE HATHAWAY INC", isEtf: false),
        ]
        #expect(UsMaster.search(stocks, query: "aapl", limit: 5).first?.symbol == "AAPL")
        #expect(UsMaster.search(stocks, query: "애플", limit: 5).first?.symbol == "AAPL")
        #expect(UsMaster.search(stocks, query: "brk.b", limit: 5).first?.symbol == "BRK/B")
        #expect(UsMaster.search(stocks, query: " ", limit: 5).isEmpty)
        #expect(UsMaster.search(stocks, query: "a", limit: 2).count == 2)
    }

    @Test func quoteParsesAndFormats() {
        let q = UsQuote.parse(["iscd": "AAPL", "prpr": "328.9781", "prdy_vrss_sign": "2", "prdy_clpr": "327.6800",
                               "prdy_vrss": "1.2981", "prdy_ctrt": "0.40", "crnc_code": "USD", "kor_isnm": "애플"])
        #expect(q?.direction == .up)
        #expect(q.map { fmtUsd($0.price) } == "$328.98")
        #expect(q?.changeText.text == "+1.30 (+0.40%)")
        // 없는 종목은 오류 없이 빈 값으로 온다
        #expect(UsQuote.parse(["iscd": "", "prpr": "0"]) == nil)
        #expect(fmtUsd(1234.5) == "$1,234.50")
        #expect(fmtUsd(0.4321) == "$0.4321")
    }

    @Test func barsKeepLatestTradingDayExtendedHoursOnly() {
        func row(_ date: String, _ hour: String, _ price: String) -> [String: Any] { ["korea_date": date, "korea_hour": hour, "prpr": price] }
        // 응답 시각은 봉이 끝나는 시각이다. 한국 12/16 18:10 = 동부 04:10(겨울) 은 04:00~04:10 봉이고,
        // 18:00(동부 04:00)은 03:50~04:00 봉이라 야간거래로 뺀다.
        let rows = [row("20261216", "201000", "328.81"), row("20261216", "191000", "329.04"), row("20261216", "181000", "329.08"),
                    row("20261216", "180000", "329.02"), row("20261216", "170000", "328.80")]
        let bars = UsBar.bars(from: rows)
        #expect(bars.map(\.minute) == [4 * 60, 5 * 60, 6 * 60])
        #expect(bars.first?.price == 329.08)
        #expect(UsBar.coversSessionStart(rows))
        #expect(!UsBar.coversSessionStart(Array(rows.prefix(2))))
        #expect(!UsBar.coversSessionStart(Array(rows.prefix(3))))
    }

    @Test func easternTimeFollowsDaylightSaving() {
        #expect(UsMarketClock.easternTime(koreaDate: "20261216", koreaHour: "201000")?.minute == 6 * 60 + 10)   // 겨울: 한국 = 동부 + 14시간
        #expect(UsMarketClock.easternTime(koreaDate: "20260715", koreaHour: "223000")?.minute == 9 * 60 + 30)   // 여름: + 13시간
        #expect(UsMarketClock.easternTime(koreaDate: "20261217", koreaHour: "050000")?.day == "20261216")
    }

    @Test func watchlistUsGroupIsTheSecondGroup() {
        #expect(WatchlistFile.usGroup == 1)
        #expect(WatchlistFile.usGroup < WatchlistFile.groupCount)
    }
}
