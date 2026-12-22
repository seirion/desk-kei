import Foundation
import Testing
@testable import DeskKeiCore

struct FxTests {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func samplesInSameMinuteUpdateOneBar() {
        var bars: [Candle] = []
        for (offset, price) in [(0, 1339.6), (5, 1340.1), (10, 1339.2), (15, 1339.5)] {
            FxCandles.apply(price: price, at: base.addingTimeInterval(Double(offset)), unchangedFor: 0, to: &bars)
        }
        #expect(bars.count == 1)
        #expect([bars[0].open, bars[0].high, bars[0].low, bars[0].close] == [1339.6, 1340.1, 1339.2, 1339.5])
    }

    @Test func nextMinuteAppendsUnlessIdle() {
        var bars: [Candle] = []
        FxCandles.apply(price: 1339.6, at: base, unchangedFor: 0, to: &bars)
        let appended = FxCandles.apply(price: 1339.6, at: base.addingTimeInterval(60), unchangedFor: 60, to: &bars)
        let idle = FxCandles.apply(price: 1339.6, at: base.addingTimeInterval(1200), unchangedFor: 1200, to: &bars)
        #expect(appended)
        #expect(!idle)
        #expect(bars.count == 2)
    }

    @Test func oldBarsAreTrimmed() {
        var bars: [Candle] = []
        FxCandles.apply(price: 1300, at: base, unchangedFor: 0, to: &bars)
        FxCandles.apply(price: 1301, at: base.addingTimeInterval(FxCandles.retention + 120), unchangedFor: 0, to: &bars)
        #expect(bars.map(\.close) == [1301])
    }

    @Test func parsesQuote() {
        let quote = FxQuote.parse(["ovrs_nmix_prpr": "1339.6000", "ovrs_nmix_prdy_vrss": "4.6000",
                                   "prdy_vrss_sign": "2", "prdy_ctrt": "0.34"])
        #expect(quote == FxQuote(price: 1339.6, change: 4.6, sign: "2", rate: 0.34))
        #expect(quote?.changeText.text == "+4.60 (+0.34%)")
        #expect(FxQuote.parse([:]) == nil)
    }

    @Test func searchKeywords() {
        #expect(FxSymbol.matches("환율"))
        #expect(FxSymbol.matches("USD"))
        #expect(!FxSymbol.matches("u"))
        #expect(!FxSymbol.matches("삼성"))
    }
}
