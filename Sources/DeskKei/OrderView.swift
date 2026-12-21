import DeskKeiCore
import SwiftUI

private enum OrderSubTab: String, CaseIterable, Identifiable {
    case order = "주문", history = "주문내역"
    var id: String { rawValue }
}

private enum Field { case price, qty }

struct OrderView: View {
    @EnvironmentObject var model: AppModel

    @State private var subTab: OrderSubTab = .order
    @State private var side: OrderSide = .buy
    @State private var orderType: OrderType = .limit

    @State private var prefs = JSONStore("order.json").load(OrderPrefsFile.self) ?? OrderPrefsFile()
    @FocusState private var focus: Field?

    @State private var code = ""
    @State private var name = ""
    @State private var currentPrice: KisPrice?
    @State private var priceLoading = false
    @State private var inputPrice = ""
    @State private var inputQty = ""
    @State private var buyable: BuyableInfo?
    @State private var holdings: [AssetItem] = []

    @State private var submitting = false
    @State private var resultMessage: String?
    @State private var errorMessage: String?
    @State private var confirmMessage: String?
    @State private var modifyTarget: DailyOrderItem?
    @State private var started = false
    /// 계정의 미체결 주문 전부. 호가창에는 현재 종목 것만 보여 준다.
    @State private var pendingOrders: [DailyOrderItem] = []

