import Foundation

/// 키움증권 REST API 클라이언트 (https://api.kiwoom.com). 인증, 잔고, 주식 주문·정정·취소·주문내역을 지원한다.
/// 계좌는 앱키(토큰)에 묶여 있어 주문 요청에는 계좌번호를 보내지 않는다.
public final class KiwoomClient: TradingBroker {
    public static let baseURL = URL(string: "https://api.kiwoom.com")!
    /// 토큰이 무효할 때 서버가 주는 return_code
    static let tokenErrorCode = 3
    /// 이어받기(cont-yn) 최대 횟수
    static let maxPages = 5

    let account: BrokerAccount
    private let session: URLSession
    private let tokens: BrokerTokenCache

    public init(account: BrokerAccount, session: URLSession = .shared, tokenStore: JSONStore = JSONStore("tokens.json")) {
        self.account = account
        self.session = session
        self.tokens = BrokerTokenCache(store: tokenStore, key: "kiwoom:" + String(account.appKey.prefix(12)))
    }

    // MARK: 인증

    public func verify() async throws { _ = try await accessToken() }

    func accessToken() async throws -> String {
        guard account.hasCredentials else { throw KisError.notConfigured }
        if let t = tokens.load() { return t }
        let (json, _) = try await BrokerHTTP.post(session: session, url: Self.baseURL.appendingPathComponent("oauth2/token"), headers: [:], body: [
            "grant_type": "client_credentials",
            "appkey": account.appKey,
            "secretkey": account.appSecret,
        ])
        guard int(json["return_code"]) == 0, let token = json["token"] as? String, !token.isEmpty else {
            let msg = str(json["return_msg"])
            throw KisError(msg.isEmpty ? "키움 토큰 발급 실패" : "키움 토큰 오류: \(msg)")
        }
        tokens.save(token, expiresAt: Self.expiry(str(json["expires_dt"])))
        return token
    }

    /// 만료 시각 "yyyyMMddHHmmss" (KST). 읽지 못하면 24시간 뒤로 본다.
    static func expiry(_ text: String, now: Date = Date()) -> Date {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Seoul")
        f.dateFormat = "yyyyMMddHHmmss"
        return f.date(from: text) ?? now.addingTimeInterval(86_400)
    }

    // MARK: 호출

    /// 한 번 호출한다. 토큰이 무효하면 버리고 새로 받아 한 번만 다시 시도한다.
    /// 응답 본문과 이어받기 정보(cont-yn / next-key)를 돌려준다.
    func call(path: String, apiId: String, body: [String: String], nextKey: String = "") async throws -> (json: [String: Any], next: String?) {
        func attempt() async throws -> (json: [String: Any], next: String?) {
            let token = try await accessToken()
            // 호출 한도는 TR 당 초당 5건이고, 계좌 조회 TR(kt000xx)은 1건이다.
            await RequestRateLimiter.shared.wait(key: "kiwoom:\(account.appKey.prefix(12)):\(apiId)",
                                                 perSecond: apiId.hasPrefix("kt000") ? 1 : 5)
            let (json, http) = try await BrokerHTTP.post(session: session, url: Self.baseURL.appendingPathComponent(path), headers: [
                "authorization": "Bearer \(token)",
                "api-id": apiId,
                "cont-yn": nextKey.isEmpty ? "N" : "Y",
                "next-key": nextKey,
            ], body: body)
            let code = int(json["return_code"])
            if code == Self.tokenErrorCode { throw TokenRejected() }
            guard (200..<300).contains(http.statusCode), code == 0 else {
                let msg = str(json["return_msg"])
                throw KisError(msg.isEmpty ? "키움 요청 실패: HTTP \(http.statusCode)" : "키움 오류: \(msg)")
            }
            let more = http.value(forHTTPHeaderField: "cont-yn") == "Y"
            let key = http.value(forHTTPHeaderField: "next-key") ?? ""
            return (json, more && !key.isEmpty ? key : nil)
        }
        do { return try await attempt() }
        catch is TokenRejected {
            tokens.clear()
            do { return try await attempt() }
            catch is TokenRejected { throw KisError("키움 토큰이 유효하지 않습니다. 앱 키와 시크릿 키를 확인해 주세요.") }
        }
    }

    private struct TokenRejected: Error {}

    // MARK: 잔고

