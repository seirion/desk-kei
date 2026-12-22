import DeskKeiCore
import SwiftUI
import WebKit

/// KLineChart(Resources/klinecharts.min.js) 를 WKWebView 에 올리고 Swift 와 데이터를 주고받는다.
/// 차트가 필요한 봉은 `getBars` 메시지로 요청하고, 조회한 결과를 `kei.deliver` 로 돌려준다.
/// 마우스가 가리키는 봉 (없으면 nil)과 차트의 가장 최근 봉
@MainActor
final class ChartReadout: ObservableObject {
    @Published var hovered: Candle?
    @Published var latest: Candle?
}

@MainActor
final class ChartController: NSObject, ObservableObject {
    /// 마우스가 가리키는 봉과 최근 봉. 자주 바뀌므로 화면 전체가 아닌 표시 뷰만 구독한다.
    let readout = ChartReadout()
    @Published private(set) var indicators: Set<String> = []
    @Published private(set) var period: ChartPeriod = .minute(1)
    @Published private(set) var errorMessage: String?

    let webView: WKWebView
    var client: () -> KisClient? = { nil }
    /// 미국 종목의 봉은 메리츠 해외시세로 받는다.
    var usClient: () -> MeritzClient? = { nil }
    /// 원/달러는 앱이 모은 1분봉을 쓴다.
    var fxBars: () -> [Candle] = { [] }

    private let prefsStore = JSONStore("chart.json")
    /// 저장된 지표를 되살리기 전에 오는 지표 알림(기본 지표)이 저장값을 덮어쓰지 않게 한다.
    private var indicatorsRestored = false
    private var ready = false
    private var code = ""
    private var requested = ""
    /// 분봉을 합치기 위한 1분봉 원본 (현재 종목)
    private var minuteRaw: [Candle] = []
    /// 미국 종목의 일봉 전체(주봉·월봉의 재료)와 받은 시각
    private var usDays: [Candle] = []
    private var usDaysAt: Date?
    private var generation = 0

    override init() {
        let config = WKWebViewConfiguration()
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        config.userContentController.add(WeakScriptHandler(self), name: "bridge")
        webView.setValue(false, forKey: "drawsBackground")
        loadPage()
    }

    // MARK: 화면에서 쓰는 동작

    func show(code newCode: String) {
        code = newCode
        applySymbolIfReady()
    }

    func setPeriod(_ newPeriod: ChartPeriod) {
        guard newPeriod != period else { return }
        period = newPeriod
        guard ready else { return }
        let (type, span) = newPeriod.jsArguments
        run("kei.setPeriod('\(type)', \(span))")
    }

    func tick(_ trade: RealTimeTrade) {
        guard ready, trade.code == code else { return }
        run("kei.tick(\(trade.price), \(trade.volume), \(Int(Date().timeIntervalSince1970 * 1000)))")
    }

    func draw(_ tool: String) { run("kei.draw('\(tool)')") }
    func clearDrawings() { run("kei.clearDrawings()") }
    func toggleIndicator(_ name: String, onCandle: Bool) { run("kei.toggleIndicator('\(name)', \(onCandle))") }

    /// 저장된 지표 구성이 있으면 그대로 맞춘다. 없으면 페이지의 기본 지표를 유지한다.
    private func restoreIndicators() {
        indicatorsRestored = true
        guard let saved = prefsStore.load(ChartPrefsFile.self)?.indicators,
              let data = try? JSONSerialization.data(withJSONObject: saved),
              let json = String(data: data, encoding: .utf8) else { return }
        run("kei.setIndicators(\(json))")
    }

    // MARK: 페이지

    private func loadPage() {
        guard let html = Self.resource("chart", "html"), let chartJS = Self.resource("klinecharts.min", "js") else {
            errorMessage = "차트 리소스를 찾을 수 없습니다."
            return
        }
        webView.loadHTMLString(html.replacingOccurrences(of: "/*KLINECHARTS*/", with: chartJS), baseURL: nil)
    }

    /// 앱 번들(Contents/Resources)에서 찾고, `swift run` 처럼 번들이 없으면 저장소의 Resources 에서 찾는다.
    private static func resource(_ name: String, _ ext: String) -> String? {
        let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let candidates = [Bundle.main.url(forResource: name, withExtension: ext),
                          repoRoot.appendingPathComponent("Resources/\(name).\(ext)")]
        for url in candidates.compactMap({ $0 }) {
            if let text = try? String(contentsOf: url, encoding: .utf8) { return text }
        }
        return nil
    }

