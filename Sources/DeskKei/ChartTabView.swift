import DeskKeiCore
import SwiftUI

/// 차트 메인 화면. 종목과 최근 종목 기록은 주문 화면과 따로 가진다.
struct ChartTabView: View {
    @EnvironmentObject var model: AppModel

    @State private var prefs = JSONStore("chart_stocks.json").load(ChartStockPrefsFile.self)
        ?? JSONStore("order.json").load(ChartStockPrefsFile.self) ?? ChartStockPrefsFile()
    @State private var code = ""
    @State private var name = ""
    @State private var currentPrice: KisPrice?
    @State private var started = false

    private let prefsStore = JSONStore("chart_stocks.json")

    var body: some View {
        // 웹뷰는 처음 이 화면을 열 때 만들고, 이후에는 숨겨 두어 상태를 유지한다.
        Group {
            if started {
                ChartView(live: model.live, client: { model.marketClient }, usClient: { model.usClient },
                          active: model.tab == .chart, code: code, name: name, currentPrice: currentPrice, recent: prefs.recent, onRemoveRecent: removeRecent) { code, name in
                    Task { await select(code: code, name: name) }
                }
            } else {
                Color.clear
            }
        }
        .onChange(of: model.tab) { tab in
            if tab == .chart { start() }
        }
        .onAppear { if model.tab == .chart { start() } }
        .onChange(of: model.chartRequestToken) { _ in
            Task { await select(code: model.chartCode, name: model.chartRequestName) }
        }
    }

    private func start() {
        guard !started else { return }
        started = true
        let startCode = model.chartCode.isEmpty ? prefs.last.code : model.chartCode
        let startName = model.stocks[startCode]?.nameKr ?? prefs.last.name
        Task { await select(code: startCode, name: startName) }
    }

    private func removeRecent(code: String) {
        prefs.removeRecent(code: code)
        prefsStore.save(prefs)
    }

    private func select(code newCode: String, name newName: String) async {
        code = newCode
        let isFx = newCode == FxSymbol.code
        name = isFx ? FxSymbol.name : UsSymbol(code: newCode) != nil
            ? (model.usIndex[newCode] != nil ? model.watchName(newCode) : newName)
            : (model.stocks[newCode]?.nameKr ?? newName)
        prefs.touch(code: newCode, name: name)
        prefsStore.save(prefs)
        currentPrice = nil
        model.chartStockChanged(code: newCode)

        guard !isFx, UsSymbol(code: newCode) == nil, let client = model.marketClient else { return }
        let p = try? await client.price(code: newCode)
        guard code == newCode else { return }   // 그 사이 다른 종목을 골랐으면 버린다
        currentPrice = p
    }
}