    public func balance() async throws -> (assets: [AssetItem], summary: AccountSummary) {
        // kt00018 계좌평가잔고내역: 요약은 첫 페이지 최상위, 종목은 acnt_evlt_remn_indv_tot
        let body = [
            "acnt_no": account.accountNo,
            "acnt_pw": account.password,
            "qry_tp": "0",
            "dmst_stex_tp": "KRX",
            "inqr_tp_code": "0",
            "hist_dt": "",
            "stk_cd": "",
            "etf_tp_code": "0",
            "blnc_tp_code": "0",
            "ccld_tp_code": "0",
            "ord_gb_code": "0",
            "prdt_cd": "0",
            "inqr_cond_tp_code": "0",
            "inqr_sort_tp_code": "0",
        ]
        var first: [String: Any] = [:]
        var rows: [[String: Any]] = []
        var next = ""
        for page in 0..<Self.maxPages {
            let r = try await call(path: "api/dostk/acnt", apiId: "kt00018", body: body, nextKey: next)
            if page == 0 { first = r.json }
            rows += (r.json["acnt_evlt_remn_indv_tot"] as? [[String: Any]]) ?? []
            guard let key = r.next, key != next else { break }
            next = key
        }

        // kt00001 예수금상세현황
        let deposit = try await call(path: "api/dostk/acnt", apiId: "kt00001", body: [
            "acnt_no": account.accountNo,
            "acnt_prdt_cd": "01",
            "base_dt": "",
            "qry_tp": "0",
        ]).json
        return Self.makeBalance(summary: first, rows: rows, deposit: deposit)
    }

    /// 응답 JSON 을 앱 모델로 바꾼다. 가격은 부호를 떼고 손익만 부호를 유지한다.
    static func makeBalance(summary s: [String: Any], rows: [[String: Any]], deposit d: [String: Any]) -> (assets: [AssetItem], summary: AccountSummary) {
        var assets: [AssetItem] = []
        for r in rows {
            let qty = BrokerNumber.int(r["rmnd_qty"])
            guard qty > 0 else { continue }
            let price = abs(BrokerNumber.int(r["cur_prc"]))
            let prev = abs(BrokerNumber.int(r["pred_close_pric"]))
            let change = prev > 0 && price > 0 ? price - prev : 0
            let avg = abs(BrokerNumber.double(r["pur_pric"]))
            let purchase = BrokerNumber.int(r["pur_amt"])
            assets.append(AssetItem(
                code: str(r["stk_cd"]).trimmingCharacters(in: .whitespaces).removingPrefix("A"),
                nameKr: str(r["stk_nm"]).trimmingCharacters(in: .whitespaces),
                holdingQty: qty,
                purchaseAvgPrice: avg,
                purchaseAmount: purchase != 0 ? purchase : Int((avg * Double(qty)).rounded()),
                currentPrice: price,
                priceChange: change,
                priceChangeRate: prev > 0 ? Double(change) / Double(prev) * 100 : 0,
                evaluationAmount: abs(BrokerNumber.int(r["evlt_amt"])),
                profitLossAmount: BrokerNumber.int(r["evltv_prft"]),
                profitLossRate: BrokerNumber.double(r["prft_rt"])
            ))
        }

        var summary = AccountSummary()
        summary.stockEvaluationAmount = BrokerNumber.int(s["tot_evlt_amt"])
        summary.totalEvaluationAmount = BrokerNumber.int(s["prsm_dpst_aset_amt"])
        summary.netAssetAmount = summary.totalEvaluationAmount
        summary.purchaseAmountTotal = BrokerNumber.int(s["tot_pur_amt"])
        summary.profitLossTotal = BrokerNumber.int(s["tot_evlt_pl"])
        // 예수금(D+2): d2_entra 가 0 이면 100stk_ord_alow_amt 로 대신한다
        let d2 = BrokerNumber.int(d["d2_entra"])
        summary.depositAmount = d2 != 0 ? d2 : BrokerNumber.int(d["100stk_ord_alow_amt"])
        return (assets, summary)
    }
}

// MARK: - 주문

extension KiwoomClient {
    static let orderPath = "api/dostk/ordr"
    static let accountPath = "api/dostk/acnt"

    /// kt10000 매수 / kt10001 매도. 거래소는 키움이 고르는 SOR 로 보낸다. 매매구분 0:보통(지정가), 3:시장가.
    public func placeOrder(_ req: OrderRequest) async throws -> OrderResult {
        let market = req.type == .market
        return try await order(apiId: req.side == .buy ? "kt10000" : "kt10001", body: [
            "dmst_stex_tp": "SOR",
            "stk_cd": req.code,
            "ord_qty": String(req.qty),
            "ord_uv": market ? "" : String(req.price),
            "trde_tp": market ? "3" : "0",
            "cond_uv": "",
        ])
    }

    /// kt10002 정정. `qty` 가 잔량과 같으면 "0"(잔량 전부)으로 보낸다. 조회한 뒤 일부가 체결돼도 거절되지 않게 하려는 것이다.
    public func modify(_ item: DailyOrderItem, qty: Int, price: Int) async throws -> OrderResult {
        guard price > 0 else { throw KisError("정정할 단가를 입력해 주세요.") }
        return try await order(apiId: "kt10002", body: [
            "dmst_stex_tp": Self.exchange(item.exchange),
            "orig_ord_no": item.orderNo,
            "stk_cd": item.code,
            "mdfy_qty": qty == item.remainQty ? "0" : String(qty),
            "mdfy_uv": String(price),
            "mdfy_cond_uv": "",
        ])
    }