    private func applySymbolIfReady() {
        guard ready, !code.isEmpty, code != requested else { return }
        requested = code
        readout.hovered = nil
        readout.latest = nil
        minuteRaw = []
        usDays = []
        usDaysAt = nil
        generation += 1
        let symbol = code
        if symbol == FxSymbol.code {
            errorMessage = nil
            if case .minute = period {} else { setPeriod(.minute(1)) }
            run("kei.setSymbol('\(symbol)', 2, 'Asia/Seoul')")
            return
        }
        guard let us = UsSymbol(code: symbol) else {
            run("kei.setSymbol('\(symbol)', 0, 'Asia/Seoul')")
            return
        }
        // 1달러 미만 종목은 소수 넷째 자리까지 보이게, 그 밖에는 둘째 자리까지. 현재가를 보고 정한다.
        let generation = generation
        Task {
            let price = try? await usClient()?.usQuote(us).price
            guard generation == self.generation, symbol == self.code else { return }
            let precision = (price ?? 2) < 1 ? 4 : 2
            run("kei.setSymbol('\(symbol)', \(precision), 'America/New_York')")
        }
    }

    private func run(_ script: String) {
        webView.evaluateJavaScript(script, completionHandler: nil)
    }

    // MARK: 봉 조회

    private func loadBars(id: Int, loadType: String, timestamp: Double?, period: ChartPeriod, ticker: String) {
        guard loadType == "init" || loadType == "forward" else {
            deliver(id, bars: [], more: false)
            return
        }
        if ticker == FxSymbol.code {
            errorMessage = nil
            let bars = loadType == "init" ? fxCandles(period) : []
            deliver(id, bars: bars, more: false)
            return
        }
        if let us = UsSymbol(code: ticker) {
            loadUsBars(id: id, loadType: loadType, timestamp: timestamp, period: period, symbol: us)
            return
        }
        guard let client = client() else {
            deliver(id, bars: [], more: false)
            return
        }
        let generation = generation
        Task {
            do {
                let (bars, more) = try await fetch(client, ticker, period, loadType, timestamp)
                guard generation == self.generation else { return }
                errorMessage = nil
                deliver(id, bars: bars, more: more)
            } catch {
                guard generation == self.generation else { return }
                errorMessage = "차트를 불러오지 못했습니다: \(error.localizedDescription)"
                deliver(id, bars: [], more: false)
            }
        }
    }

    private func fetch(_ client: KisClient, _ ticker: String, _ period: ChartPeriod,
                       _ loadType: String, _ timestamp: Double?) async throws -> (bars: [Candle], more: Bool) {
        // KLineChart 에서 forward 는 더 오래된 봉을 요청하는 것이다.
        let older = loadType == "forward"
        switch period {
        case .minute(let span):
            if !older { minuteRaw = [] }
            let before = older ? minuteRaw.first.map { Date(timeIntervalSince1970: Double($0.timestamp) / 1000) } : nil
            let page = try await client.minuteCandles(code: ticker, before: before)
            minuteRaw = CandleSeries.merge(page + minuteRaw)
            var bars = CandleSeries.aggregate(minuteRaw, minutes: span)
            if older, let timestamp { bars = bars.filter { Double($0.timestamp) < timestamp } }
            return (bars, !page.isEmpty)
        case .day, .week, .month:
            let before = older ? timestamp.map { Date(timeIntervalSince1970: $0 / 1000) } : nil
            let page = try await client.periodCandles(code: ticker, period: period, endBefore: before)
            return (page, page.count >= 100)
        }
    }

    private func loadUsBars(id: Int, loadType: String, timestamp: Double?, period: ChartPeriod, symbol: UsSymbol) {
        guard let client = usClient() else {
            errorMessage = "미국 종목 차트는 메리츠 계정으로 받습니다. 설정에서 메리츠 계정을 추가해 주세요."
            deliver(id, bars: [], more: false)
            return
        }
        let generation = generation
        Task {
            do {
                let (bars, more) = try await fetchUs(client, symbol, period, older: loadType == "forward", timestamp)
                guard generation == self.generation else { return }
                errorMessage = nil
                deliver(id, bars: bars, more: more)
            } catch {
                guard generation == self.generation else { return }
                errorMessage = "차트를 불러오지 못했습니다: \(error.localizedDescription)"
                deliver(id, bars: [], more: false)
            }
        }
    }

    private func fetchUs(_ client: MeritzClient, _ symbol: UsSymbol, _ period: ChartPeriod,
                         older: Bool, _ timestamp: Double?) async throws -> (bars: [Candle], more: Bool) {
        switch period {
        case .minute(let span):
            let before = older ? timestamp.map { Date(timeIntervalSince1970: $0 / 1000) } : nil
            let page = try await client.usMinuteCandles(symbol, minutes: span, before: before)
            return (page.candles, page.more)
        case .day, .week, .month:
            // 일봉은 한 번에 전부 오므로 더 과거를 따로 받지 않는다. 주봉·월봉은 그 일봉을 합친다.
            if older { return ([], false) }
            if usDays.isEmpty || usDaysAt.map({ Date().timeIntervalSince($0) > 60 }) ?? true {
                usDays = try await client.usDayCandles(symbol)
                usDaysAt = Date()
            }
            return (UsCandleSeries.aggregate(days: usDays, period: period), false)
        }
    }

