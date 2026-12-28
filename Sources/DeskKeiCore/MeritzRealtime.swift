import Foundation

/// 메리츠 해외주식 체결 한 건(정규장 `ohhts_exst_cntg`, 주간거래 `ohhts_exst_cntd`). 등락은 크기만 담고 방향은 `sign` 으로 본다.
public struct UsTick: Equatable {
    /// 구독한 거래소와 심볼. 응답의 `iscd`(`OQ@NVDA`)에서 뗀다. 거래소가 없으면 nil.
    public var exchange: String?
    public var symbol: String
    public var price: Double
    public var change: Double
    public var rate: Double
    public var sign: String
    /// 지연 시세(`dely_yn` = 1)
    public var delayed: Bool
    /// 주간거래 체결
    public var daytime: Bool

    public init(exchange: String?, symbol: String, price: Double, change: Double = 0, rate: Double = 0,
                sign: String = "3", delayed: Bool = false, daytime: Bool = false) {
        self.exchange = exchange
        self.symbol = symbol
        self.price = price
        self.change = change
        self.rate = rate
        self.sign = sign
        self.delayed = delayed
        self.daytime = daytime
    }

    /// 주간거래 현재가 응답의 `data`. 주간장이 아니거나 값이 없으면 nil.
    static func daytime(_ d: [String: Any], symbol s: UsSymbol) -> UsTick? {
        let price = BrokerNumber.double(d["dytm_prpr"])
        guard str(d["dytm_mkt_yn"]) == "1", !str(d["iscd"]).isEmpty, price > 0 else { return nil }
        let sign = str(d["dytm_prdy_vrss_sign"])
        return UsTick(exchange: s.exchange, symbol: s.apiSymbol.uppercased(), price: price,
                      change: abs(BrokerNumber.double(d["dytm_prdy_vrss"])),
                      rate: abs(BrokerNumber.double(d["dytm_prdy_ctrt"])),
                      sign: sign.isEmpty ? "3" : sign, daytime: true)
    }
}

public enum MeritzRealtimeMessage: Equatable {
    case tick(UsTick)
    /// 구독 응답. 정상이면 `00000`
    case ack(code: String, message: String)
    case error(code: String, message: String)
    case ignored
}

/// 메리츠 실시간 메시지 해석. 데이터는 `{header, body}`, 구독 응답은 `header.rsp_cd`, 오류는 봉투 없는 최상위 `rsp_cd` 로 온다.
public enum MeritzRealtimeDecoder {
    public static let okCode = "00000"

    public static func decode(_ raw: String) -> MeritzRealtimeMessage {
        guard let data = raw.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return .ignored }
        let header = json["header"] as? [String: Any] ?? [:]

        if header.isEmpty, json["rsp_cd"] != nil {
            return .error(code: str(json["rsp_cd"]), message: message(json))
        }
        if header["rsp_cd"] != nil {
            let code = str(header["rsp_cd"])
            return code == okCode ? .ack(code: code, message: message(header)) : .error(code: code, message: message(header))
        }
        guard let body = json["body"] as? [String: Any] else { return .ignored }
        let price = BrokerNumber.double(body["prpr"])
        var key = str(body["iscd"])
        if key.isEmpty { key = str(header["tr_key"]) }
        guard price > 0, !key.isEmpty else { return .ignored }

        let parts = key.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let sign = str(body["vrss_sign"])
        return .tick(UsTick(exchange: parts.count == 2 ? parts[0].uppercased() : nil,
                            symbol: (parts.count == 2 ? parts[1] : parts[0]).uppercased(),
                            price: price,
                            change: abs(BrokerNumber.double(body["prdy_vrss"])),
                            rate: abs(BrokerNumber.double(body["rsfl_rt"])),
                            sign: sign.isEmpty ? "3" : sign,
                            delayed: str(body["dely_yn"]) == "1",
                            daytime: str(header["tr_cd"]) == MeritzWebSocket.daytimeTrCode))
    }

    private static func message(_ d: [String: Any]) -> String {
        [str(d["rsp_msg"]), str(d["rsp_sub_msg"])].map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " — ")
    }
}