    /// kt10003 취소 (잔량 전부)
    public func cancel(_ item: DailyOrderItem) async throws -> OrderResult {
        try await order(apiId: "kt10003", body: [
            "dmst_stex_tp": Self.exchange(item.exchange),
            "orig_ord_no": item.orderNo,
            "stk_cd": item.code,
            "cncl_qty": "0",
        ])
    }

    private func order(apiId: String, body: [String: String]) async throws -> OrderResult {
        let json = try await call(path: Self.orderPath, apiId: apiId, body: body).json
        return OrderResult(orderNo: str(json["ord_no"]).trimmingCharacters(in: .whitespaces), time: MarketClock.timeString())
    }

    /// 정정·취소는 원주문의 거래소로 보낸다. 알 수 없는 값이면 앱이 주문을 내는 SOR 로 본다.
    static func exchange(_ text: String) -> String {
        ["KRX", "NXT", "SOR"].contains(text) ? text : "SOR"
    }

    /// kt00007 당일 주문체결내역 (qry_tp 1:주문순, 3:미체결, 4:체결내역만)
    public func dailyOrders(_ filter: CcldFilter) async throws -> [DailyOrderItem] {
        let query: String
        switch filter {
        case .all: query = "1"
        case .executed: query = "4"
        case .pending: query = "3"
        }
        let body = [
            "ord_dt": MarketClock.todayString(),
            "qry_tp": query,
            "stk_bond_tp": "1",
            "sell_tp": "0",
            "stk_cd": "",
            "fr_ord_no": "",
            "dmst_stex_tp": "%",
        ]
        var rows: [[String: Any]] = []
        var next = ""
        for _ in 0..<Self.maxPages {
            let r = try await call(path: Self.accountPath, apiId: "kt00007", body: body, nextKey: next)
            rows += (r.json["acnt_ord_cntr_prps_dtl"] as? [[String: Any]]) ?? []
            guard let key = r.next, key != next else { break }
            next = key
        }
        return Self.makeOrders(rows, filter: filter)
    }

    static func makeOrders(_ rows: [[String: Any]], filter: CcldFilter) -> [DailyOrderItem] {
        rows.compactMap { o in
            func text(_ key: String) -> String { str(o[key]).trimmingCharacters(in: .whitespaces) }
            let side = text("io_tp_nm")
            // 취소 요청 자체도 한 줄로 온다. 남은 수량이 있는 주문으로 보지 않는다.
            let canceled = text("mdfy_cncl").contains("취소") || side.contains("취소")
            let execQty = abs(BrokerNumber.int(o["cntr_qty"]))
            let remain = canceled ? 0 : abs(BrokerNumber.int(o["ord_remnq"]))
            switch filter {
            case .all: break
            case .executed: guard execQty > 0 else { return nil }
            case .pending: guard remain > 0 else { return nil }
            }
            let avg = abs(BrokerNumber.double(o["cntr_uv"]))
            let status: String
            if canceled { status = "취소" }
            else if remain > 0 { status = execQty > 0 ? "일부체결" : "미체결" }
            else if execQty > 0 { status = "체결" }
            else { status = text("acpt_tp").contains("거부") ? "거부" : "종료" }
            return DailyOrderItem(
                orderNo: text("ord_no"),
                code: text("stk_cd").removingPrefix("A"),
                nameKr: text("stk_nm"),
                side: side.contains("매수") ? .buy : .sell,
                orderQty: abs(BrokerNumber.int(o["ord_qty"])),
                orderPrice: abs(BrokerNumber.int(o["ord_uv"])),
                execQty: execQty,
                execAvgPrice: avg,
                execAmount: Int((avg * Double(execQty)).rounded()),
                remainQty: remain,
                orderTime: text("ord_tm").replacingOccurrences(of: ":", with: ""),
                status: status,
                orderType: text("trde_tp"),
                exchange: text("dmst_stex_tp"),
                canceled: canceled
            )
        }
    }

    /// kt00011 주문가능수량. 미수를 쓰지 않는 수량·금액을 보여 준다.
    public func buyableInfo(code: String, price: Int) async throws -> BuyableInfo? {
        let json = try await call(path: Self.accountPath, apiId: "kt00011", body: ["stk_cd": code, "uv": String(price)]).json
        return Self.makeBuyable(json)
    }

    static func makeBuyable(_ json: [String: Any]) -> BuyableInfo? {
        guard !str(json["min_ord_alowq"]).isEmpty else { return nil }
        return BuyableInfo(maxBuyQty: BrokerNumber.int(json["min_ord_alowq"]),
                           buyableAmount: BrokerNumber.int(json["min_ord_alow_amt"]))
    }
}

extension String {
    func removingPrefix(_ prefix: String) -> String { hasPrefix(prefix) ? String(dropFirst(prefix.count)) : self }
}
