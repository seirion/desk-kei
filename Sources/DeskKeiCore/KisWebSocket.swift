import Foundation

/// KIS 실시간 시세 WebSocket. 끊기면 3초 후 자동 재연결하고 구독을 복원한다.
/// 모든 콜백은 메인 스레드에서 호출된다.
public final class KisWebSocket: NSObject {
    public static let url = URL(string: "ws://ops.koreainvestment.com:21000")!

    private let approvalKey: String
    private let customerId: String
    private var task: URLSessionWebSocketTask?
    private var decoder = RealtimeDecoder()
    private var wantsConnection = false
    private var reconnectWork: DispatchWorkItem?

    /// 주식 체결 구독: 종목코드 → tr_id (해지할 때 구독한 tr_id 를 그대로 쓰려고 기억한다)
    private var tradeCodes: [String: String] = [:]
    private var bookCodes = Set<String>()
    /// 주식선물옵션 호가 구독: 단축코드 → tr_id
    private var futuresBooks: [String: String] = [:]
    /// 주식선물옵션 체결가 구독: 단축코드 → tr_id
    private var futuresTrades: [String: String] = [:]
    private var executionKey: String?

    public var onEvent: ((RealtimeEvent) -> Void)?
    public var onStatusChange: ((Bool) -> Void)?
    /// 연결이 (재)성립된 직후 호출. 시간대가 바뀌어 tr_id 가 달라졌을 수 있어 재구독하는 용도.
    public var onConnected: (() -> Void)?

    public init(approvalKey: String, customerId: String) {
        self.approvalKey = approvalKey
        self.customerId = customerId
        super.init()
    }

    // MARK: 연결

    public func connect() {
        wantsConnection = true
        guard task == nil else { return }
        decoder = RealtimeDecoder()
        // 연결마다 세션을 따로 만든다. 세션은 무효화되기 전까지 delegate(self)와 끝난 task 를 붙들고 있다.
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
        let t = session.webSocketTask(with: Self.url)
        task = t
        t.resume()
        session.finishTasksAndInvalidate()
        receive(t)
    }

    public func disconnect() {
        wantsConnection = false
        reconnectWork?.cancel()
        reconnectWork = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
    }

    public var isConnected: Bool { task?.state == .running && opened }
    private var opened = false

    private func receive(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.task === t else { return }
                switch result {
                case .success(let message):
                    if case .string(let s) = message { self.handle(s) }
                    self.receive(t)
                case .failure:
                    self.handleClosed(t)
                }
            }
        }
    }

    private func handleClosed(_ t: URLSessionWebSocketTask) {
        guard task === t else { return }
        task = nil
        opened = false
        onStatusChange?(false)
        guard wantsConnection else { return }
        let work = DispatchWorkItem { [weak self] in self?.connect() }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    private func handle(_ raw: String) {
        switch decoder.decode(raw) {
        case .ping(let s): task?.send(.string(s)) { _ in }
        case .event(let e): onEvent?(e)
        case .ignored: break
        }
    }

    // MARK: 구독

    /// 체결 구독 (기존 구독은 유지). krxOnly 면 시간대와 관계없이 KRX 체결(애프터마켓 포함)만 받는다.
    public func subscribeTrades(_ codes: [String], krxOnly: Bool = false) {
        let trId = !krxOnly && MarketClock.isNxtHour() ? "H0NXCNT0" : "H0STCNT0"
        for code in codes where tradeCodes[code] == nil {
            tradeCodes[code] = trId
            send(trId: trId, key: code, subscribe: true)
        }
    }

    public func subscribeOrderBook(_ codes: [String]) {
        for code in codes where bookCodes.insert(code).inserted {
            sendBook(code, subscribe: true)
        }
    }

    /// 주식선물(H0ZFASP0)·주식옵션(H0ZOASP0) 실시간 호가(최대 10호가)를 code 하나로 맞춘다. nil 이면 해지만 한다.
    /// 다른 구독은 건드리지 않는다.
    public func setFuturesBook(code: String?, kind: FuturesKind) {
        var wanted: [String: String] = [:]
        if let code { wanted[code] = kind.isOption ? "H0ZOASP0" : "H0ZFASP0" }
        for (c, trId) in futuresBooks where wanted[c] != trId {
            send(trId: trId, key: c, subscribe: false)
            futuresBooks[c] = nil
        }
        for (c, trId) in wanted where futuresBooks[c] == nil {
            futuresBooks[c] = trId
            send(trId: trId, key: c, subscribe: true)
        }
    }

    /// 주식선물(H0ZFCNT0)·주식옵션(H0ZOCNT0) 실시간 체결가. 주어진 목록에 맞춰 구독을 추가하고 빠진 것은 해지한다.
    public func setFuturesTrades(_ items: [(code: String, kind: FuturesKind)]) {
        var wanted: [String: String] = [:]
        for item in items { wanted[item.code] = item.kind.isOption ? "H0ZOCNT0" : "H0ZFCNT0" }
        for (code, trId) in futuresTrades where wanted[code] != trId {
            send(trId: trId, key: code, subscribe: false)
            futuresTrades[code] = nil
        }
        for (code, trId) in wanted where futuresTrades[code] == nil {
            futuresTrades[code] = trId
            send(trId: trId, key: code, subscribe: true)
        }
    }

    public func subscribeExecutions() {
        guard !customerId.isEmpty else { return }
        executionKey = customerId
        send(trId: "H0STCNI0", key: customerId, subscribe: true)
    }

    public func unsubscribeAll() {
        for (code, trId) in tradeCodes { send(trId: trId, key: code, subscribe: false) }
        for code in bookCodes { sendBook(code, subscribe: false) }
        for (code, trId) in futuresBooks { send(trId: trId, key: code, subscribe: false) }
        for (code, trId) in futuresTrades { send(trId: trId, key: code, subscribe: false) }
        tradeCodes.removeAll()
        bookCodes.removeAll()
        futuresBooks.removeAll()
        futuresTrades.removeAll()
    }

    private func sendBook(_ code: String, subscribe: Bool) {
        send(trId: MarketClock.isNxtHour() ? "H0NXASP0" : "H0STASP0", key: code, subscribe: subscribe)
    }

    private func send(trId: String, key: String, subscribe: Bool) {
        guard opened, let task else { return }
        let msg: [String: Any] = [
            "header": [
                "approval_key": approvalKey,
                "custtype": "P",
                "tr_type": subscribe ? "1" : "2",
                "content-type": "utf-8",
            ],
            "body": ["input": ["tr_id": trId, "tr_key": key]],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: msg),
              let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { _ in }
    }

    /// 연결 직후 기존 구독 복원
    private func restoreSubscriptions() {
        for (code, trId) in tradeCodes { send(trId: trId, key: code, subscribe: true) }
        bookCodes.forEach { sendBook($0, subscribe: true) }
        for (code, trId) in futuresBooks { send(trId: trId, key: code, subscribe: true) }
        for (code, trId) in futuresTrades { send(trId: trId, key: code, subscribe: true) }
        if let executionKey { send(trId: "H0STCNI0", key: executionKey, subscribe: true) }
    }
}

extension KisWebSocket: URLSessionWebSocketDelegate {
    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        guard task === webSocketTask else { return }
        opened = true
        onStatusChange?(true)
        restoreSubscriptions()
        onConnected?()
    }

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                           didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        handleClosed(webSocketTask)
    }
}
