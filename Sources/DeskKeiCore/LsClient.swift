import Foundation

/// LS증권 Open API 클라이언트 (https://openapi.ls-sec.co.kr:8080). 인증, 잔고, 주식 주문·정정·취소·주문내역을 지원한다.
/// 계좌는 앱키(토큰)에 묶여 있어 계좌번호·비밀번호를 보내지 않는다.
public final class LsClient: TradingBroker {
    public static let baseURL = URL(string: "https://openapi.ls-sec.co.kr:8080")!
    /// 토큰이 유효하지 않거나 만료됐을 때의 rsp_cd
    static let tokenErrorCodes: Set<String> = ["IGW00121", "IGW00123"]
    /// 연속조회(tr_cont) 최대 횟수
    static let maxPages = 5
    static let orderPath = "stock/order"
    static let accountPath = "stock/accno"

    let account: BrokerAccount
    private let session: URLSession
    private let tokens: BrokerTokenCache

    public init(account: BrokerAccount, session: URLSession = .shared, tokenStore: JSONStore = JSONStore("tokens.json")) {
        self.account = account
        self.session = session
        self.tokens = BrokerTokenCache(store: tokenStore, key: "ls:" + String(account.appKey.prefix(12)))
    }

    // MARK: 인증

    public func verify() async throws { _ = try await accessToken() }

    func accessToken() async throws -> String {
        guard account.hasCredentials else { throw KisError.notConfigured }
        if let t = tokens.load() { return t }
        let (json, _) = try await BrokerHTTP.request(session: session, method: "POST", url: Self.baseURL.appendingPathComponent("oauth2/token"), headers: [:], form: [
            "grant_type": "client_credentials",
            "appkey": account.appKey,
            "appsecretkey": account.appSecret,
            "scope": "oob",
        ])
        guard let token = json["access_token"] as? String, !token.isEmpty else {
            let msg = str(json["error_description"] ?? json["rsp_msg"])
            throw KisError(msg.isEmpty ? "LS 토큰 발급 실패" : "LS 토큰 오류: \(msg)")
        }
        tokens.save(token, expiresAt: Self.expiry(seconds: BrokerNumber.int(json["expires_in"] ?? json["expire_in"])))
        return token
    }