extension UsQuote {
    /// 실시간 체결을 반영한 시세. 이름 등 REST 로 받은 값은 그대로 두고 가격과 등락만 바꾼다.
    /// 전일 종가를 모르면(아직 REST 시세가 없으면) 체결가에서 등락을 거꾸로 계산해 채운다.
    public func applying(_ t: UsTick) -> UsQuote {
        var q = self
        q.price = t.price
        let signed: Double
        switch priceDirection(sign: t.sign) {
        case .up: signed = t.change
        case .down: signed = -t.change
        case .flat: signed = 0
        }
        q.change = signed
        q.rate = priceDirection(sign: t.sign) == .down ? -t.rate : (priceDirection(sign: t.sign) == .up ? t.rate : 0)
        q.sign = t.sign
        q.daytime = t.daytime
        if prevClose <= 0 { q.prevClose = t.price - signed }
        return q
    }
}

/// 메리츠 실시간 WebSocket(`wss://openapi.imeritz.com:29443/websocket`)으로 미국 종목 체결가를 받는다.
/// 접속점이 하나이고 구독 메시지의 `tr_cd` 로 종류를 정한다. 인증은 접속이 아니라 구독 메시지의 `Bearer` 토큰이다.
/// 끊기면 간격을 늘려 가며 다시 접속하고 구독을 복원한다. 콜백은 모두 메인 스레드에서 부른다.
///
/// 구독 한도는 세션당 20건이다(HTS ID 하나에 2세션). 넘는 종목은 구독하지 않고 REST 조회에 맡긴다.
public final class MeritzWebSocket: NSObject {
    public static let url = URL(string: "wss://openapi.imeritz.com:29443/websocket")!
    public static let maxSubscriptions = 20
    /// 해외주식 정규장 체결과 주간거래 체결. 서로의 시간대에는 오지 않아 시간대에 맞는 하나만 구독한다(호가는 구독하지 않음).
    static let regularTrCode = "ohhts_exst_cntg"
    static let daytimeTrCode = "ohhts_exst_cntd"

    private let client: MeritzClient
    private let url: URL
    private var task: URLSessionWebSocketTask?
    private var opened = false
    private var wanted: [String: UsSymbol] = [:]
    private var daytime = false
    /// 구독한 key → tr_cd
    private var subscribed: [String: String] = [:]
    private var reconnectWork: DispatchWorkItem?
    private var pingTimer: Timer?
    private var failures = 0
    private var tokenRetried = false

    public var onTick: ((UsSymbol, UsTick) -> Void)?
    /// 사용자에게 보여 줄 오류. 구독 응답이 거절됐거나 토큰을 못 받았을 때.
    public var onError: ((String) -> Void)?
    public var onStatusChange: ((Bool) -> Void)?

    public init(client: MeritzClient, url: URL = MeritzWebSocket.url) {
        self.client = client
        self.url = url
        super.init()
    }

    deinit { pingTimer?.invalidate() }

    public var isConnected: Bool { opened && task?.state == .running }

    static func key(_ s: UsSymbol) -> String { "\(s.exchange)@\(s.apiSymbol.uppercased())" }

    /// 구독할 종목을 이 목록으로 맞춘다. 비어 있으면 연결을 닫는다. `daytime` 이 바뀌면 같은 연결에서 구독 종류를 갈아 끼운다.
    public func setSymbols(_ symbols: [UsSymbol], daytime: Bool = false) {
        self.daytime = daytime
        var next: [String: UsSymbol] = [:]
        for s in symbols.prefix(Self.maxSubscriptions) { next[Self.key(s)] = s }
        wanted = next
        if next.isEmpty {
            disconnect()
        } else if task == nil {
            connect()
        } else {
            sync()
        }
    }

    public func disconnect() {
        wanted = [:]
        reconnectWork?.cancel()
        reconnectWork = nil
        stopPing()
        let t = task
        task = nil
        if opened { onStatusChange?(false) }
        opened = false
        subscribed = [:]
        t?.cancel(with: .goingAway, reason: nil)
    }

    private func connect() {
        guard task == nil else { return }
        // 연결마다 세션을 따로 만든다. 세션은 무효화되기 전까지 delegate(self)와 끝난 task 를 붙들고 있다.
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
        let t = session.webSocketTask(with: url)
        task = t
        t.resume()
        session.finishTasksAndInvalidate()
        receive(t)
    }

