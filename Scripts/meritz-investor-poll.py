#!/usr/bin/env python3
"""메리츠증권 투자자 매매동향 API 의 갱신 주기를 재는 스크립트.

장중에 일정 간격으로 조회해 값이 바뀌는 시각을 기록한다. 조회만 하며 주문은 내지 않는다.
앱키·시크릿은 환경변수로만 받는다(명령줄에 적지 않아야 셸 기록에 남지 않는다).

    export MERITZ_APP_KEY=...
    export MERITZ_APP_SECRET=...
    python3 Scripts/meritz-investor-poll.py --codes 005930,000660 --rankings --until 20:05

재는 대상
  estimates          종목별 투자자 당일 매매 동향 (종목마다)
  foreign            당일 외국인 순매수 상위          (--rankings)
  institutions       당일 기관 순매수 상위            (--rankings)
  foreign-firms      당일 외국계 순매수 상위          (--rankings)
  period-today       기관·외국인 기간 순매수 상위, 당일 (--rankings)
  period-yesterday   같은 API, 전일 — 장중에 바뀌지 않아야 하는 대조군 (--rankings)

값이 바뀌면 그 시각을 화면과 CSV 에 남기고, 끝나면 대상별 변경 횟수와 변경 간격(최소·중앙·최대)을 보여 준다.
호출 한도(앱키당 초당 10건)를 넘지 않도록 호출 사이에 간격을 둔다. Ctrl-C 로 끝내도 요약이 나온다.
"""
import argparse
import csv
import json
import os
import statistics
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from datetime import datetime, timedelta, timezone

KST = timezone(timedelta(hours=9))
PROD = "https://openapi.imeritz.com:9443"
OK_CODES = {"0000", "0001", "5620", "5762", "5766", "5820", "5822"}
TOKEN_DEAD = {"EGW00121", "EGW00123"}
RATE_LIMITED = {"EGW00200", "EGW00201"}
CALL_SPACING = 0.15  # 초. 초당 10건 한도보다 넉넉히 띄운다.

# 상위 N 개 순위에서 비교할 순매수 대금 필드
RANK_VALUE = {
    "foreign": "frgn_ntby_tr_pbmn",
    "institutions": "orgn_ntby_tr_pbmn",
    "foreign-firms": "ntby_tr_pbmn",
    "period-today": "orgn_ntby_tr_pbmn",
    "period-yesterday": "orgn_ntby_tr_pbmn",
}
# 종목별 추정에서 눈에 띄게 보여 줄 필드
ESTIMATE_SHOW = ["prsn_ntby_vol", "frgn_ntby_vol", "orgn_ntby_vol", "pgm_ntby_vol"]


def now_kst():
    return datetime.now(KST)


def mac_address():
    n = uuid.getnode()
    return "".join(f"{(n >> s) & 0xFF:02X}" for s in range(40, -1, -8))


class Api:
    def __init__(self, base_url, key, secret):
        self.base, self.key, self.secret = base_url.rstrip("/"), key, secret
        self.token = None
        self.expires = 0.0
        self.mac = mac_address()

    def _token(self):
        if self.token and time.time() < self.expires:
            return self.token
        body = urllib.parse.urlencode({"grant_type": "client_credentials", "client_id": self.key,
                                       "client_secret": self.secret, "scope": "login"}).encode()
        req = urllib.request.Request(self.base + "/oauth2/token", data=body,
                                     headers={"content-type": "application/x-www-form-urlencoded"})
        try:
            with urllib.request.urlopen(req, timeout=15) as r:
                d = json.load(r)
        except urllib.error.HTTPError as e:
            try:
                d = json.load(e)
            except ValueError:
                d = {}
            detail = " ".join(str(d.get(k, "")) for k in ("rsp_cd", "rsp_msg") if d.get(k))
            raise SystemExit(f"토큰 발급 실패 (HTTP {e.code}): {detail or '응답을 해석할 수 없습니다'}")
        self.token = d["access_token"]
        self.expires = time.time() + int(d.get("expires_in", 43200)) - 60
        return self.token

    def get(self, path, params, _retries=2, _token_retried=False):
        url = f"{self.base}{path}?{urllib.parse.urlencode(params)}"
        req = urllib.request.Request(url, headers={"authorization": f"Bearer {self._token()}", "mac_address": self.mac})
        try:
            with urllib.request.urlopen(req, timeout=15) as r:
                body = json.load(r)
        except urllib.error.HTTPError as e:  # 오류는 HTTP 500 으로 오므로 본문의 rsp_cd 로 가른다
            try:
                body = json.load(e)
            except ValueError:
                raise RuntimeError(f"HTTP {e.code}, 본문을 해석할 수 없음")
        code = str(body.get("rsp_cd") or "").replace("\x00", "").strip()
        if code in TOKEN_DEAD and not _token_retried:
            self.token = None
            return self.get(path, params, _retries, True)
        if code in RATE_LIMITED and _retries > 0:
            time.sleep(0.5)
            return self.get(path, params, _retries - 1, _token_retried)
        data = body.get("data")
        # 국내 시세 계열은 rsp_cd 가 손상돼 올 수 있어 data 가 있으면 정상으로 본다.
        if data is None and code not in OK_CODES:
            msg = " — ".join(x for x in (str(body.get("rsp_msg") or "").strip(), str(body.get("rsp_sub_msg") or "").strip()) if x)
            raise RuntimeError(f"{code or '?'} {msg}".strip())
        return data or []


