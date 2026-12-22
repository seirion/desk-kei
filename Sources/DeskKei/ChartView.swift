import DeskKeiCore
import SwiftUI

/// 차트 화면: 상단에 종목·실시간 가격·OHLCV, 아래에 캔들 차트.
struct ChartView: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var chart = ChartController()
    /// 미국 종목의 현재가. 실시간 연결이 없어 15초마다 받는다.
    @State private var usQuote: UsQuote?

    let live: LiveMarket
    let client: () -> KisClient?
    let usClient: () -> MeritzClient?
    /// 차트 탭이 보이는 동안만 미국 종목을 주기적으로 갱신한다.
    let active: Bool
    let code: String
    let name: String
    let currentPrice: KisPrice?
    let recent: [RecentStock]
    let onRemoveRecent: (_ code: String) -> Void
    let onSelect: (_ code: String, _ name: String) -> Void

    private static let periods: [(label: String, period: ChartPeriod)] = [
        ("1분", .minute(1)), ("3분", .minute(3)), ("5분", .minute(5)), ("10분", .minute(10)), ("15분", .minute(15)),
        ("30분", .minute(30)), ("60분", .minute(60)),
        ("일", .day), ("주", .week), ("월", .month),
    ]
    private static let drawingTools: [(label: String, name: String)] = [
        ("추세선", "segment"), ("직선", "straightLine"), ("반직선", "rayLine"),
        ("수평선", "horizontalStraightLine"), ("수직선", "verticalStraightLine"),
        ("평행선", "parallelStraightLine"), ("가격 채널", "priceChannelLine"), ("피보나치", "fibonacciLine"),
    ]
    private static let candleIndicators = [("이동평균 (MA)", "MA"), ("볼린저밴드 (BOLL)", "BOLL")]
    private static let paneIndicators = [("거래량 (VOL)", "VOL"), ("MACD", "MACD"), ("RSI", "RSI"), ("KDJ", "KDJ")]

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                StockSearchField(selectedCode: code, recent: recent, onRemoveRecent: onRemoveRecent, floating: true, source: searchSource, onSelect: onSelect)
                    .frame(width: 300)
                RecentStockChips(selectedCode: code, recent: recent, onSelect: onSelect)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .zIndex(1)
            header
            Divider()
            toolbar
            if code == FxSymbol.code {
                Text("앱이 켜져 있는 동안 5초마다 모은 값으로 만든 분봉입니다. 꺼져 있던 시간은 비어 있습니다.")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.bottom, 4)
            }
            if let message = chart.errorMessage {
                ErrorBanner(text: message).padding(8)
            }
            ChartWebView(controller: chart)
        }
        .onAppear {
            chart.client = client
            chart.usClient = usClient
            chart.fxBars = { [fx = model.fx] in fx.bars }
            chart.show(code: code)
        }
        .onChange(of: code) {
            usQuote = nil
            chart.show(code: $0)
        }
        .onReceive(live.$chartTrade.compactMap { $0 }) { chart.tick($0) }
        // $revision 은 값이 바뀌기 직전에 알리므로 다음 런루프에서 읽는다.
        .onReceive(model.fx.$revision.receive(on: RunLoop.main)) { _ in chart.refreshFx() }
        .task(id: "\(code)|\(active)") { await pollUs() }
    }

    private static let usRefreshNanos: UInt64 = 15_000_000_000

    /// 미국 종목이면 현재가와 최근 봉을 15초마다 다시 받는다.
    private func pollUs() async {
        guard active, let symbol = UsSymbol(code: code) else { return }
        while !Task.isCancelled {
            if let client = usClient() {
                if let quote = try? await client.usQuote(symbol), !Task.isCancelled { usQuote = quote }
                await chart.refreshUs()
            }
            try? await Task.sleep(nanoseconds: Self.usRefreshNanos)
        }
    }

    /// 국내와 미국 종목을 함께 검색한다. 영문으로 시작하면 미국 종목을 먼저 보여 준다.
    private func searchSource(_ query: String) -> [(code: String, name: String)] {
        let domestic = StockSearch.search(model.stocks, query: query, limit: 8).map { (code: $0.code, name: $0.name) }
        let us = UsMaster.search(model.usStocks, query: query, limit: 8).map {
            (code: $0.us.code, name: $0.nameKr.isEmpty ? $0.nameEn : $0.nameKr)
        }
        let latin = query.first?.isLetter == true && query.allSatisfy(\.isASCII)
        let fx = FxSymbol.matches(query) ? [(code: FxSymbol.code, name: FxSymbol.name)] : []
        return Array((fx + (latin ? us + domestic : domestic + us)).prefix(10))
    }

    // MARK: 상단 정보

    private var header: some View {
        let us = UsSymbol(code: code)
        let isFx = code == FxSymbol.code
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(name.isEmpty ? "종목을 선택하세요" : name).font(.title3).fontWeight(.bold)
                Text(isFx ? FxSymbol.pair : us.map { "\($0.symbol) · \($0.exchangeName)" } ?? code).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if isFx {
                    FxPriceLabel(fx: model.fx)
                } else if us != nil {
                    UsPriceLabel(quote: usQuote)
                } else {
                    PriceLabel(live: live, code: code, currentPrice: currentPrice)
                }
            }
            CandleReadoutView(readout: chart.readout, period: chart.period, isUs: us != nil, isFx: isFx)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: 도구 모음

    private var toolbar: some View {
        HStack(spacing: 10) {
            Picker("주기", selection: Binding(get: { chart.period }, set: { chart.setPeriod($0) })) {
                // 원/달러는 과거 일봉 없이 모은 분봉만 있다.
                ForEach(Self.periods.filter { code != FxSymbol.code || $0.period.isMinute }, id: \.label) { Text($0.label).tag($0.period) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 420)

            Spacer()

            Menu("지표") {
                ForEach(Self.candleIndicators, id: \.1) { item in indicatorButton(item.0, item.1, onCandle: true) }
                Divider()
                ForEach(Self.paneIndicators, id: \.1) { item in indicatorButton(item.0, item.1, onCandle: false) }
            }
            .fixedSize()

            Menu("그리기") {
                ForEach(Self.drawingTools, id: \.name) { tool in
                    Button(tool.label) { chart.draw(tool.name) }
                }
                Divider()
                Button("모두 지우기", role: .destructive) { chart.clearDrawings() }
            }
            .fixedSize()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private func indicatorButton(_ label: String, _ name: String, onCandle: Bool) -> some View {
        Button {
            chart.toggleIndicator(name, onCandle: onCandle)
        } label: {
            if chart.indicators.contains(name) { Label(label, systemImage: "checkmark") } else { Text(label) }
        }
    }
}

/// 실시간 체결가. 체결마다 갱신되므로 차트 화면과 분리해 이 뷰만 다시 그린다.
private struct PriceLabel: View {
    @ObservedObject var live: LiveMarket
    let code: String
    let currentPrice: KisPrice?

    var body: some View {
        let trade = live.chartTrade?.code == code ? live.chartTrade : nil
        if let price = trade?.price ?? currentPrice?.price {
            let change = trade?.change ?? currentPrice?.change ?? 0
            let sign = trade?.sign ?? currentPrice?.sign ?? "3"
            let rate = trade?.rate ?? currentPrice?.rate ?? 0
            let c = formatChange(change: change, sign: sign, rate: nil)
            HStack(spacing: 6) {
                Text(fmt(price)).font(.title2).fontWeight(.bold)
                Text("\(c.text) (\(String(format: "%.2f", rate))%)").font(.callout)
            }
            .foregroundStyle(color(for: c.direction))
            .monospacedDigit()
        }
    }
}

/// 미국 종목의 현재가(프리·애프터 포함, 달러). 15초마다 갱신된다.
private struct UsPriceLabel: View {
    let quote: UsQuote?

    var body: some View {
        if let quote {
            let change = quote.changeText
            HStack(spacing: 6) {
                Text(fmtUsd(quote.price)).font(.title2).fontWeight(.bold)
                Text(change.text).font(.callout)
            }
            .foregroundStyle(color(for: change.direction))
            .monospacedDigit()
        }
    }
}

private struct FxPriceLabel: View {
    @ObservedObject var fx: FxMarket

    var body: some View {
        if let quote = fx.quote {
            let change = quote.changeText
            HStack(spacing: 6) {
                Text(fmtDecimal(quote.price, decimals: 2)).font(.title2).fontWeight(.bold)
                Text(change.text).font(.callout)
            }
            .foregroundStyle(color(for: change.direction))
            .monospacedDigit()
        }
    }
}

private extension ChartPeriod {
    var isMinute: Bool {
        if case .minute = self { return true }
        return false
    }
}

/// 마우스가 가리키는 봉(없으면 최근 봉)의 시·고·저·종·거래량. 마우스 이동마다 바뀌므로 분리해 둔다.
/// 미국 종목은 동부시간으로 시각을, 소수 둘째 자리(1달러 미만은 넷째 자리)까지 가격을 보여 준다.
private struct CandleReadoutView: View {
    @ObservedObject var readout: ChartReadout
    let period: ChartPeriod
    var isUs = false
    var isFx = false

    private static let minuteFormat = timeFormatter("MM/dd HH:mm", "Asia/Seoul")
    private static let dayFormat = timeFormatter("yyyy/MM/dd", "Asia/Seoul")
    private static let usMinuteFormat = timeFormatter("MM/dd HH:mm 'ET'", "America/New_York")
    private static let usDayFormat = timeFormatter("yyyy/MM/dd", "America/New_York")

    private static func timeFormatter(_ format: String, _ zone: String) -> DateFormatter {
        let f = DateFormatter()
        f.timeZone = TimeZone(identifier: zone)
        f.dateFormat = format
        return f
    }

    private func price(_ v: Double, reference: Double) -> String {
        if isFx { return fmtDecimal(v, decimals: 2) }
        return isUs ? fmtDecimal(v, decimals: reference < 1 ? 4 : 2) : fmt(Int(v.rounded()))
    }

    var body: some View {
        if let c = readout.hovered ?? readout.latest {
            HStack(spacing: 14) {
                Text(time(c)).font(.caption).foregroundStyle(.secondary)
                value("시", price(c.open, reference: c.close), .primary)
                value("고", price(c.high, reference: c.close), .up)
                value("저", price(c.low, reference: c.close), .down)
                value("종", price(c.close, reference: c.close), .primary)
                if !isFx { value("량", fmt(c.volume), .primary) }
            }
            .font(.callout).monospacedDigit()
        } else {
            Text(" ").font(.callout)
        }
    }

    private func value(_ label: String, _ text: String, _ tint: Color) -> some View {
        HStack(spacing: 3) {
            Text(label).foregroundStyle(tint == .primary ? Color.secondary : tint).font(.caption)
            Text(text).foregroundStyle(tint)
        }
    }

    private func time(_ c: Candle) -> String {
        let formatter: DateFormatter
        switch period {
        case .minute: formatter = isUs ? Self.usMinuteFormat : Self.minuteFormat
        default: formatter = isUs ? Self.usDayFormat : Self.dayFormat
        }
        return formatter.string(from: Date(timeIntervalSince1970: Double(c.timestamp) / 1000))
    }
}