    private func receive(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.task === t else { return }
                switch result {
                case .success(let message):
                    switch message {
                    case .string(let s): self.handle(s)
                    case .data(let d): if let s = String(data: d, encoding: .utf8) { self.handle(s) }
                    @unknown default: break
                    }
                    self.receive(t)
                case .failure:
                    self.closed(t)
                }
            }
        }
    }

    private func closed(_ t: URLSessionWebSocketTask) {
        guard task === t else { return }
        task = nil
        stopPing()
        if opened { onStatusChange?(false) }
        opened = false
        subscribed = [:]
        guard !wanted.isEmpty else { return }
        failures += 1
        // 3초부터 두 배씩 늘려 최대 60초. 세션 한도 초과처럼 계속 거절되는 경우에 서버를 두드리지 않게 한다.
        let delay = min(60.0, 3.0 * pow(2.0, Double(min(failures - 1, 5))))
        let work = DispatchWorkItem { [weak self] in self?.connect() }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func handle(_ raw: String) {
        switch MeritzRealtimeDecoder.decode(raw) {
        case .tick(let tick):
            failures = 0
            tokenRetried = false
            guard let symbol = match(tick) else { return }
            onTick?(symbol, tick)
        case .ack:
            failures = 0
            tokenRetried = false
        case .error(let code, let message):
            if MeritzClient.tokenDeadCodes.contains(code), !tokenRetried {
                // 토큰이 무효하면 버리고 구독을 새 토큰으로 다시 보낸다(한 번만).
                tokenRetried = true
                client.invalidateToken()
                subscribed = [:]
                sync()
                return
            }
            onError?([code, message].filter { !$0.isEmpty }.joined(separator: " "))
        case .ignored:
            break
        }
    }

    /// 체결이 어느 구독 종목의 것인지. 응답 `iscd` 에 거래소가 있으면 거래소까지, 없으면 심볼만 맞춰 본다.
    private func match(_ tick: UsTick) -> UsSymbol? {
        if let ex = tick.exchange { return wanted["\(ex)@\(tick.symbol)"] }
        let found = wanted.values.filter { $0.apiSymbol.uppercased() == tick.symbol }
        return found.count == 1 ? found.first : nil
    }

    // MARK: 구독

    /// 연결된 상태에서 구독 목록을 `wanted` 에 맞춘다. 토큰은 비동기로 받으므로 보낼 목록을 먼저 확정해 둔다.
    private func sync() {
        guard opened, let task else { return }
        let code = daytime ? Self.daytimeTrCode : Self.regularTrCode
        let add = wanted.keys.filter { subscribed[$0] != code }
        let remove = subscribed.filter { wanted[$0.key] == nil || $0.value != code }
        guard !add.isEmpty || !remove.isEmpty else { return }
        for k in remove.keys { subscribed[k] = nil }
        for k in add { subscribed[k] = code }
        Task { [weak self, client] in
            do {
                let token = try await client.accessToken()
                DispatchQueue.main.async {
                    guard let self, self.task === task else { return }
                    for (k, old) in remove { self.send(task, token: token, trCode: old, key: k, subscribe: false) }
                    for k in add { self.send(task, token: token, trCode: code, key: k, subscribe: true) }
                }
            } catch {
                let text = error.localizedDescription
                DispatchQueue.main.async {
                    guard let self, self.task === task else { return }
                    for k in add { self.subscribed[k] = nil }
                    self.onError?(text)
                }
            }
        }
    }

    private func send(_ task: URLSessionWebSocketTask, token: String, trCode: String, key: String, subscribe: Bool) {
        let msg: [String: Any] = [
            "header": ["token": "Bearer \(token)", "tr_type": subscribe ? "1" : "2"],
            "body": ["tr_cd": trCode, "tr_key": key],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: msg), let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { _ in }
    }

    // MARK: 연결 유지

    private func startPing() {
        stopPing()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            guard let self, let t = self.task else { return }
            t.sendPing { error in
                if error != nil { DispatchQueue.main.async { self.closed(t) } }
            }
        }
    }

    private func stopPing() {
        pingTimer?.invalidate()
        pingTimer = nil
    }
}

extension MeritzWebSocket: URLSessionWebSocketDelegate {
    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        guard task === webSocketTask else { return }
        opened = true
        subscribed = [:]
        onStatusChange?(true)
        startPing()
        sync()
    }

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                           didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        closed(webSocketTask)
    }
}
