import DeskKeiCore
import Foundation

/// 원/달러 환율을 주기적으로 조회해 1분봉으로 모은다. 화면 전체가 다시 그려지지 않게 AppModel 과 분리한다.
@MainActor
final class FxMarket: ObservableObject {
    @Published private(set) var quote: FxQuote?
    @Published private(set) var errorMessage: String?
    /// 1분봉이 바뀔 때마다 증가
    @Published private(set) var revision = 0
    private(set) var bars: [Candle]

    private static let intervalNanos: UInt64 = 5_000_000_000
    private let store = JSONStore("fx_usdkrw.json")
    private var changedAt = Date()
    private var task: Task<Void, Never>?

    init() {
        bars = store.load([Candle].self) ?? []
    }

    func start(client: @escaping () -> KisClient?) {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                if let client = client() { await self?.fetch(client) }
                try? await Task.sleep(nanoseconds: Self.intervalNanos)
            }
        }
    }

    private func fetch(_ client: KisClient) async {
        do {
            let next = try await client.usdKrwQuote()
            if next.price != quote?.price { changedAt = Date() }
            if next != quote { quote = next }
            if errorMessage != nil { errorMessage = nil }
            record(next.price)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func record(_ price: Double) {
        let before = bars.last
        let added = FxCandles.apply(price: price, at: Date(), unchangedFor: Date().timeIntervalSince(changedAt), to: &bars)
        guard bars.last != before else { return }
        // 파일은 봉이 새로 생길 때(1분에 한 번)만 쓴다.
        if added { store.save(bars) }
        revision += 1
    }
}