    /// 안내가 "24시간"과 "다음 날 07시까지"로 엇갈려 둘 중 이른 시각을 만료로 본다.
    static func expiry(seconds: Int, now: Date = Date()) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Seoul")!
        let byLifetime = now.addingTimeInterval(TimeInterval(seconds > 0 ? seconds : 86_400))
        let nextSeven = calendar.nextDate(after: now, matching: DateComponents(hour: 7), matchingPolicy: .nextTime)
        return min(byLifetime, nextSeven ?? byLifetime)
    }

    // MARK: 호출

    /// 한 번 호출한다. 토큰이 무효하면 버리고 새로 받아 한 번만 다시 시도한다.
    /// 성공 코드가 TR 마다 달라(00000·00040·00136 등) 판정은 호출한 쪽이 응답 내용으로 한다.
    func call(path: String, trCode: String, perSecond: Int, body: [String: Any], nextKey: String = "") async throws -> (json: [String: Any], next: String?) {
        func attempt() async throws -> (json: [String: Any], next: String?) {
            let token = try await accessToken()
            await RequestRateLimiter.shared.wait(key: "ls:\(account.appKey.prefix(12)):\(trCode)", perSecond: perSecond)
            let (json, http) = try await BrokerHTTP.post(session: session, url: Self.baseURL.appendingPathComponent(path), headers: [
                "authorization": "Bearer \(token)",
                "tr_cd": trCode,
                "tr_cont": nextKey.isEmpty ? "N" : "Y",
                "tr_cont_key": nextKey,
            ], body: body)
            if Self.tokenErrorCodes.contains(str(json["rsp_cd"])) { throw TokenRejected() }
            guard (200..<300).contains(http.statusCode), !json.isEmpty else {
                throw Self.failure(json, fallback: "LS 요청 실패: HTTP \(http.statusCode)")
            }
            let more = http.value(forHTTPHeaderField: "tr_cont") == "Y"
            let key = http.value(forHTTPHeaderField: "tr_cont_key") ?? ""
            return (json, more && !key.isEmpty ? key : nil)
        }
        do { return try await attempt() }
        catch is TokenRejected {
            tokens.clear()
            do { return try await attempt() }
            catch is TokenRejected { throw KisError("LS 토큰이 유효하지 않습니다. 앱 키와 시크릿 키를 확인해 주세요.") }
        }
    }

    private struct TokenRejected: Error {}

    static func failure(_ json: [String: Any], fallback: String = "LS 요청 실패") -> KisError {
        let msg = str(json["rsp_msg"])
        return KisError(msg.isEmpty ? fallback : "LS 오류: \(msg)", code: str(json["rsp_cd"]))
    }

    /// 조회 응답은 `00` 으로 시작하는 코드를 정상으로 본다.
    static func checkQuery(_ json: [String: Any]) throws {
        guard str(json["rsp_cd"]).hasPrefix("00") else { throw failure(json) }
    }

    // MARK: 잔고

    public func balance() async throws -> (assets: [AssetItem], summary: AccountSummary) {
        // t0424 주식잔고2: 평균단가·체결기준·정규장·제비용 포함
        var first: [String: Any] = [:]
        var rows: [[String: Any]] = []
        var cursor = ""
        var next = ""
        for page in 0..<Self.maxPages {
            let r = try await call(path: Self.accountPath, trCode: "t0424", perSecond: 2, body: [
                "t0424InBlock": ["prcgb": "1", "chegb": "2", "dangb": "0", "charge": "1", "cts_expcode": cursor],
            ], nextKey: next)
            try Self.checkQuery(r.json)
            let summary = r.json["t0424OutBlock"] as? [String: Any] ?? [:]
            if page == 0 { first = summary }
            rows += (r.json["t0424OutBlock1"] as? [[String: Any]]) ?? []
            guard let key = r.next, key != next else { break }
            next = key
            cursor = str(summary["cts_expcode"])
        }

        // CSPAQ22200 예수금·주문가능금액
        let deposit = try await call(path: Self.accountPath, trCode: "CSPAQ22200", perSecond: 1, body: [
            "CSPAQ22200InBlock1": ["BalCreTp": "1"],
        ]).json
        try Self.checkQuery(deposit)
        return Self.makeBalance(summary: first, rows: rows, deposit: deposit["CSPAQ22200OutBlock2"] as? [String: Any] ?? [:])
    }

    /// 전일 종가가 없어 일간 손익은 0 으로 둔다.
    static func makeBalance(summary s: [String: Any], rows: [[String: Any]], deposit d: [String: Any]) -> (assets: [AssetItem], summary: AccountSummary) {
        let assets: [AssetItem] = rows.compactMap { r in
            let qty = BrokerNumber.int(r["janqty"])
            guard qty > 0 else { return nil }
            return AssetItem(
                code: str(r["expcode"]).trimmingCharacters(in: .whitespaces).removingPrefix("A"),
                nameKr: str(r["hname"]).trimmingCharacters(in: .whitespaces),
                holdingQty: qty,
                purchaseAvgPrice: BrokerNumber.double(r["pamt"]),
                purchaseAmount: BrokerNumber.int(r["mamt"]),
                currentPrice: BrokerNumber.int(r["price"]),
                priceChange: 0,
                priceChangeRate: 0,
                evaluationAmount: BrokerNumber.int(r["appamt"]),
                profitLossAmount: BrokerNumber.int(r["dtsunik"]),
                profitLossRate: BrokerNumber.double(r["sunikrt"])
            )
        }

        var summary = AccountSummary()
        summary.stockEvaluationAmount = BrokerNumber.int(s["tappamt"])
        summary.totalEvaluationAmount = BrokerNumber.int(s["sunamt"])
        summary.netAssetAmount = summary.totalEvaluationAmount
        summary.purchaseAmountTotal = BrokerNumber.int(s["mamt"])
        summary.profitLossTotal = BrokerNumber.int(s["tdtsunik"])
        summary.depositAmount = BrokerNumber.int(d["D2Dps"])
        return (assets, summary)
    }
}

// MARK: - 주문

extension LsClient {
    /// ELW(J)·ETN(Q) 코드는 그대로, 주식·ETF 는 `A` 를 붙여 보낸다.
    static func issueNo(_ code: String) -> String {
        code.first?.isLetter == true ? code : "A" + code
    }

    /// CSPAT00601 현물주문. 매매구분 1:매도 2:매수, 호가유형 00:지정가 03:시장가. 거래소(MbrNo)는 KRX 로 보낸다.
    public func placeOrder(_ req: OrderRequest) async throws -> OrderResult {
        let market = req.type == .market
        return try await order(trCode: "CSPAT00601", perSecond: 10, block: [
            "IsuNo": Self.issueNo(req.code),
            "OrdQty": req.qty,
            "OrdPrc": market ? 0 : req.price,
            "BnsTpCode": req.side == .buy ? "2" : "1",
            "OrdprcPtnCode": market ? "03" : "00",
            "MgntrnCode": "000",
            "LoanDt": "",
            "OrdCndiTpCode": "0",
            "MbrNo": "KRX",
        ])
    }

    /// CSPAT00701 정정. 일부 수량 정정이 명세에 없어 남은 수량 전부의 가격만 바꾼다.
    public func modify(_ item: DailyOrderItem, qty: Int, price: Int) async throws -> OrderResult {
        guard price > 0 else { throw KisError("정정할 단가를 입력해 주세요.") }
        return try await order(trCode: "CSPAT00701", perSecond: 3, block: [
            "OrgOrdNo": Int(item.orderNo) ?? 0,
            "IsuNo": Self.issueNo(item.code),
            "OrdQty": item.remainQty,
            "OrdprcPtnCode": "00",
            "OrdCndiTpCode": "0",
            "OrdPrc": price,
        ])
    }

