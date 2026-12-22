import DeskKeiCore
import SwiftUI

struct WatchlistView: View {
    @EnvironmentObject var model: AppModel
    @State private var renaming: Int?
    @State private var editing = false

    var body: some View {
        VStack(spacing: 0) {
            groupTabs
            Divider()
            if model.activeGroup == WatchlistFile.usGroup, model.marketClient != nil {
                FxRow(fx: model.fx)
                Divider()
            }
            if let message = usNotice {
                Text(message).font(.caption).foregroundStyle(.secondary).padding(.vertical, 4)
            }
            if model.priceLoading {
                PriceLoadingLabel(quotes: model.quotes, total: model.currentCodes.count)
            }
            header
            Divider()
            if model.currentCodes.isEmpty {
                VStack(spacing: 8) {
                    Text("이 그룹에 종목이 없습니다.").foregroundStyle(.secondary)
                    Button("종목 검색해서 추가") { model.showSearch = true }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(model.currentCodes, id: \.self) { code in
                            if let us = UsSymbol(code: code) {
                                UsWatchRow(quotes: model.quotes, symbol: us)
                            } else {
                                WatchRow(quotes: model.quotes, code: code)
                            }
                            Divider()
                        }
                    }
                }
            }
        }
        .sheet(item: Binding(get: { renaming.map(GroupID.init) }, set: { renaming = $0?.index })) { g in
            RenameGroupSheet(index: g.index)
        }
        .sheet(isPresented: $editing) { EditWatchlistSheet() }
    }

    /// 현재 그룹에 미국 종목이 있는데 시세를 못 받는 이유
    private var usNotice: String? {
        guard !model.currentUsSymbols.isEmpty else { return nil }
        if model.usClient == nil { return "미국 종목 시세는 메리츠 계정으로 받습니다. 설정에서 메리츠 계정을 추가해 주세요." }
        if let error = model.usQuoteError { return "미국 종목 시세를 받지 못했습니다: \(error)" }
        if let note = model.usStreamNote { return "미국 종목 실시간 연결: \(note). 15초마다 갱신합니다." }
        return model.usStreamConnected ? "미국 종목 실시간 연결됨 · 체결이 없는 동안은 15초마다 갱신" : nil
    }

    private var groupTabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(0..<WatchlistFile.groupCount, id: \.self) { i in
                    let selected = model.activeGroup == i
                    Button { model.activeGroup = i } label: {
                        Text(model.groupName(i))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .foregroundStyle(selected ? Color.white : Color.primary)
                            .background(selected ? Color.accentColor : Color.secondary.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .contextMenu { Button("이름 변경…") { renaming = i } }
                }
            }
            .padding(10)
        }
        // 가로 스크롤 뷰는 세로로도 늘어나므로 내용 높이로 고정한다.
        .fixedSize(horizontal: false, vertical: true)
    }

    private var header: some View {
        HStack {
            Color.clear.frame(width: WatchRow.chartWidth, height: 1)
            Text("종목명").frame(maxWidth: .infinity, alignment: .leading)
            Text(MarketClock.isAfterSession() ? "종가 / 애프터" : MarketClock.isNxtPremarket() ? "현재가 (NXT)" : "현재가")
                .frame(width: 130, alignment: .trailing)
            Text("등락").frame(width: 170, alignment: .trailing)
            Button("편집") { editing = true }
                .buttonStyle(.plain)
                .foregroundStyle(model.currentCodes.isEmpty ? Color.secondary : Color.accentColor)
                .disabled(model.currentCodes.isEmpty)
                .frame(width: 56)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }
}

private struct GroupID: Identifiable {
    let index: Int
    var id: Int { index }
}

private struct PriceLoadingLabel: View {
    @ObservedObject var quotes: WatchQuotes
    let total: Int

    var body: some View {
        Text("현재가 조회 중… (\(quotes.prices.count + quotes.usPrices.count)/\(total))")
            .font(.caption).foregroundStyle(.secondary).padding(.vertical, 4)
    }
}

