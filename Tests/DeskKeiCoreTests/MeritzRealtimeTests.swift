import Testing
import Foundation
@testable import DeskKeiCore

@Suite struct MeritzRealtimeTests {
    private let tickJSON = """
    {"header":{"tr_cd":"ohhts_exst_cntg","tr_key":"OQ@NVDA"},
     "body":{"iscd":"OQ@NVDA","dely_yn":"0","prpr":"131.2500","vrss_sign":"5","prdy_vrss":"1.5000","rsfl_rt":"1.13"}}
    """

    @Test func decodesTick() {
        guard case .tick(let t) = MeritzRealtimeDecoder.decode(tickJSON) else { Issue.record("not a tick"); return }
        #expect(t.exchange == "OQ")
        #expect(t.symbol == "NVDA")
        #expect(t.price == 131.25)
        #expect(t.change == 1.5)
        #expect(t.rate == 1.13)
        #expect(t.sign == "5")
        #expect(!t.delayed)
    }

    @Test func negativeChangeFieldsAreStoredAsMagnitude() {
        let raw = #"{"header":{},"body":{"iscd":"NY@BRK.B","dely_yn":"1","prpr":"480.10","vrss_sign":"5","prdy_vrss":"-2.00","rsfl_rt":"-0.41"}}"#
        guard case .tick(let t) = MeritzRealtimeDecoder.decode(raw) else { Issue.record("not a tick"); return }
        #expect(t.symbol == "BRK.B")
        #expect(t.change == 2 && t.rate == 0.41)
        #expect(t.delayed)
    }

    @Test func ackAndErrors() {
        #expect(MeritzRealtimeDecoder.decode(#"{"header":{"tr_cd":"x","rsp_cd":"00000","rsp_msg":"ok"}}"#) == .ack(code: "00000", message: "ok"))
        #expect(MeritzRealtimeDecoder.decode(#"{"header":{"rsp_cd":"WSC00106","rsp_msg":"bad tr_cd"}}"#) == .error(code: "WSC00106", message: "bad tr_cd"))
        #expect(MeritzRealtimeDecoder.decode(#"{"rsp_cd":"EGW00121","rsp_msg":"invalid token"}"#) == .error(code: "EGW00121", message: "invalid token"))
    }

    @Test func daytimeTickIsMarkedByTrCode() {
        let raw = tickJSON.replacingOccurrences(of: "ohhts_exst_cntg", with: "ohhts_exst_cntd")
        guard case .tick(let t) = MeritzRealtimeDecoder.decode(raw) else { Issue.record("not a tick"); return }
        #expect(t.daytime)
        let q = UsQuote(price: 130, prevClose: 132.75, nameKr: "엔비디아").applying(t)
        #expect(q.daytime && q.price == 131.25 && q.change == -1.5 && q.prevClose == 132.75 && q.nameKr == "엔비디아")
    }

    @Test func daytimeQuoteIsUsedOnlyWhileMarketIsOpen() {
        let s = UsSymbol(exchange: "OQ", symbol: "AAPL")
        var data: [String: Any] = ["iscd": "AAPL", "dytm_prpr": "344.8500", "dytm_prdy_vrss_sign": "2",
                                   "dytm_prdy_vrss": "2.8400", "dytm_prdy_ctrt": "0.83", "dytm_mkt_yn": "1"]
        let t = UsTick.daytime(data, symbol: s)
        #expect(t?.price == 344.85 && t?.change == 2.84 && t?.rate == 0.83 && t?.daytime == true)
        data["dytm_mkt_yn"] = "0"
        #expect(UsTick.daytime(data, symbol: s) == nil)
    }

    @Test func daytimeHours() {
        func at(_ kst: String) -> Bool {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = UsMarketClock.seoul
            f.dateFormat = "yyyy-MM-dd HH:mm"
            return UsMarketClock.isDaytime(f.date(from: kst)!)
        }
        #expect(!at("2026-12-21 09:59"))   // 월요일, 겨울은 10:00 시작
        #expect(at("2026-12-21 10:00"))
        #expect(at("2026-12-25 17:59"))    // 금요일
        #expect(!at("2026-12-25 18:00"))
        #expect(!at("2026-12-26 12:00"))   // 토요일
        #expect(!at("2026-12-27 12:00"))   // 일요일
        #expect(at("2026-07-15 09:00"))    // 여름은 09:00~17:00
        #expect(!at("2026-07-15 17:00"))
    }

    @Test func ignoresNoise() {
        #expect(MeritzRealtimeDecoder.decode("not json") == .ignored)
        #expect(MeritzRealtimeDecoder.decode(#"{"header":{"tr_cd":"x"},"body":{}}"#) == .ignored)
        #expect(MeritzRealtimeDecoder.decode(#"{"header":{},"body":{"iscd":"OQ@AAPL","prpr":"0"}}"#) == .ignored)
    }

    @Test func tickUpdatesQuoteKeepingRestFields() {
        let base = UsQuote(price: 100, prevClose: 99, change: 1, rate: 1.01, sign: "2", nameKr: "엔비디아")
        let down = base.applying(UsTick(exchange: "OQ", symbol: "NVDA", price: 97.5, change: 1.5, rate: 1.52, sign: "5"))
        #expect(down.price == 97.5 && down.change == -1.5 && down.rate == -1.52 && down.sign == "5")
        #expect(down.prevClose == 99 && down.nameKr == "엔비디아")
        let up = base.applying(UsTick(exchange: "OQ", symbol: "NVDA", price: 101, change: 2, rate: 2.02, sign: "2"))
        #expect(up.change == 2 && up.rate == 2.02 && up.direction == .up)
        let flat = base.applying(UsTick(exchange: "OQ", symbol: "NVDA", price: 99, change: 0, rate: 0, sign: "3"))
        #expect(flat.change == 0 && flat.direction == .flat)
    }

    @Test func prevCloseIsDerivedWhenUnknown() {
        let q = UsQuote(price: 0).applying(UsTick(exchange: nil, symbol: "AAPL", price: 98, change: 2, rate: 2, sign: "5"))
        #expect(q.prevClose == 100)
    }
}