def targets(args):
    """(이름, 대상 표시, 호출 함수, 지문 함수, 요약 함수) 목록"""
    api = args.api
    mk = args.market                      # TV / V / NV
    mk_j = {"TV": "TJ", "V": "J", "NV": "NJ"}[mk]  # 외국계 API 는 시장 코드 체계가 다르다
    out = []

    for code in args.codes:
        def call(code=code):
            return api.get("/market/v1/investors/estimates", {"mrkt_div_code": mk, "iscd": code})

        def fingerprint(rows):
            return json.dumps(rows[0], sort_keys=True) if rows else "[]"

        def summary(rows):
            r = rows[0] if rows else {}
            return " ".join(f"{k.split('_')[0]}={r.get(k)}" for k in ESTIMATE_SHOW)
        out.append(("estimates", code, call, fingerprint, summary))

    if args.rankings:
        # 인자 이름이 API 마다 달라 헷갈리기 쉽다. 모두 "순매수 상위, 금액 기준" 이다.
        specs = [
            ("foreign", "/market/v1/investors/rankings/foreign",
             {"mrkt_div_code": mk, "div_cls_code": "1", "rank_sort_cls_code": "0"}),
            ("institutions", "/market/v1/investors/rankings/institutions",
             {"mrkt_div_code": mk, "invr_cls_code": "0", "div_cls_code": "1", "rank_sort_cls_code": "0"}),
            ("foreign-firms", "/market/v1/investors/rankings/foreign-firms",
             {"mrkt_div_code": mk_j, "rank_sort_cls_code": "1", "div_cls_code": "2"}),
            ("period-today", "/market/v1/investors/rankings/period",
             {"mrkt_div_code": mk, "invr_cls_code": "000", "day_week_month_yr": "D", "cnt1": "0",
              "rank_sort_cls_code": "1", "div_cls_code": "0"}),
            ("period-yesterday", "/market/v1/investors/rankings/period",
             {"mrkt_div_code": mk, "invr_cls_code": "000", "day_week_month_yr": "D", "cnt1": "1",
              "rank_sort_cls_code": "1", "div_cls_code": "0"}),
        ]
        for name, path, params in specs:
            field = RANK_VALUE[name]

            def call(path=path, params=params):
                return api.get(path, params)

            def fingerprint(rows, field=field):
                return json.dumps([(r.get("shrn_iscd"), r.get(field)) for r in rows[:10]])

            def summary(rows, field=field):
                top = rows[0] if rows else {}
                return f"1위 {top.get('kor_isnm', '-')}({top.get('shrn_iscd', '-')}) {top.get(field)} / {len(rows)}건"
            out.append((name, "상위 순위", call, fingerprint, summary))
    return out


def fmt_gap(seconds):
    return f"{int(seconds // 60)}분 {int(seconds % 60):02d}초" if seconds >= 60 else f"{seconds:.0f}초"


def report(state):
    print("\n=== 요약 ===")
    for (name, target), s in state.items():
        times = s["changes"]
        head = f"{name:<17} {target:<10}"
        if not s["polls"]:
            print(f"{head} 성공한 조회 없음, 오류 {s['errors']}번" + (f" (마지막 오류: {s['last_error']})" if s["last_error"] else ""))
            continue
        line = f"{head} 조회 {s['polls']}번, 오류 {s['errors']}번, 값이 바뀐 횟수 {len(times)}"
        if len(times) >= 2:
            gaps = [b - a for a, b in zip(times, times[1:])]
            line += f", 변경 간격 최소 {fmt_gap(min(gaps))} / 중앙 {fmt_gap(statistics.median(gaps))} / 최대 {fmt_gap(max(gaps))}"
        elif len(times) == 1:
            line += ", 변경 간격을 구하기에는 변경이 한 번뿐"
        else:
            line += ", 측정 동안 바뀌지 않음"
        print(line)
    print("처음 조회 이후 바뀐 시각만 센 것이며, 간격은 조회 간격(--interval)만큼의 오차가 있습니다.")


