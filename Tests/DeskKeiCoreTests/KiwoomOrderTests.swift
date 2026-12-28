import Foundation
import Testing
@testable import DeskKeiCore

/// 네트워크 대신 정해 둔 응답을 돌려주고 보낸 요청을 기록한다.
private final class KiwoomStub: URLProtocol {
    struct Sent { let path: String; let apiId: String; let body: [String: String] }
    static var sent: [Sent] = []
    static var reply: [String: Any] = [:]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var data = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                data.append(buffer, count: n)
            }
            stream.close()
        }
        let path = request.url?.path ?? ""
        let json: [String: Any]
        if path == "/oauth2/token" {
            json = ["return_code": 0, "token": "t", "expires_dt": "20991231235959"]
        } else {
            let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: String] ?? [:]
            Self.sent.append(Sent(path: path, apiId: request.value(forHTTPHeaderField: "api-id") ?? "", body: body))
            json = Self.reply
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: json))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized) struct KiwoomOrderTests {
    private func client(_ reply: [String: Any]) -> KiwoomClient {
        KiwoomStub.sent = []
        KiwoomStub.reply = reply
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [KiwoomStub.self]
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return KiwoomClient(account: BrokerAccount(broker: .kiwoom, accountNo: "1", appKey: UUID().uuidString, appSecret: "s"),
                            session: URLSession(configuration: config), tokenStore: JSONStore("tokens.json", directory: dir))
    }

    private let accepted: [String: Any] = ["return_code": 0, "ord_no": "0000123"]

    private func pending(exchange: String = "KRX") -> DailyOrderItem {
        DailyOrderItem(orderNo: "0000100", code: "005930", nameKr: "삼성전자", side: .buy, orderQty: 10, orderPrice: 70_000,
                       execQty: 4, execAvgPrice: 70_000, execAmount: 280_000, remainQty: 6, orderTime: "091500",
                       status: "일부체결", orderType: "보통", exchange: exchange)
    }

    @Test func buyAndSellRequests() async throws {
        let c = client(accepted)
        let r = try await c.placeOrder(OrderRequest(code: "005930", side: .buy, type: .limit, qty: 3, price: 70_000))
        _ = try await c.placeOrder(OrderRequest(code: "005930", side: .sell, type: .market, qty: 2, price: 0))
        #expect(r.orderNo == "0000123")
        #expect(KiwoomStub.sent.map(\.apiId) == ["kt10000", "kt10001"])
        #expect(KiwoomStub.sent.allSatisfy { $0.path == "/api/dostk/ordr" })
        #expect(KiwoomStub.sent[0].body == ["dmst_stex_tp": "SOR", "stk_cd": "005930", "ord_qty": "3", "ord_uv": "70000", "trde_tp": "0", "cond_uv": ""])
        #expect(KiwoomStub.sent[1].body == ["dmst_stex_tp": "SOR", "stk_cd": "005930", "ord_qty": "2", "ord_uv": "", "trde_tp": "3", "cond_uv": ""])
    }

    @Test func modifyAndCancelRequests() async throws {
        let c = client(accepted)
        _ = try await c.modify(pending(), qty: 6, price: 70_100)
        _ = try await c.modify(pending(), qty: 2, price: 70_100)
        _ = try await c.cancel(pending(exchange: ""))
        #expect(KiwoomStub.sent.map(\.apiId) == ["kt10002", "kt10002", "kt10003"])
        #expect(KiwoomStub.sent[0].body["mdfy_qty"] == "0" && KiwoomStub.sent[1].body["mdfy_qty"] == "2")
        #expect(KiwoomStub.sent[0].body["orig_ord_no"] == "0000100" && KiwoomStub.sent[0].body["dmst_stex_tp"] == "KRX")
        #expect(KiwoomStub.sent[2].body == ["dmst_stex_tp": "SOR", "orig_ord_no": "0000100", "stk_cd": "005930", "cncl_qty": "0"])
    }

    @Test func rejectedOrderThrowsTheServerMessage() async {
        let c = client(["return_code": 20, "return_msg": "주문가능금액 부족"])
        do {
            _ = try await c.placeOrder(OrderRequest(code: "005930", side: .buy, type: .limit, qty: 1, price: 70_000))
            Issue.record("오류가 나야 한다")
        } catch {
            #expect(error.localizedDescription == "키움 오류: 주문가능금액 부족")
        }
        #expect(KiwoomStub.sent.count == 1)
    }

    @Test func orderHistoryMapping() async throws {
        let rows: [[String: Any]] = [
            ["ord_no": "0000100", "stk_cd": "A005930", "stk_nm": "삼성전자", "io_tp_nm": "현금매수", "trde_tp": "보통",
             "ord_qty": "0000000010", "ord_uv": "0000070000", "cntr_qty": "0000000004", "cntr_uv": "0000069900",
             "ord_remnq": "0000000006", "ord_tm": "09:15:00", "dmst_stex_tp": "SOR", "mdfy_cncl": ""],
            ["ord_no": "0000101", "stk_cd": "A000660", "stk_nm": "SK하이닉스", "io_tp_nm": "현금매도", "ord_qty": "0000000002",
             "ord_uv": "0000000000", "cntr_qty": "0000000002", "cntr_uv": "0000200000", "ord_remnq": "0000000000",
             "ord_tm": "10:00:00", "dmst_stex_tp": "KRX"],
            ["ord_no": "0000102", "stk_cd": "A035720", "stk_nm": "카카오", "io_tp_nm": "매수취소", "mdfy_cncl": "취소",
             "ord_qty": "0000000001", "ord_remnq": "0000000001", "ord_tm": "10:05:00", "dmst_stex_tp": "KRX"],
        ]
        let c = client(["return_code": 0, "acnt_ord_cntr_prps_dtl": rows])
        let all = try await c.dailyOrders(.all)
        #expect(KiwoomStub.sent[0].apiId == "kt00007" && KiwoomStub.sent[0].body["qry_tp"] == "1")
        #expect(all.map(\.code) == ["005930", "000660", "035720"])
        #expect(all.map(\.status) == ["일부체결", "체결", "취소"])
        #expect(all[0].side == .buy && all[0].remainQty == 6 && all[0].orderPrice == 70_000 && all[0].execAmount == 279_600)
        #expect(all[0].orderTime == "091500" && all[0].exchange == "SOR")
        #expect(all[1].side == .sell && all[1].orderPrice == 0)
        #expect(all[2].canceled && all[2].remainQty == 0)
        #expect(KiwoomClient.makeOrders(rows, filter: .pending).map(\.orderNo) == ["0000100"])
        #expect(KiwoomClient.makeOrders(rows, filter: .executed).map(\.orderNo) == ["0000100", "0000101"])
    }

    @Test func buyableUsesNoMarginQuantity() async throws {
        let c = client(["return_code": 0, "min_ord_alowq": "0000000014", "min_ord_alow_amt": "000001000000"])
        #expect(try await c.buyableInfo(code: "005930", price: 70_000) == BuyableInfo(maxBuyQty: 14, buyableAmount: 1_000_000))
        #expect(KiwoomStub.sent[0].apiId == "kt00011" && KiwoomStub.sent[0].body == ["stk_cd": "005930", "uv": "70000"])
        #expect(KiwoomClient.makeBuyable(["return_code": 0]) == nil)
    }
}