/// 원/달러 현재값. 누르면 차트로 간다.
private struct FxRow: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var fx: FxMarket

    var body: some View {
        Button { model.goToChart(code: FxSymbol.code, name: FxSymbol.name) } label: {
            HStack(spacing: 8) {
                Text(FxSymbol.name).fontWeight(.medium)
                if let quote = fx.quote {
                    let change = quote.changeText
                    Text(fmtDecimal(quote.price, decimals: 2))
                    Text(change.text).font(.callout).foregroundStyle(color(for: change.direction))
                } else {
                    Text(fx.errorMessage.map { "환율을 받지 못했습니다: \($0)" } ?? "…")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }
            .monospacedDigit()
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("원/달러 차트 보기")
    }
}

private struct WatchRow: View {
    static let chartWidth: CGFloat = 84
    /// 애프터 시간에 첫 줄에 남기는 15:30 종가는 흐리게 보여 준다.
    static let dimmed = 0.55

    @EnvironmentObject var model: AppModel
    @ObservedObject var quotes: WatchQuotes
    let code: String

    var body: some View {
        let info = model.stocks[code]
        let name = info?.nameKr ?? code
        let krx = quotes.prices[code]
        let prev = krx?.prevPrice ?? info?.prevPrice ?? 0

        // 시세를 아직 못 받았으면 마스터 기준가(전일 종가)를 보여 준다.
        let krxPrice = krx?.price ?? info?.prevPrice ?? 0
        let krxChange = formatChange(change: krx?.change ?? 0, sign: krx?.sign ?? "3", rate: krx?.rate ?? 0)

        // 애프터마켓이 시작된 뒤에는 현재가(KRX) 가 애프터 가격이므로, 15:30 종가를 첫 줄, 애프터 가격을 둘째 줄에 둔다.
        // 종가는 분봉에서 오므로 분봉을 받기 전에는 한 줄로 보여 준다.
        // 프리장·애프터에 거래되지 않는 종목은 애프터에도 종가와 같은 값이라 한 줄로 둔다.
        let offHours = model.tradesOffHours(code)
        let close = MarketClock.isAfterSession() && krx != nil && offHours ? quotes.regularClose(code) : nil
        let closeChange = close.map { changeFromPrev(close: $0, prev: prev) }

        HStack {
            Sparkline(bars: quotes.charts[code] ?? [], prevClose: krx?.prevPrice ?? info?.prevPrice ?? 0)
                .frame(width: Self.chartWidth, height: 30)

            HStack(spacing: 4) {
                Text(name).fontWeight(.medium)
                if info?.halt == true { Badge(text: "정", color: .gray) }
                if info?.designated == true { Badge(text: "관", color: .orange) }
                if !offHours {
                    Badge(text: "정규장만", color: .gray)
                        .help("프리장·애프터장에서 거래되지 않는 종목입니다.")
                }
                Text(code).font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 2) {
                if let close, let closeChange {
                    Text(fmt(close))
                        .foregroundStyle(color(for: closeChange.direction))
                        .opacity(Self.dimmed)
                    Text(fmt(krxPrice))
                        .font(.callout)
                        .foregroundStyle(color(for: krxChange.direction))
                } else {
                    Text(krx == nil && model.priceLoading ? "…" : fmt(krxPrice))
                        .foregroundStyle(color(for: krxChange.direction))
                }
            }
            .monospacedDigit()
            .frame(width: 130, alignment: .trailing)

            VStack(alignment: .trailing, spacing: 2) {
                if let closeChange {
                    Text(closeChange.text)
                        .foregroundStyle(color(for: closeChange.direction))
                        .opacity(Self.dimmed)
                    Text(krxChange.text).font(.callout).foregroundStyle(color(for: krxChange.direction))
                } else {
                    Text(krx == nil ? "" : krxChange.text)
                        .foregroundStyle(color(for: krxChange.direction))
                }
            }
            .monospacedDigit()
            .frame(width: 170, alignment: .trailing)

            Button("주문") { model.goToOrder(code: code, name: name) }
                .frame(width: 56)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture { model.goToChart(code: code, name: name) }
        .contextMenu {
            Button("주문") { model.goToOrder(code: code, name: name) }
            Button("차트") { model.goToChart(code: code, name: name) }
            Button("관심종목에서 제거", role: .destructive) { model.toggleWatch(code) }
        }
    }
}

/// 미국 종목 행. 메리츠 실시간 체결로 바뀌고, 체결이 없는 동안은 15초마다 다시 받는다. 누르면 차트로 가고, 주문 화면은 국내 종목 전용이다.
private struct UsWatchRow: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var quotes: WatchQuotes
    let symbol: UsSymbol

    var body: some View {
        let code = symbol.code
        let quote = quotes.usPrices[code]
        let change = quote?.changeText
        let tint = color(for: change?.direction ?? .flat)

        HStack {
            UsSparkline(bars: quotes.usCharts[code] ?? [], prevClose: quote?.prevClose ?? 0)
                .frame(width: WatchRow.chartWidth, height: 30)

            HStack(spacing: 4) {
                Text(model.watchName(code)).fontWeight(.medium)
                Text(symbol.symbol).font(.caption).foregroundStyle(.secondary)
                Text(symbol.exchangeName).font(.caption2).foregroundStyle(.secondary)
                if quote?.daytime == true {
                    Badge(text: "주간", color: .gray)
                } else {
                    switch UsMarketClock.session() {
                    case .premarket: Badge(text: "프리", color: .gray)
                    case .after: Badge(text: "애프터", color: .gray)
                    case .regular, .closed: EmptyView()
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(quote.map { fmtUsd($0.price) } ?? (model.priceLoading ? "…" : ""))
                .foregroundStyle(tint)
                .monospacedDigit()
                .frame(width: 130, alignment: .trailing)

            Text(change?.text ?? "")
                .foregroundStyle(tint)
                .monospacedDigit()
                .frame(width: 170, alignment: .trailing)

            Color.clear.frame(width: 56, height: 1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture { model.goToChart(code: code, name: model.watchName(code)) }
        .contextMenu {
            Button("차트") { model.goToChart(code: code, name: model.watchName(code)) }
            Button("관심종목에서 제거", role: .destructive) { model.toggleWatch(code) }
        }
    }
}

/// 전일 종가 대비 종가의 등락. 상·하한가 구분은 하지 않고 방향만 본다.
private func changeFromPrev(close: Int, prev: Int) -> (text: String, direction: PriceDirection) {
    guard prev > 0 else { return ("", .flat) }
    let diff = close - prev
    let rate = Double(abs(diff)) / Double(prev) * 100
    return formatChange(change: abs(diff), sign: diff > 0 ? "2" : diff < 0 ? "5" : "3", rate: rate)
}

private struct EditWatchlistSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var codes: [String] = []

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("관심종목 편집 · \(model.groupName(model.activeGroup))").font(.headline)
                Spacer()
                Button("완료") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(16)
            Text("종목을 끌어서 순서를 바꾸고, 오른쪽 x 로 제거합니다.")
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.bottom, 8)
            Divider()
            ReorderableTable(rows: codes.map { ReorderRow(id: $0, title: model.watchName($0), subtitle: UsSymbol(code: $0)?.symbol ?? $0) }, onMove: { order in
                codes = order
                model.setWatchCodes(order)
            }, onRemove: { code in
                codes.removeAll { $0 == code }
                model.toggleWatch(code)
            })
        }
        .frame(width: 420, height: 480)
        .onAppear { codes = model.currentCodes }
    }
}

private struct RenameGroupSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let index: Int
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("그룹 이름 변경").font(.headline)
            TextField(WatchlistFile.defaultNames[index], text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            HStack {
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("저장", action: save).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 320)
        .onAppear { name = model.watchlist.names[index] }
    }

    private func save() {
        model.renameGroup(index, to: name)
        dismiss()
    }
}