def main():
    p = argparse.ArgumentParser(description="메리츠 투자자 매매동향 갱신 주기 측정 (조회 전용)")
    p.add_argument("--codes", default="005930", help="종목코드 쉼표 목록 (기본 005930)")
    p.add_argument("--market", default="TV", choices=["TV", "V", "NV"], help="TV 통합, V KRX, NV NXT")
    p.add_argument("--interval", type=float, default=15, help="조회 간격(초), 기본 15. 5 이상을 권장")
    p.add_argument("--rankings", action="store_true", help="순위 API 4종과 전일 대조군도 잰다")
    p.add_argument("--minutes", type=float, default=0, help="이 시간(분) 뒤에 끝낸다. 0 이면 끝내지 않음")
    p.add_argument("--until", default="", help="이 시각(KST HH:MM)에 끝낸다. 예 20:05")
    p.add_argument("--out", default="", help="CSV 경로. 기본: meritz_investor_poll_날짜.csv")
    p.add_argument("--base-url", default=os.environ.get("MERITZ_BASE_URL", PROD), help=argparse.SUPPRESS)
    args = p.parse_args()

    key, secret = os.environ.get("MERITZ_APP_KEY", ""), os.environ.get("MERITZ_APP_SECRET", "")
    if not key or not secret:
        sys.exit("MERITZ_APP_KEY, MERITZ_APP_SECRET 환경변수가 필요합니다.")
    if not args.base_url.startswith("https://") and "127.0.0.1" not in args.base_url:
        sys.exit("https 주소만 쓸 수 있습니다.")
    args.codes = [c.strip().removeprefix("A") for c in args.codes.split(",") if c.strip()]
    args.api = Api(args.base_url, key, secret)
    if args.interval < 1:
        sys.exit("--interval 은 1초 이상이어야 합니다.")
    n_targets = len(args.codes) + (5 if args.rankings else 0)
    if n_targets / args.interval > 5:
        print(f"경고: 대상 {n_targets}개를 {args.interval:g}초마다 조회하면 초당 한도(10건)에 가깝습니다. 간격을 늘리세요.", file=sys.stderr)

    deadline = None
    if args.minutes > 0:
        deadline = time.time() + args.minutes * 60
    if args.until:
        h, m = (int(x) for x in args.until.split(":"))
        t = now_kst().replace(hour=h, minute=m, second=0, microsecond=0)
        if t < now_kst():
            t += timedelta(days=1)
        until = t.timestamp()
        deadline = min(deadline, until) if deadline else until

    args.api._token()  # 키가 틀렸으면 파일을 만들기 전에 여기서 끝낸다

    out = args.out or f"meritz_investor_poll_{now_kst():%Y%m%d}.csv"
    new_file = not os.path.exists(out)
    f = open(out, "a", newline="", encoding="utf-8")
    w = csv.writer(f)
    if new_file:
        w.writerow(["시각(KST)", "대상", "종목/구분", "이벤트", "내용"])
        f.flush()

    tg = targets(args)
    state = {(name, target): {"last": None, "changes": [], "polls": 0, "errors": 0, "last_error": ""} for name, target, *_ in tg}
    print(f"조회 시작 {now_kst():%Y-%m-%d %H:%M:%S} KST — 대상 {n_targets}개, {args.interval:g}초 간격, 시장 {args.market}. 저장: {out}")
    print("값이 바뀔 때만 한 줄씩 보여 줍니다. 끝내려면 Ctrl-C.\n")

    def log(name, target, event, detail):
        ts = now_kst().strftime("%H:%M:%S")
        print(f"{ts}  {name:<17} {target:<10} {event:<4} {detail}")
        w.writerow([now_kst().strftime("%Y-%m-%d %H:%M:%S"), name, target, event, detail])
        f.flush()

    try:
        while deadline is None or time.time() < deadline:
            cycle_start = time.time()
            for name, target, call, fingerprint, summary in tg:
                s = state[(name, target)]
                try:
                    rows = call()
                except Exception as e:  # 한 번의 실패로 측정을 멈추지 않는다
                    s["errors"] += 1
                    # 같은 오류가 되풀이되면 처음 한 번만 보여 준다(건수는 요약에 나온다).
                    if str(e) != s["last_error"]:
                        log(name, target, "오류", str(e))
                    s["last_error"] = str(e)
                    time.sleep(CALL_SPACING)
                    continue
                s["polls"] += 1
                s["last_error"] = ""
                fp = fingerprint(rows)
                if s["last"] is None:
                    log(name, target, "최초", summary(rows))
                elif fp != s["last"]:
                    s["changes"].append(time.time())
                    log(name, target, "변경", summary(rows))
                s["last"] = fp
                time.sleep(CALL_SPACING)
            time.sleep(max(0.0, args.interval - (time.time() - cycle_start)))
    except KeyboardInterrupt:
        print("\n중단했습니다.")
    finally:
        f.close()
    report(state)


if __name__ == "__main__":
    main()