    private let prefsStore = JSONStore("order.json")

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $subTab) {
                ForEach(OrderSubTab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 300)
            .padding(10)
            Divider()

            ZStack {
                orderLayout
                    .opacity(subTab == .order ? 1 : 0)
                    .allowsHitTesting(subTab == .order)
                if subTab == .history {
                    OrderHistoryView { item in
                        modifyTarget = item
                        subTab = .order
                    }
                }
            }
        }
        .onAppear(perform: startIfNeeded)
        .onChange(of: model.orderRequestToken) { _ in
            Task { await select(code: model.orderCode, name: model.orderRequestName) }
        }
        .onChange(of: model.tab) { tab in
            if tab == .order { Task { await loadHoldings() } }
        }
        .onChange(of: model.assetsVersion) { _ in Task { await loadHoldings() } }
        .onChange(of: model.pendingVersion) { _ in Task { await loadPendingOrders() } }
        .onChange(of: model.account.name) { _ in
            pendingOrders = []
            Task { await loadPendingOrders() }
        }
        .task(id: model.tab == .order && subTab == .order) { await pollPendingOrders() }
        .task(id: resultMessage) {
            guard resultMessage != nil else { return }
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if !Task.isCancelled { resultMessage = nil }
        }
        .onChange(of: modifyTarget) { target in
            guard let t = target else { return }
            Task { await select(code: t.code, name: t.nameKr) }
            side = t.side
            inputPrice = String(t.orderPrice)
            inputQty = String(t.remainQty)
        }
        .alert("주문 확인", isPresented: Binding(get: { confirmMessage != nil }, set: { if !$0 { confirmMessage = nil } })) {
            Button(modifyTarget == nil ? "주문" : "정정") { Task { await submit() } }
            Button("취소", role: .cancel) {}
        } message: {
            Text(confirmMessage ?? "")
        }
    }

    // MARK: 레이아웃

    private var orderLayout: some View {
        HStack(alignment: .top, spacing: 0) {
            OrderBookPanel(live: model.live, currentPrice: currentPrice, hasCode: !code.isEmpty,
                           myOrders: MyOrderLevels(items: pendingOrders, code: code)) { inputPrice = String($0) }
                .frame(width: 240)
            Divider()
            ScrollView {
                form.padding(16)
            }
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let modifyTarget {
                HStack {
                    Text("✏️ 주문 정정 모드 — \(modifyTarget.side == .buy ? "매수" : "매도") · 잔여 \(fmt(modifyTarget.remainQty))주")
                    Spacer()
                    Button { self.modifyTarget = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
                }
                .padding(8)
                .background(Color.orange.opacity(0.18), in: RoundedRectangle(cornerRadius: 6))
            } else {
                HStack(spacing: 0) {
                    sideButton(.buy, "매수", .up)
                    sideButton(.sell, "매도", .down)
                }
            }

            stockSearch
            selectedStockInfo
            if side == .sell, !holdings.isEmpty, modifyTarget == nil { holdingsRow }
            inputs
            quickRow
            if orderType == .limit, totalAmount > 0 {
                emphasized("총 주문금액: ", fmt(totalAmount), "원").frame(maxWidth: .infinity, alignment: .trailing)
            }
            if !canOrder {
                Text("\(model.account.broker.displayName) 주문은 아직 지원하지 않습니다. 시세와 호가는 \(model.marketAccount?.name ?? "한국투자증권") 계정으로 볼 수 있습니다.")
                    .font(.callout)
                    .foregroundStyle(Color.orange)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            }
            if let resultMessage { banner(resultMessage, color: .green) { self.resultMessage = nil } }
            if let errorMessage { banner(errorMessage, color: .up) { self.errorMessage = nil } }
            submitButton
        }
    }

    private func sideButton(_ s: OrderSide, _ label: String, _ tint: Color) -> some View {
        Button { side = s; inputQty = ""; buyable = nil; refreshBuyable() } label: {
            Text(label).fontWeight(.bold).frame(maxWidth: .infinity).padding(.vertical, 8)
                .foregroundStyle(side == s ? Color.white : tint)
                .background(side == s ? tint : tint.opacity(0.1))
        }
        .buttonStyle(.plain)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    // MARK: 종목 검색 / 선택 정보

    private var stockSearch: some View {
        VStack(alignment: .leading, spacing: 8) {
            StockSearchField(selectedCode: code, recent: prefs.recent, onRemoveRecent: removeRecent) { code, name in
                Task { await select(code: code, name: name) }
            }
            RecentStockChips(selectedCode: code, recent: prefs.recent) { code, name in
                Task { await select(code: code, name: name) }
            }
        }
    }

    @ViewBuilder
    private var selectedStockInfo: some View {
        if !code.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(name).font(.title3).fontWeight(.bold)
                    Text(code).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if priceLoading {
                        Text("조회 중…").font(.caption).foregroundStyle(.secondary)
                    } else if let p = currentPrice {
                        let c = formatChange(change: p.change, sign: p.sign, rate: nil)
                        Text("\(fmt(p.price))원 \(c.text) (\(String(format: "%.2f", p.rate))%)")
                            .foregroundStyle(color(for: c.direction)).fontWeight(.semibold).monospacedDigit()
                    }
                }
                OHLCVRow(live: model.live, code: code, currentPrice: currentPrice)
            }
        }
    }

    private var holdingsRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("보유 종목").font(.caption).foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(holdings) { item in
                        Button {
                            Task { await select(code: item.code, name: item.nameKr) }
                            inputQty = String(item.holdingQty)
                        } label: {
                            HStack(spacing: 4) {
                                Text(item.nameKr)
                                Text("\(fmt(item.holdingQty))주").foregroundStyle(.secondary)
                            }
                            .font(.callout)
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(item.code == code ? Color.accentColor.opacity(0.2) : Color.secondary.opacity(0.12), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: 입력

    private var inputs: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("유형").font(.caption).foregroundStyle(.secondary)
                ForEach(OrderType.allCases) { t in
                    Button {
                        orderType = t
                        if t == .market { inputPrice = "" }
                        else if let p = currentPrice { inputPrice = String(p.price); refreshBuyable() }
                    } label: {
                        Text(t.label).frame(width: 64).padding(.vertical, 5)
                            .background(orderType == t ? Color.accentColor : Color.secondary.opacity(0.12),
                                        in: RoundedRectangle(cornerRadius: 5))
                            .foregroundStyle(orderType == t ? Color.white : Color.primary)
                    }
                    .buttonStyle(.plain)
                    .disabled(t == .market && MarketClock.isKrxAfterMarket() && model.account.broker == .kis)
                }
            }
            VStack(spacing: 8) {
                stepperRow("단가", unit: "원", text: $inputPrice, field: .price, disabled: orderType == .market,
                           placeholder: orderType == .market ? "시장가" : "주문 단가") { up in
                    if let p = Int(inputPrice) {
                        inputPrice = String(stepPrice(p, up: up))
                        refreshBuyable()
                    }
                }
                // 수량을 바꿀 수 없는 증권사는 정정 때 남은 수량 전부를 정정하므로 수량 칸을 잠근다.
                stepperRow("수량", unit: "주", text: $inputQty, field: .qty,
                           disabled: modifyTarget != nil && !model.account.broker.supportsQuantityChange,
                           placeholder: "주문 수량") { up in
                    let q = Int(inputQty) ?? 0
                    inputQty = String(up ? q + 1 : max(1, q - 1))
                }
            }
        }
    }

    private func stepperRow(_ label: String, unit: String, text: Binding<String>, field: Field, disabled: Bool,
                            placeholder: String, step: @escaping (Bool) -> Void) -> some View {
        HStack(spacing: 6) {
            Text(label).font(.callout).foregroundStyle(.secondary).frame(width: 30, alignment: .leading)
            Button { step(false) } label: { Image(systemName: "minus") }.disabled(disabled)
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .focused($focus, equals: field)
                .disabled(disabled)
                .onChange(of: text.wrappedValue) { v in
                    let digits = v.filter(\.isNumber)
                    if digits != v { text.wrappedValue = digits }
                }
            Button { step(true) } label: { Image(systemName: "plus") }.disabled(disabled)
            Text(unit).foregroundStyle(.secondary)
        }
        .onChange(of: focus) { f in
            // 단가 입력을 마치면 그 가격 기준으로 매수 가능 수량을 갱신한다.
            if field == .price, f != .price { refreshBuyable() }
        }
    }

    private var quickRow: some View {
        HStack {
            ForEach([1, 2, 5, 10], id: \.self) { qty in
                Button("\(qty)주") { inputQty = String(qty) }
            }
            if side == .sell {
                Button("전부") { sellAll() }
                    .disabled(holdingQty == nil)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                if orderType == .limit, let p = currentPrice {
                    emphasized("현재가 ", fmt(p.price), "원")
                }
                if side == .buy, let buyable {
                    emphasized("매수가능 ", fmt(buyable.maxBuyQty), "주")
                }
                if side == .sell, let h = holdings.first(where: { $0.code == code }) {
                    emphasized("보유 ", fmt(h.holdingQty), "주")
                }
            }
            .font(.callout)
        }
    }

    private func banner(_ text: String, color: Color, dismiss: @escaping () -> Void) -> some View {
        HStack {
            Text(text)
            Spacer()
            Button(action: dismiss) { Image(systemName: "xmark") }.buttonStyle(.plain)
        }
        .foregroundStyle(color)
        .padding(8)
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }

    private var submitButton: some View {
        let tint: Color = modifyTarget != nil ? .orange : side == .buy ? .up : .down
        let title: String = submitting ? "처리 중…"
            : modifyTarget.map { "정정 주문 (원번호: \($0.orderNo))" } ?? (side == .buy ? "매수 주문" : "매도 주문")
        return Button { askConfirm() } label: {
            Text(title).fontWeight(.bold).frame(maxWidth: .infinity).padding(.vertical, 10)
                .foregroundStyle(.white)
                .background(tint, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .disabled(submitting || code.isEmpty || !canOrder)
        .opacity(submitting || code.isEmpty || !canOrder ? 0.5 : 1)
    }

    // MARK: 로직

    private var priceNum: Int? { Int(inputPrice) }
    private var qtyNum: Int? { Int(inputQty) }
    private var totalAmount: Int { (priceNum ?? 0) * (qtyNum ?? 0) }

    private func startIfNeeded() {
        guard !started else { return }
        started = true
        // 앱이 직전에 열어 둔 종목(없으면 삼성전자)으로 시작
        let startCode = model.orderCode.isEmpty ? prefs.last.code : model.orderCode
        let startName = model.stocks[startCode]?.nameKr ?? prefs.last.name
        Task {
            await select(code: startCode, name: startName)
            await loadHoldings()
        }
    }

    private func removeRecent(code: String) {
        prefs.removeRecent(code: code)
        prefsStore.save(prefs)
    }

    private func select(code newCode: String, name newName: String) async {
        code = newCode
        name = model.stocks[newCode]?.nameKr ?? newName
        prefs.touch(code: newCode, name: name)
        prefsStore.save(prefs)
        focus = nil
        currentPrice = nil
        inputPrice = ""
        buyable = nil
        resultMessage = nil
        errorMessage = nil
        model.orderStockChanged(code: newCode)

        guard let client = model.marketClient else { return }
        priceLoading = true
        defer { priceLoading = false }
        async let price = try? client.price(code: newCode)
        async let book = try? client.askingPrice(code: newCode)
        let (p, ob) = await (price, book)
        guard code == newCode else { return }   // 그 사이 다른 종목을 골랐으면 버린다
        if let p = p {
            currentPrice = p
            if orderType == .limit, modifyTarget == nil || inputPrice.isEmpty {
                inputPrice = String(p.price)
                refreshBuyable()
            }
        }
        if let ob = ob { model.setInitialOrderBook(ob) }
    }

    private func loadHoldings() async {
        // 보유 종목은 사용 중인 증권사 계좌에서 가져온다(KIS 는 계좌번호가 있어야 함).
        guard let client = model.brokerClient, model.account.broker != .kis || model.account.hasTradingAccount else { return }
        if let r = try? await client.balance() { holdings = r.assets }
    }

    /// 미체결 주문 조회. 종목과 상관없이 계정 전체를 한 번에 받고 호가창에서 종목별로 거른다.
    private func loadPendingOrders() async {
        guard model.account.broker.supportsTrading, let client = model.tradingClient else {
            pendingOrders = []
            return
        }
        let account = model.account.name
        guard let items = try? await client.dailyOrders(.pending), account == model.account.name else { return }
        pendingOrders = items.filter { $0.remainQty > 0 && !$0.canceled }
    }

    /// 주문 화면을 보는 동안 주기적으로 미체결을 다시 받는다. KIS 는 체결 통보가 오므로 느슨하게, 통보가 없는 증권사는 촘촘하게.
    private func pollPendingOrders() async {
        guard model.tab == .order, subTab == .order else { return }
        while !Task.isCancelled {
            await loadPendingOrders()
            let seconds: UInt64 = model.account.broker == .kis ? 30 : 10
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
        }
    }

    private func refreshBuyable() {
        guard side == .buy, !code.isEmpty, let price = priceNum, price > 0, let client = model.tradingClient else { return }
        let target = code
        Task {
            if let info = try? await client.buyableInfo(code: target, price: price), code == target { buyable = info }
        }
    }

    private var holdingQty: Int? {
        holdings.first(where: { $0.code == code })?.holdingQty
    }

    private func sellAll() {
        if let holdingQty { inputQty = String(holdingQty) }
    }

    /// 주문을 낼 수 있는 계정인지. 키움은 아직 주문을 지원하지 않는다.
    private var canOrder: Bool { model.account.broker.supportsTrading }

    private func askConfirm() {
        guard canOrder else { return }
        errorMessage = nil
        resultMessage = nil
        guard !code.isEmpty else { errorMessage = "종목을 선택해주세요."; return }
        guard let qty = qtyNum, qty > 0 else { errorMessage = "수량을 입력해주세요."; return }
        let sideText = side == .buy ? "매수" : "매도"
        let message: String
        if orderType == .market {
            message = "[\(name)] \(sideText) 시장가 \(fmt(qty))주 주문하시겠습니까?"
        } else {
            guard let price = priceNum, price > 0 else { errorMessage = "단가를 입력해주세요."; return }
            message = "[\(name)] \(sideText) \(fmt(price))원 × \(fmt(qty))주 = \(fmt(price * qty))원\n주문하시겠습니까?"
        }
        // 정정은 설정과 무관하게 항상 확인한다. 신규 주문은 증권사와 관계없이 같은 설정을 따른다.
        if model.confirmOrders || modifyTarget != nil {
            confirmMessage = message
        } else {
            Task { await submit() }
        }
    }

    private func submit() async {
        guard let client = model.tradingClient, let qty = qtyNum else { return }
        let price = orderType == .market ? 0 : (priceNum ?? 0)
        submitting = true
        defer { submitting = false }
        do {
            if let target = modifyTarget {
                let r = try await client.modify(target, qty: qty, price: price)
                resultMessage = "✅ 정정 완료! 주문번호: \(r.orderNo)"
                modifyTarget = nil
            } else {
                let r = try await client.placeOrder(OrderRequest(code: code, side: side, type: orderType, qty: qty, price: price))
                resultMessage = "✅ 주문 완료! 주문번호: \(r.orderNo)"
            }
            // KIS 는 체결 통보가 와서 알아서 갱신되지만 KB 는 통보가 없어 직접 갱신한다.
            if model.account.broker != .kis { model.refreshAssets() }
            model.refreshPendingOrders()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - 호가창

/// 실시간 호가(LiveMarket)를 구독해 그리는 호가창
private struct OrderBookPanel: View {
    @ObservedObject var live: LiveMarket
    let currentPrice: KisPrice?
    let hasCode: Bool
    let myOrders: MyOrderLevels
    let onPick: (Int) -> Void

    var body: some View {
        OrderBookTable(book: live.orderBook, currentPrice: currentPrice, hasCode: hasCode, myOrders: myOrders, onPick: onPick)
    }
}

/// 호가창. 위 = 높은 가격(매도), 아래 = 매수. 가격을 누르면 `onPick` 으로 알린다.
struct OrderBookTable: View {
    let book: OrderBook?
    let currentPrice: KisPrice?
    let hasCode: Bool
    /// true 면 가격이 0 인 빈 호가 단계를 비워 둔다 (거래가 드문 옵션 등)
    var hideEmptyLevels = false
    /// 내 미체결 주문. 같은 가격 줄에 `내 수량` 배지를 붙인다.
    var myOrders = MyOrderLevels()
    let onPick: (Int) -> Void

    var body: some View {
        VStack(spacing: 0) {
            Text("호가").font(.caption).fontWeight(.semibold).foregroundStyle(.secondary).padding(6)
            Divider()
            if !hasCode {
                placeholder("종목을 선택하세요")
            } else if let book {
                table(book)
            } else {
                placeholder("호가 수신 대기 중…")
            }
        }
    }

    private func placeholder(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 위 = 높은 가격. 가격 0 인 빈 호가는 현재가에서 먼 쪽으로 보낸다.
    static func order(_ levels: [OrderBookLevel]) -> [OrderBookLevel] {
        levels.sorted { a, b in
            if a.price == 0 || b.price == 0 { return a.price == 0 && b.price != 0 }
            return a.price > b.price
        }
    }

    private func table(_ book: OrderBook) -> some View {
        let asks = Self.order(book.asks)
        // 매수 호가는 0 이 아래로
        let bids = Self.order(book.bids).sorted { a, b in
            if a.price == 0 || b.price == 0 { return a.price != 0 && b.price == 0 }
            return a.price > b.price
        }
        let maxQty = max((book.asks + book.bids).map(\.qty).max() ?? 1, 1)

        return VStack(spacing: 0) {
            ForEach(Array(asks.enumerated()), id: \.offset) { _, level in
                row(level, maxQty: maxQty, tint: .down, qtyFirst: true)
            }
            HStack {
                if let p = currentPrice {
                    let c = formatChange(change: p.change, sign: p.sign, rate: nil)
                    Text(fmt(p.price)).fontWeight(.bold)
                    Text(c.text).font(.caption)
                } else {
                    Text("—")
                }
            }
            .foregroundStyle(color(for: currentPrice?.direction ?? .flat))
            .monospacedDigit()
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(Color.secondary.opacity(0.1))
            ForEach(Array(bids.enumerated()), id: \.offset) { _, level in
                row(level, maxQty: maxQty, tint: .up, qtyFirst: false)
            }
            let offBook = myOrders.offBookOrders(shownPrices: Set((book.asks + book.bids).map(\.price).filter { $0 > 0 }))
            if offBook > 0 {
                Text("호가 밖 미체결 \(offBook)건").font(.caption2).foregroundStyle(.secondary).padding(.vertical, 4)
            }
            Spacer(minLength: 0)
        }
    }

    /// 내 미체결 잔량 배지. 매수는 빨강, 매도는 파랑이고 호가창 바깥쪽 끝에 붙는다.
    @ViewBuilder
    private func myOrderBadges(at price: Int) -> some View {
        let entries = myOrders.entries(at: price)
        if !entries.isEmpty {
            HStack(spacing: 2) {
                ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                    Text("내 \(fmt(entry.qty))")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .background(entry.side == .buy ? Color.up : Color.down, in: Capsule())
                }
            }
            .padding(.horizontal, 2)
            .help("내 미체결 \(entries.map { "\($0.side == .buy ? "매수" : "매도") \(fmt($0.qty))주" }.joined(separator: ", "))")
        }
    }

    /// 전일 종가(기준가) 대비 등락률(%). 빈 호가나 기준가 없음이면 nil.
    private func changeRate(_ price: Int) -> (value: Double, tint: Color)? {
        guard price > 0, let prev = currentPrice?.prevPrice, prev > 0 else { return nil }
        let value = Double(price - prev) / Double(prev) * 100
        return (value, price > prev ? .up : price < prev ? .down : .secondary)
    }

    private func row(_ level: OrderBookLevel, maxQty: Int, tint: Color, qtyFirst: Bool) -> some View {
        let hidden = hideEmptyLevels && level.price == 0
        let qty = ZStack(alignment: qtyFirst ? .trailing : .leading) {
            GeometryReader { geo in
                tint.opacity(0.18)
                    .frame(width: geo.size.width * min(1, CGFloat(level.qty) / CGFloat(maxQty)))
                    .frame(maxWidth: .infinity, alignment: qtyFirst ? .trailing : .leading)
            }
            Text(hidden ? "" : fmt(level.qty)).font(.caption).padding(.horizontal, 4)
        }
        .overlay(alignment: qtyFirst ? .leading : .trailing) {
            if !hidden, level.price > 0 { myOrderBadges(at: level.price) }
        }
        let price = HStack(spacing: 4) {
            Text(hidden ? "" : fmt(level.price)).foregroundStyle(tint)
            if let rate = changeRate(level.price) {
                Text(fmtRate(abs(rate.value), signed: false)).font(.system(size: 10)).foregroundStyle(rate.tint)
            }
        }
        .fixedSize()
        .padding(.horizontal, 6)
        .layoutPriority(1)
        .frame(maxWidth: .infinity, alignment: qtyFirst ? .leading : .trailing)
        return Button { if level.price > 0 { onPick(level.price) } } label: {
            HStack(spacing: 0) {
                if qtyFirst { qty; price } else { price; qty }
            }
            .monospacedDigit()
            .frame(height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 시·고·저·종·거래량

/// 체결마다 갱신되므로 주문 화면과 분리해 이 뷰만 다시 그린다.
private struct OHLCVRow: View {
    @ObservedObject var live: LiveMarket
    let code: String
    let currentPrice: KisPrice?

    var body: some View {
        let trade = live.liveTrade?.code == code ? live.liveTrade : nil
        if currentPrice != nil || trade != nil {
            HStack(spacing: 14) {
                item("시", fmt(trade?.open ?? currentPrice?.open ?? 0), .primary)
                item("고", fmt(trade?.high ?? currentPrice?.high ?? 0), .up)
                item("저", fmt(trade?.low ?? currentPrice?.low ?? 0), .down)
                item("종", fmt(trade?.price ?? currentPrice?.price ?? 0), .primary)
                item("량", formatVolume(trade?.volume ?? currentPrice?.volume ?? 0), .primary)
            }
            .font(.callout).monospacedDigit()
        }
    }

    private func item(_ label: String, _ value: String, _ tint: Color) -> some View {
        HStack(spacing: 3) {
            Text(label).foregroundStyle(tint == .primary ? Color.secondary : tint).font(.caption)
            Text(value).foregroundStyle(tint)
        }
    }
}
