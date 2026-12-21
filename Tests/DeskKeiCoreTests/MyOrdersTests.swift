import Testing
import Foundation
@testable import DeskKeiCore

@Suite struct MyOrdersTests {
    private func item(_ code: String, _ side: OrderSide, price: Int, remain: Int, canceled: Bool = false, no: String = "1") -> DailyOrderItem {
        DailyOrderItem(orderNo: no, code: code, nameKr: "종목", side: side, orderQty: remain + 1, orderPrice: price, execQty: 1,
                       execAvgPrice: 0, execAmount: 0, remainQty: remain, orderTime: "090000", status: "", orderType: "지정가",
                       exchange: "KRX", canceled: canceled)
    }

    @Test func sumsRemainingQuantityPerPriceForTheGivenStock() {
        let levels = MyOrderLevels(items: [
            item("005930", .buy, price: 70000, remain: 10, no: "1"),
            item("005930", .buy, price: 70000, remain: 5, no: "2"),
            item("005930", .sell, price: 71000, remain: 3, no: "3"),
            item("000660", .buy, price: 70000, remain: 99, no: "4"),   // 다른 종목
        ], code: "005930")
        #expect(levels.entries(at: 70000).map(\.qty) == [15])
        #expect(levels.entries(at: 70000).first?.side == .buy)
        #expect(levels.entries(at: 71000).map(\.qty) == [3])
        #expect(levels.entries(at: 72000).isEmpty)
    }

    @Test func skipsFilledCanceledAndMarketOrders() {
        let levels = MyOrderLevels(items: [
            item("005930", .buy, price: 70000, remain: 0),
            item("005930", .buy, price: 69000, remain: 4, canceled: true),
            item("005930", .sell, price: 0, remain: 4),
        ], code: "005930")
        #expect(levels.isEmpty)
    }

    @Test func buyAndSellAtTheSamePriceAreBothReturned() {
        let levels = MyOrderLevels(items: [
            item("005930", .sell, price: 70000, remain: 2, no: "1"),
            item("005930", .buy, price: 70000, remain: 7, no: "2"),
        ], code: "005930")
        #expect(levels.entries(at: 70000).map(\.qty) == [7, 2])
        #expect(levels.entries(at: 70000).map(\.side) == [.buy, .sell])
    }

    @Test func countsOrdersOutsideTheShownPrices() {
        let levels = MyOrderLevels(items: [
            item("005930", .buy, price: 70000, remain: 1, no: "1"),
            item("005930", .buy, price: 60000, remain: 1, no: "2"),
            item("005930", .buy, price: 60000, remain: 1, no: "3"),
        ], code: "005930")
        #expect(levels.offBookOrders(shownPrices: [70000, 70100]) == 2)
        #expect(levels.offBookOrders(shownPrices: [60000, 70000]) == 0)
    }
}