    /// CSPAT00801 취소 (잔량 전부)
    public func cancel(_ item: DailyOrderItem) async throws -> OrderResult {
        try await order(trCode: "CSPAT00801", perSecond: 3, block: [
            "OrgOrdNo": Int(item.orderNo) ?? 0,
            "IsuNo": Self.issueNo(item.code),
            "OrdQty": item.remainQty,
        ])
    }

    /// 접수되면 OutBlock2 에 주문번호가 온다. 거절돼도 블록은 올 수 있어 번호로 판정한다.
    private func order(trCode: String, perSecond: Int, block: [String: Any]) async throws -> OrderResult {
        let json = try await call(path: Self.orderPath, trCode: trCode, perSecond: perSecond, body: ["\(trCode)InBlock1": block]).json
        let out = json["\(trCode)OutBlock2"] as? [String: Any] ?? [:]
        let orderNo = BrokerNumber.int(out["OrdNo"])
        guard orderNo > 0 else { throw Self.failure(json, fallback: "LS 주문이 접수되지 않았습니다.") }
        return OrderResult(orderNo: String(orderNo), time: MarketClock.timeString())
    }

    /// t0425 당일 주문·체결. 전체를 받아 체결·미체결은 앱에서 거른다. 종목명은 오지 않는다.
    public func dailyOrders(_ filter: CcldFilter) async throws -> [DailyOrderItem] {
        var rows: [[String: Any]] = []
        var cursor = ""
        var next = ""
        for _ in 0..<Self.maxPages {
            let r = try await call(path: Self.accountPath, trCode: "t0425", perSecond: 2, body: [
                "t0425InBlock": ["expcode": "", "chegb": "0", "medosu": "0", "sortgb": "2", "cts_ordno": cursor],
            ], nextKey: next)
            try Self.checkQuery(r.json)
            rows += (r.json["t0425OutBlock1"] as? [[String: Any]]) ?? []
            guard let key = r.next, key != next else { break }
            next = key
            cursor = str((r.json["t0425OutBlock"] as? [String: Any])?["cts_ordno"])
        }
        return Self.makeOrders(rows, filter: filter)
    }

    static func makeOrders(_ rows: [[String: Any]], filter: CcldFilter) -> [DailyOrderItem] {
        rows.compactMap { o in
            func text(_ key: String) -> String { str(o[key]).trimmingCharacters(in: .whitespaces) }
            let side = text("medosu")
            // 취소 요청 자체도 한 줄로 온다. 남은 수량이 있는 주문으로 보지 않는다.
            let canceled = side.contains("취소") || text("ordgb").contains("취소") || text("status").contains("취소")
            let execQty = BrokerNumber.int(o["cheqty"])
            let remain = canceled ? 0 : BrokerNumber.int(o["ordrem"])
            switch filter {
            case .all: break
            case .executed: guard execQty > 0 else { return nil }
            case .pending: guard remain > 0 else { return nil }
            }
            let avg = BrokerNumber.double(o["cheprice"])
            let status: String
            if canceled { status = "취소" }
            else if remain > 0 { status = execQty > 0 ? "일부체결" : "미체결" }
            else if execQty > 0 { status = "체결" }
            else { status = text("status").contains("거부") ? "거부" : "종료" }
            return DailyOrderItem(
                orderNo: String(BrokerNumber.int(o["ordno"])),
                code: text("expcode").removingPrefix("A"),
                nameKr: "",
                side: side.contains("매수") ? .buy : .sell,
                orderQty: BrokerNumber.int(o["qty"]),
                orderPrice: BrokerNumber.int(o["price"]),
                execQty: execQty,
                execAvgPrice: avg,
                execAmount: Int((avg * Double(execQty)).rounded()),
                remainQty: remain,
                orderTime: String(text("ordtime").prefix(6)),
                status: status,
                orderType: text("ordgb"),
                exchange: "",
                canceled: canceled
            )
        }
    }

    /// CSPBQ00200 증거금률별 주문가능수량. 미수를 쓰지 않는 현금 100% 수량·금액을 보여 준다.
    public func buyableInfo(code: String, price: Int) async throws -> BuyableInfo? {
        guard price > 0 else { return nil }
        let json = try await call(path: Self.accountPath, trCode: "CSPBQ00200", perSecond: 1, body: [
            "CSPBQ00200InBlock1": ["BnsTpCode": "2", "IsuNo": Self.issueNo(code), "OrdPrc": price, "RegCommdaCode": "41"],
        ]).json
        try Self.checkQuery(json)
        return Self.makeBuyable(json["CSPBQ00200OutBlock2"] as? [String: Any] ?? [:])
    }

    static func makeBuyable(_ block: [String: Any]) -> BuyableInfo? {
        guard block["MgnRat100MnyOrdAbleQty"] != nil else { return nil }
        return BuyableInfo(maxBuyQty: BrokerNumber.int(block["MgnRat100MnyOrdAbleQty"]),
                           buyableAmount: BrokerNumber.int(block["MgnRat100MnyOrdAbleAmt"]))
    }
}