    /// 미국 종목은 실시간 체결이 없어서, 화면이 주기적으로 부른다. 최근 봉만 다시 받아 마지막 봉을 고치고 새 봉을 잇는다.
    func refreshUs() async {
        guard ready, let symbol = UsSymbol(code: code), let client = usClient() else { return }
        let generation = generation, ticker = code, period = period
        do {
            let bars: [Candle]
            switch period {
            case .minute(let span):
                bars = try await client.usMinuteCandles(symbol, minutes: span, pages: 1).candles
            case .day, .week, .month:
                guard !usDays.isEmpty else { return }
                usDays = CandleSeries.merge(usDays + (try await client.usDayCandles(symbol, latestOnly: true)))
                bars = Array(UsCandleSeries.aggregate(days: usDays, period: period).suffix(3))
            }
            guard generation == self.generation, ticker == code, period == self.period,
                  let data = try? JSONEncoder().encode(bars), let json = String(data: data, encoding: .utf8) else { return }
            run("kei.updateBars(\(json))")
        } catch {
            // 다음 주기에 다시 시도한다. 처음 받아 온 봉은 그대로 보인다.
        }
    }

    private func fxCandles(_ period: ChartPeriod) -> [Candle] {
        guard case .minute(let span) = period else { return [] }
        return CandleSeries.aggregate(fxBars(), minutes: span)
    }

    /// 모은 값이 바뀌면 마지막 봉을 고치고 새 봉을 잇는다. 처음에 봉이 하나도 없었어도 그린다.
    func refreshFx() {
        guard ready, code == FxSymbol.code,
              let data = try? JSONEncoder().encode(Array(fxCandles(period).suffix(3))),
              let json = String(data: data, encoding: .utf8) else { return }
        run("kei.updateBars(\(json), true)")
    }

    private func deliver(_ id: Int, bars: [Candle], more: Bool) {
        guard let data = try? JSONEncoder().encode(bars), let json = String(data: data, encoding: .utf8) else { return }
        run("kei.deliver(\(id), \(json), \(more))")
    }

    // MARK: 자바스크립트 메시지

    fileprivate func receive(_ body: [String: Any]) {
        switch body["type"] as? String {
        case "ready":
            ready = true
            restoreIndicators()
            let (type, span) = period.jsArguments
            run("kei.setPeriod('\(type)', \(span))")
            applySymbolIfReady()
        case "getBars":
            let periodInfo = body["period"] as? [String: Any]
            guard let id = body["id"] as? Int,
                  let loadType = body["loadType"] as? String,
                  let ticker = body["ticker"] as? String,
                  let period = ChartPeriod(type: periodInfo?["type"] as? String ?? "", span: periodInfo?["span"] as? Int ?? 1)
            else { return }
            loadBars(id: id, loadType: loadType, timestamp: body["timestamp"] as? Double, period: period, ticker: ticker)
        case "hover":
            readout.hovered = Self.candle(body["bar"])
        case "latest":
            readout.latest = Self.candle(body["bar"])
        case "indicators":
            let active = (body["active"] as? [String]) ?? []
            indicators = Set(active)
            if indicatorsRestored { prefsStore.save(ChartPrefsFile(indicators: active)) }
        default:
            break
        }
    }

    private static func candle(_ value: Any?) -> Candle? {
        guard let o = value as? [String: Any], let ts = o["timestamp"] as? Double else { return nil }
        func n(_ key: String) -> Double { (o[key] as? Double) ?? 0 }
        return Candle(timestamp: Int(ts), open: n("open"), high: n("high"), low: n("low"), close: n("close"), volume: Int(n("volume")))
    }
}

private extension ChartPeriod {
    var jsArguments: (type: String, span: Int) {
        switch self {
        case .minute(let span): return ("minute", span)
        case .day: return ("day", 1)
        case .week: return ("week", 1)
        case .month: return ("month", 1)
        }
    }
}

/// WKUserContentController 가 핸들러를 강하게 잡아 생기는 순환 참조를 피한다.
private final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    private weak var target: ChartController?
    init(_ target: ChartController) { self.target = target }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        Task { @MainActor in self.target?.receive(body) }
    }
}

struct ChartWebView: NSViewRepresentable {
    let controller: ChartController
    func makeNSView(context: Context) -> WKWebView { controller.webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
