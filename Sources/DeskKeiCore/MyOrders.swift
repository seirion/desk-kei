import Foundation

/// 내 미체결 주문을 가격별로 합친 것. 호가창의 같은 가격 줄에 내 수량을 붙이는 데 쓴다.
public struct MyOrderLevels: Equatable {
    struct Level: Equatable {
        var buyQty = 0
        var sellQty = 0
        var orders = 0
    }

    private var levels: [Int: Level] = [:]

    public init() {}

    /// `items` 중 `code` 종목의 미체결 지정가 주문만 담는다. 잔량이 없거나 취소된 주문, 시장가(단가 0)는 뺀다.
    public init(items: [DailyOrderItem], code: String) {
        for item in items where item.code == code && item.remainQty > 0 && !item.canceled && item.orderPrice > 0 {
            var level = levels[item.orderPrice] ?? Level()
            if item.side == .buy { level.buyQty += item.remainQty } else { level.sellQty += item.remainQty }
            level.orders += 1
            levels[item.orderPrice] = level
        }
    }

    public var isEmpty: Bool { levels.isEmpty }

    /// 그 가격의 내 미체결 잔량. 매수·매도가 같은 가격에 함께 있으면 둘 다 돌려준다(매수 먼저).
    public func entries(at price: Int) -> [(side: OrderSide, qty: Int)] {
        guard let level = levels[price] else { return [] }
        var result: [(side: OrderSide, qty: Int)] = []
        if level.buyQty > 0 { result.append((.buy, level.buyQty)) }
        if level.sellQty > 0 { result.append((.sell, level.sellQty)) }
        return result
    }

    /// 호가창에 보이는 가격들 밖에 있는 미체결 주문 건수
    public func offBookOrders(shownPrices: Set<Int>) -> Int {
        levels.filter { !shownPrices.contains($0.key) }.values.reduce(0) { $0 + $1.orders }
    }
}
