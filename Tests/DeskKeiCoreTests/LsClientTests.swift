import Foundation
import Testing
@testable import DeskKeiCore

/// 네트워크 대신 정해 둔 응답을 돌려주고 보낸 요청을 기록한다.
private final class LsStub: URLProtocol {
    struct Sent { let path: String; let trCode: String; let body: [String: Any] }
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
            json = ["access_token": "t", "expires_in": 86400]
        } else {
            let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            Self.sent.append(Sent(path: path, trCode: request.value(forHTTPHeaderField: "tr_cd") ?? "", body: body))
            json = Self.reply
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: json))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized) struct LsClientTests {
    private func client(_ reply: [String: Any]) -> LsClient {
        LsStub.sent = []
        LsStub.reply = reply
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LsStub.self]
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return LsClient(account: BrokerAccount(broker: .ls, appKey: UUID().uuidString, appSecret: "s"),
                        session: URLSession(configuration: config), tokenStore: JSONStore("tokens.json", directory: dir))
    }

    private func block(_ i: Int) -> [String: Any] {
        LsStub.sent[i].body["\(LsStub.sent[i].trCode)InBlock1"] as? [String: Any] ?? [:]
    }

    private let pending = DailyOrderItem(orderNo: "100", code: "005930", nameKr: "삼성전자", side: .buy, orderQty: 10, orderPrice: 70_000,
                                         execQty: 4, execAvgPrice: 70_000, execAmount: 280_000, remainQty: 6, orderTime: "091500",
                                         status: "일부체결", orderType: "보통", exchange: "")

    @Test func orderRequests() async throws {
        let c = client(["rsp_cd": "00040", "CSPAT00601OutBlock2": ["OrdNo": 123],
                        "CSPAT00701OutBlock2": ["OrdNo": 124], "CSPAT00801OutBlock2": ["OrdNo": 125]])
        let r = try await c.placeOrder(OrderRequest(code: "005930", side: .buy, type: .limit, qty: 3, price: 70_000))
        _ = try await c.placeOrder(OrderRequest(code: "Q500001", side: .sell, type: .market, qty: 2, price: 0))
        _ = try await c.modify(pending, qty: 2, price: 70_100)
        _ = try await c.cancel(pending)
        #expect(r.orderNo == "123")
        #expect(LsStub.sent.map(\.trCode) == ["CSPAT00601", "CSPAT00601", "CSPAT00701", "CSPAT00801"])
        #expect(LsStub.sent.allSatisfy { $0.path == "/stock/order" })
        #expect(block(0)["IsuNo"] as? String == "A005930" && block(0)["BnsTpCode"] as? String == "2")
        #expect(block(0)["OrdprcPtnCode"] as? String == "00" && block(0)["OrdPrc"] as? Int == 70_000 && block(0)["MbrNo"] as? String == "KRX")
        #expect(block(1)["IsuNo"] as? String == "Q500001" && block(1)["BnsTpCode"] as? String == "1")
        #expect(block(1)["OrdprcPtnCode"] as? String == "03" && block(1)["OrdPrc"] as? Int == 0)
        // 정정 수량은 입력과 관계없이 잔량 전부
        #expect(block(2)["OrgOrdNo"] as? Int == 100 && block(2)["OrdQty"] as? Int == 6)
        #expect(block(3)["OrdQty"] as? Int == 6)
    }

    @Test func rejectedOrderThrowsTheServerMessage() async {
        let c = client(["rsp_cd": "03181", "rsp_msg": "주문가격이 하한가 미달입니다.", "CSPAT00601OutBlock2": ["OrdNo": 0]])
        do {
            _ = try await c.placeOrder(OrderRequest(code: "005930", side: .buy, type: .limit, qty: 1, price: 1))
            Issue.record("오류가 나야 한다")
        } catch {
            #expect(error.localizedDescription == "LS 오류: 주문가격이 하한가 미달입니다.")
        }
        #expect(LsStub.sent.count == 1)
    }

    @Test func orderHistoryMapping() async throws {
        let rows: [[String: Any]] = [
            ["ordno": 100, "expcode": "005930", "medosu": "매수", "ordgb": "보통", "qty": 10, "price": 70_000,
             "cheqty": 4, "cheprice": 69_900, "ordrem": 6, "ordtime": "09150030", "status": "체결"],
            ["ordno": 101, "expcode": "000660", "medosu": "매도", "qty": 2, "price": 0,
             "cheqty": 2, "cheprice": 200_000, "ordrem": 0, "ordtime": "10000000", "status": "완료"],
            ["ordno": 102, "expcode": "035720", "medosu": "매수취소", "qty": 1, "ordrem": 1, "ordtime": "10050000"],
        ]
        let c = client(["rsp_cd": "00000", "t0425OutBlock1": rows])
        let all = try await c.dailyOrders(.all)
        #expect(LsStub.sent[0].trCode == "t0425" && LsStub.sent[0].path == "/stock/accno")
        #expect(all.map(\.code) == ["005930", "000660", "035720"])
        #expect(all.map(\.status) == ["일부체결", "체결", "취소"])
        #expect(all[0].side == .buy && all[0].remainQty == 6 && all[0].execAmount == 279_600 && all[0].orderTime == "091500")
        #expect(all[1].side == .sell && all[2].canceled && all[2].remainQty == 0)
        #expect(LsClient.makeOrders(rows, filter: .pending).map(\.orderNo) == ["100"])
        #expect(LsClient.makeOrders(rows, filter: .executed).map(\.orderNo) == ["100", "101"])
    }

    @Test func balanceMapping() {
        let r = LsClient.makeBalance(
            summary: ["sunamt": 80_030_265, "tappamt": 150_283, "mamt": 120_013, "tdtsunik": 30_270],
            rows: [["expcode": "005930", "hname": "삼성전자", "janqty": 2, "pamt": 60_000, "mamt": 120_000, "price": 75_300,
                    "appamt": 150_283, "dtsunik": 30_270, "sunikrt": "25.22"],
                   ["expcode": "000660", "janqty": 0]],
            deposit: ["D2Dps": 307])
        #expect(r.assets.map(\.code) == ["005930"])
        #expect(r.assets[0].purchaseAvgPrice == 60_000 && r.assets[0].profitLossRate == 25.22)
        #expect(r.summary.totalEvaluationAmount == 80_030_265 && r.summary.depositAmount == 307 && r.summary.profitLossTotal == 30_270)
    }

    @Test func buyableUsesCashOnlyQuantity() async throws {
        let c = client(["rsp_cd": "00136", "CSPBQ00200OutBlock2": ["MgnRat100MnyOrdAbleQty": 14, "MgnRat100MnyOrdAbleAmt": 1_000_000]])
        #expect(try await c.buyableInfo(code: "005930", price: 70_000) == BuyableInfo(maxBuyQty: 14, buyableAmount: 1_000_000))
        #expect(block(0)["IsuNo"] as? String == "A005930")
        #expect(try await c.buyableInfo(code: "005930", price: 0) == nil)
    }

    @Test func tokenExpiresAtTheEarlierOfLifetimeAndSevenAm() {
        // 2026-12-29 09:00 KST
        let now = Date(timeIntervalSince1970: 1_798_502_400)
        #expect(LsClient.expiry(seconds: 86_400, now: now) == now.addingTimeInterval(22 * 3600))
        #expect(LsClient.expiry(seconds: 3600, now: now) == now.addingTimeInterval(3600))
    }
}
