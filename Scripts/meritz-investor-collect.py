#!/usr/bin/env python3
"""코스피 시가총액 상위 종목의 투자자 매매동향을 날마다 모아 SQLite 에 쌓는 스크립트 (조회 전용, 주문 없음).

외국인·기관 수급이 쓸 만한 신호인지 몇 달 치를 모아 검증하려는 용도다. 앱키·시크릿은 환경변수로만 받는다.

    export MERITZ_APP_KEY=...
    export MERITZ_APP_SECRET=...
    caffeinate -i python3 Scripts/meritz-investor-collect.py run        # 일정표대로 계속 수집

명령
  universe   코스피 시총 상위 N 종목(기본 100)을 오늘 날짜로 저장. ETF·ETN·우선주는 뺀다.
  daily      종목별 일별 투자자 매매동향(market_investors). 매번 같은 시작일(--since)부터 전체를 받아
             하루치로 바꾸고, 저장된 값과 다른 것만 새 버전으로 쌓는다. 첫 실행이 곧 이력 백필이다.
  intraday   장중 스냅샷 1회: 종목별 당일 추정(estimates) + 외국인·기관·외국계 순매수 상위.
  run        위 명령을 일정표대로 계속 실행한다(평일만). Ctrl-C 로 끝낸다.
  status     DB 에 쌓인 양과 마지막 수집 시각을 보여 준다.

일별 API 는 요청한 from 부터의 누적값을 주므로, 인접한 두 날의 차이로 하루치를 구해 저장한다.
시작일을 바꿔 받으면 금액 필드가 ±1 어긋나므로(실측) 일부러 매번 같은 시작일로 전체를 받는다. --since 를 바꾸지 말 것.
장중 스냅샷은 값이 바뀔 때만 새 행을 만들고 같은 값이면 last_seen 만 늦춘다. 그래서 "언제 바뀌었는가"가
이전 행의 last_seen 과 새 행의 first_seen 사이 구간으로 남는다.
"""
import argparse
import json
import os
import re
import sqlite3
import sys
import time

from meritz_api import CALL_SPACING, PROD, Api, now_kst

DEFAULT_DB = os.path.expanduser("~/meritz-investor-data/collect.sqlite")
DAILY_SINCE = "20240101"  # 일별 이력의 시작일(누적의 기준점이라 한번 정하면 바꾸지 않는다)
RANK_PAGES = 8            # 시총 순위 연속조회 상한
# ETF·ETN 이름: 운용사 브랜드 뒤에 공백이 오거나(예 "KODEX 200", "TIGER 미국S&P500") ETN/ETF 라는 말이 들어간다.
# 브랜드명으로 시작하는 일반 종목(BNK금융지주 등)은 공백이 없어 걸리지 않는다.
ETF_NAME = re.compile(r"^(KODEX|TIGER|ACE|RISE|SOL|KIWOOM|HANARO|PLUS|ARIRANG|KOSEF|TIMEFOLIO|WON|1Q|BNK|HK|TREX|FOCUS|KBSTAR|마이티|에셋플러스|파워)\s"
                      r"|(?<![A-Za-z])ET[NF](?![A-Za-z])", re.IGNORECASE)

# 우선주 이름: 삼성전자우, 현대차2우B, 미래에셋증권2우B, OO3우(전환) 등
PREFERRED_NAME = re.compile(r"\d?우[A-C]?(\(전환\))?$")

# 순위 API: (이름, 경로, 시장 코드 체계, 고정 파라미터)
RANKINGS = [
    ("foreign", "/market/v1/investors/rankings/foreign", "mk",
     {"div_cls_code": "1", "rank_sort_cls_code": "0"}),
    ("institutions", "/market/v1/investors/rankings/institutions", "mk",
     {"invr_cls_code": "0", "div_cls_code": "1", "rank_sort_cls_code": "0"}),
    ("foreign-firms", "/market/v1/investors/rankings/foreign-firms", "mk_j",
     {"rank_sort_cls_code": "1", "div_cls_code": "2"}),
]
RANK_KEEP = re.compile(r"ntby|seln|shnu")  # 순위 행에서 투자자 필드만 남긴다(가격·거래량은 계속 바뀌어 지문이 흔들린다).
MARKET_J = {"TV": "TJ", "V": "J", "NV": "NJ"}  # 외국계 순위 API 는 시장 코드 체계가 다르다

SCHEMA = """
CREATE TABLE IF NOT EXISTS universe (
    day TEXT NOT NULL, rank INTEGER NOT NULL, code TEXT NOT NULL, name TEXT NOT NULL, avls INTEGER,
    PRIMARY KEY (day, code));
CREATE TABLE IF NOT EXISTS daily (
    code TEXT NOT NULL, date TEXT NOT NULL, fetched_at TEXT NOT NULL, backfill INTEGER NOT NULL,
    price REAL, change_pct REAL,
    prsn_vol INTEGER, frgn_vol INTEGER, orgn_vol INTEGER,
    prsn_amt INTEGER, frgn_amt INTEGER, orgn_amt INTEGER,
    PRIMARY KEY (code, date, fetched_at));
CREATE TABLE IF NOT EXISTS estimates (
    code TEXT NOT NULL, market TEXT NOT NULL, first_seen TEXT NOT NULL, last_seen TEXT NOT NULL, data TEXT NOT NULL,
    PRIMARY KEY (code, market, first_seen));
CREATE TABLE IF NOT EXISTS rankings (
    kind TEXT NOT NULL, market TEXT NOT NULL, first_seen TEXT NOT NULL, last_seen TEXT NOT NULL, data TEXT NOT NULL,
    PRIMARY KEY (kind, market, first_seen));
CREATE TABLE IF NOT EXISTS runs (
    at TEXT NOT NULL, command TEXT NOT NULL, calls INTEGER NOT NULL, errors INTEGER NOT NULL, note TEXT);
"""


def stamp():
    return now_kst().strftime("%Y-%m-%d %H:%M:%S")


def say(msg):
    print(f"{now_kst():%H:%M:%S}  {msg}", flush=True)


def open_db(path):
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    con = sqlite3.connect(path)
    con.executescript(SCHEMA)
    return con


def to_int(v):
    try:
        return int(float(v))
    except (TypeError, ValueError):
        return None


def to_float(v):
    try:
        return float(v)
    except (TypeError, ValueError):
        return None


class Counter:
    """호출 수와 오류 수. 오류는 같은 문구가 되풀이되면 처음 한 번만 보여 준다."""

    def __init__(self):
        self.calls = self.errors = 0
        self.last = ""

    def ok(self):
        self.calls += 1

    def fail(self, where, e):
        self.calls += 1
        self.errors += 1
        if str(e) != self.last:
            say(f"오류 {where}: {e}")
        self.last = str(e)


def record_run(con, command, c, note=""):
    con.execute("INSERT INTO runs VALUES (?,?,?,?,?)", (stamp(), command, c.calls, c.errors, note))
    con.commit()


# ---------------------------------------------------------------- universe

def is_etf(name):
    return bool(ETF_NAME.search(name))


def is_preferred(code, name):
    """우선주: 이름이 우·2우B·3우(전환) 등으로 끝나고 종목코드 끝자리가 0 이 아니다(보통주는 0)."""
    return bool(PREFERRED_NAME.search(name)) and not code.endswith("0")


def exclusion(code, name, args):
    """종목을 뺀다면 이유(ETF·우선주·지정), 아니면 None."""
    if code in args.exclude:
        return "지정"
    if not args.keep_etf and is_etf(name):
        return "ETF"
    if not args.keep_preferred and is_preferred(code, name):
        return "우선주"
    return None


def fetch_universe(api, args, c):
    """코스피 시총 순위를 연속조회로 받아 ETF·우선주를 뺀 상위 args.top 개. (포함 목록, {이유: [이름]})"""
    rows, params, seen = [], {"iscd": "KGG01P", "rank_sort_cls_code": "0"}, set()
    for _ in range(RANK_PAGES):
        data, cont, key = api.get_page("/market/v1/rankings/market-cap-weight", params)
        c.ok()
        new = [r for r in data if r.get("shrn_iscd") not in seen]
        seen.update(r.get("shrn_iscd") for r in new)
        rows += new
        kept = sum(1 for r in rows if not exclusion(r.get("shrn_iscd", ""), r.get("kor_isnm", ""), args))
        if kept >= args.top or cont != "1" or not key or not new:
            break
        params = {"iscd": "KGG01P", "rank_sort_cls_code": "0", "tr_cont": "1", "tr_cont_key": key}
        time.sleep(CALL_SPACING)
    included, dropped = [], {}
    for r in rows:
        if len(included) >= args.top:
            break  # 순위가 컷 아래인 종목은 제외 목록에도 올리지 않는다.
        why = exclusion(r.get("shrn_iscd", ""), r.get("kor_isnm", ""), args)
        if why:
            dropped.setdefault(why, []).append(r.get("kor_isnm", ""))
        else:
            included.append(r)
    return included, dropped


def cmd_universe(api, con, args):
    c = Counter()
    included, dropped = fetch_universe(api, args, c)
    if len(included) < args.top:
        say(f"경고: 순위에서 {len(included)}개만 받았습니다(목표 {args.top}).")
    day = now_kst().strftime("%Y-%m-%d")
    con.execute("DELETE FROM universe WHERE day=?", (day,))
    con.executemany("INSERT INTO universe VALUES (?,?,?,?,?)",
                    [(day, i + 1, r["shrn_iscd"], r["kor_isnm"], to_int(r.get("avls"))) for i, r in enumerate(included)])
    record_run(con, "universe", c, f"{len(included)}개, 제외 {sum(len(v) for v in dropped.values())}개")
    say(f"종목 {len(included)}개 저장({day}).")
    for why, names in dropped.items():
        say(f"  제외 {why} {len(names)}개: {', '.join(names)}")
    return [r["shrn_iscd"] for r in included]


def latest_universe(con):
    row = con.execute("SELECT MAX(day) FROM universe").fetchone()
    if not row or not row[0]:
        return []
    return [r[0] for r in con.execute("SELECT code FROM universe WHERE day=? ORDER BY rank", (row[0],))]


def codes_for(api, con, args):
    return latest_universe(con) or cmd_universe(api, con, args)


# ---------------------------------------------------------------- daily

def daily_rows(cum_rows):
    """누적값 행(내림차순) → 하루치 행. 첫 행은 from 일 자신의 값이고, 이후는 인접한 날과의 차이다."""
    keys = ("prsn_ntby_vol", "frgn_ntby_vol", "orgn_ntby_vol", "prsn_ntby_tr_pbmn", "frgn_ntby_tr_pbmn", "orgn_ntby_tr_pbmn")
    out, prev, gap = [], None, False
    for r in sorted(cum_rows, key=lambda r: r["date"]):
        cur = [to_int(r.get(k)) for k in keys]
        if None in cur:  # 값이 빠진 날: 이 날과 다음 날은 하루치를 알 수 없다.
            prev, gap = None, True
            continue
        if prev is not None:
            day = [a - b for a, b in zip(cur, prev)]
        elif gap:
            day = None
        else:
            day = cur
        prev, gap = cur, False
        if day is not None:
            out.append((r["date"], to_float(r.get("stck_prpr")), to_float(r.get("prdy_ctrt")), *day))
    return out


def store_daily(con, code, rows, fetched_at, backfill):
    new = 0
    for date, price, pct, *vals in rows:
        last = con.execute("SELECT price, change_pct, prsn_vol, frgn_vol, orgn_vol, prsn_amt, frgn_amt, orgn_amt "
                           "FROM daily WHERE code=? AND date=? ORDER BY fetched_at DESC LIMIT 1", (code, date)).fetchone()
        cur = (price, pct, *vals)
        if last == cur:
            continue
        con.execute("INSERT INTO daily VALUES (?,?,?,?,?,?,?,?,?,?,?,?)", (code, date, fetched_at, backfill, *cur))
        new += 1
    return new


def cmd_daily(api, con, args):
    c, today = Counter(), now_kst().strftime("%Y%m%d")
    codes = codes_for(api, con, args)
    fetched_at, added = stamp(), 0
    for code in codes:
        first = con.execute("SELECT 1 FROM daily WHERE code=? LIMIT 1", (code,)).fetchone() is None
        try:
            data = api.get("/market/v1/investors", {"mrkt_div_code": args.daily_market, "iscd": code, "from": args.since, "to": today})
            c.ok()
        except Exception as e:
            c.fail(code, e)
            time.sleep(CALL_SPACING)
            continue
        added += store_daily(con, code, daily_rows(data), fetched_at, 1 if first else 0)
        con.commit()
        time.sleep(CALL_SPACING)
    record_run(con, "daily", c, f"새 행 {added}")
    say(f"일별 수집 종목 {len(codes)}개, 새로 쌓은 행 {added}, 오류 {c.errors}")


# ---------------------------------------------------------------- intraday

def put_snapshot(con, table, key_cols, key_vals, data, seen):
    """같은 값이면 last_seen 만 늦추고, 달라졌으면 새 행을 만든다."""
    where = " AND ".join(f"{k}=?" for k in key_cols)
    last = con.execute(f"SELECT first_seen, data FROM {table} WHERE {where} ORDER BY first_seen DESC LIMIT 1", key_vals).fetchone()
    if last and last[1] == data:
        con.execute(f"UPDATE {table} SET last_seen=? WHERE {where} AND first_seen=?", (seen, *key_vals, last[0]))
        return False
    con.execute(f"INSERT INTO {table} VALUES ({','.join('?' * (len(key_cols) + 3))})", (*key_vals, seen, seen, data))
    return True


def rank_values(rows):
    """같은 스냅샷인지 가르는 값. 순위(rank)는 다른 종목이 움직여도 바뀌므로 빼고 종목별 투자자 값만 본다."""
    return [{k: v for k, v in r.items() if k != "rank"} for r in rows]


def cmd_intraday(api, con, args):
    c, mk = Counter(), args.market
    codes = codes_for(api, con, args)
    universe, seen, changed = set(codes), stamp(), 0
    for code in codes:
        try:
            rows = api.get("/market/v1/investors/estimates", {"mrkt_div_code": mk, "iscd": code})
            c.ok()
        except Exception as e:
            c.fail(f"estimates {code}", e)
            time.sleep(CALL_SPACING)
            continue
        if rows:
            data = json.dumps({k: v for k, v in rows[0].items() if v not in (0, "0", None)}, sort_keys=True)
            changed += put_snapshot(con, "estimates", ("code", "market"), (code, mk), data, seen)
        time.sleep(CALL_SPACING)
    for kind, path, scheme, fixed in RANKINGS:
        try:
            rows = api.get(path, {"mrkt_div_code": mk if scheme == "mk" else MARKET_J[mk], **fixed})
            c.ok()
        except Exception as e:
            c.fail(kind, e)
            time.sleep(CALL_SPACING)
            continue
        picked = [{"rank": i + 1, **{k: v for k, v in r.items() if k == "shrn_iscd" or RANK_KEEP.search(k)}}
                  for i, r in enumerate(rows) if r.get("shrn_iscd") in universe]
        data = json.dumps({"n_total": len(rows), "rows": picked}, ensure_ascii=False)
        last = con.execute("SELECT data FROM rankings WHERE kind=? AND market=? ORDER BY first_seen DESC LIMIT 1", (kind, mk)).fetchone()
        if last and rank_values(json.loads(last[0])["rows"]) == rank_values(picked):
            con.execute("UPDATE rankings SET last_seen=? WHERE kind=? AND market=? AND first_seen="
                        "(SELECT MAX(first_seen) FROM rankings WHERE kind=? AND market=?)", (seen, kind, mk, kind, mk))
        else:
            con.execute("INSERT INTO rankings VALUES (?,?,?,?,?)", (kind, mk, seen, seen, data))
            changed += 1
        time.sleep(CALL_SPACING)
    con.commit()
    record_run(con, "intraday", c, f"바뀐 항목 {changed}")
    say(f"스냅샷 종목 {len(codes)}개 + 순위 {len(RANKINGS)}종, 바뀐 항목 {changed}, 오류 {c.errors}")


# ---------------------------------------------------------------- run / status

def parse_times(text):
    out = []
    for t in text.split(","):
        t = t.strip()
        if t:
            h, m = (int(x) for x in t.split(":"))
            out.append(h * 60 + m)
    return out


def cmd_run(api, con, args):
    daily_at, universe_at = parse_times(args.daily_at), parse_times(args.universe_at)
    start, end = parse_times(args.intraday_from)[0], parse_times(args.intraday_to)[0]
    fired, last_intraday = set(), 0.0
    say(f"수집 시작. 장중 스냅샷 {args.intraday_from}~{args.intraday_to} {args.interval:g}분 간격, "
        f"일별 {args.daily_at}, 종목 갱신 {args.universe_at}, 저장 {args.db}")
    if not latest_universe(con):
        guarded(cmd_universe, api, con, args)
    try:
        while True:
            now = now_kst()
            minute = now.hour * 60 + now.minute
            if now.weekday() < 5:
                for label, times, fn in (("universe", universe_at, cmd_universe), ("daily", daily_at, cmd_daily)):
                    for t in times:
                        if minute >= t and (now.date(), label, t) not in fired and minute - t < 30:
                            fired.add((now.date(), label, t))
                            guarded(fn, api, con, args)
                if start <= minute <= end and time.time() - last_intraday >= args.interval * 60:
                    last_intraday = time.time()
                    guarded(cmd_intraday, api, con, args)
            fired = {f for f in fired if f[0] == now.date()}
            time.sleep(20)
    except KeyboardInterrupt:
        say("중단했습니다.")


def guarded(fn, api, con, args):
    """한 번의 실패(토큰 발급 실패 포함)로 수집 전체가 멈추지 않게 한다."""
    try:
        fn(api, con, args)
    except (Exception, SystemExit) as e:
        say(f"{fn.__name__} 실패: {e}")


def cmd_status(api, con, args):
    q = lambda sql: con.execute(sql).fetchone()[0]
    print(f"DB {args.db}")
    print(f"종목 목록  {q('SELECT COUNT(DISTINCT day) FROM universe')}일치, 마지막 {q('SELECT MAX(day) FROM universe')}")
    print(f"일별       종목 {q('SELECT COUNT(DISTINCT code) FROM daily')}개, 날짜 {q('SELECT COUNT(DISTINCT date) FROM daily')}일, "
          f"행 {q('SELECT COUNT(*) FROM daily')}, 정정으로 쌓인 새 버전 "
          f"{q('SELECT COUNT(*) FROM (SELECT 1 FROM daily GROUP BY code, date HAVING COUNT(*) > 1)')}건")
    print(f"장중 추정  행 {q('SELECT COUNT(*) FROM estimates')}, 마지막 확인 {q('SELECT MAX(last_seen) FROM estimates')}")
    print(f"장중 순위  행 {q('SELECT COUNT(*) FROM rankings')}, 마지막 확인 {q('SELECT MAX(last_seen) FROM rankings')}")
    print("최근 실행")
    for at, cmd, calls, errors, note in con.execute("SELECT * FROM runs ORDER BY at DESC LIMIT 6"):
        print(f"  {at}  {cmd:<9} 호출 {calls}, 오류 {errors}  {note or ''}")


def main():
    p = argparse.ArgumentParser(description="코스피 시총 상위 종목의 투자자 매매동향 수집 (조회 전용)")
    p.add_argument("command", choices=["universe", "daily", "intraday", "run", "status"])
    p.add_argument("--db", default=DEFAULT_DB, help=f"SQLite 경로. 기본 {DEFAULT_DB}")
    p.add_argument("--top", type=int, default=100, help="시총 상위 종목 수 (기본 100)")
    p.add_argument("--keep-etf", action="store_true", help="ETF·ETN 도 포함한다")
    p.add_argument("--keep-preferred", action="store_true", help="우선주도 포함한다")
    p.add_argument("--exclude", default="", help="뺄 종목코드 쉼표 목록")
    p.add_argument("--market", default="TV", choices=["TV", "V", "NV"], help="장중 스냅샷 시장. TV 통합, V KRX, NV NXT")
    p.add_argument("--daily-market", default="J", choices=["J", "NJ", "TJ"], help="일별 API 시장. J KRX, NJ NXT, TJ 통합")
    p.add_argument("--since", default=DAILY_SINCE, help=f"처음 받을 때 이력 시작일 YYYYMMDD (기본 {DAILY_SINCE})")
    p.add_argument("--interval", type=float, default=10, help="run: 장중 스냅샷 간격(분), 기본 10")
    p.add_argument("--intraday-from", default="09:00", help="run: 장중 스냅샷 시작 HH:MM")
    p.add_argument("--intraday-to", default="20:00", help="run: 장중 스냅샷 끝 HH:MM")
    p.add_argument("--daily-at", default="08:30,12:00,15:35,16:00,18:00,20:30", help="run: 일별 수집 시각 쉼표 목록")
    p.add_argument("--universe-at", default="16:00", help="run: 종목 목록 갱신 시각 쉼표 목록")
    p.add_argument("--base-url", default=os.environ.get("MERITZ_BASE_URL", PROD), help=argparse.SUPPRESS)
    args = p.parse_args()
    args.exclude = {c.strip().removeprefix("A") for c in args.exclude.split(",") if c.strip()}

    if args.command == "status":
        if not os.path.exists(args.db):
            sys.exit(f"DB 가 없습니다: {args.db}")
        cmd_status(None, open_db(args.db), args)
        return
    key, secret = os.environ.get("MERITZ_APP_KEY", ""), os.environ.get("MERITZ_APP_SECRET", "")
    if not key or not secret:
        sys.exit("MERITZ_APP_KEY, MERITZ_APP_SECRET 환경변수가 필요합니다.")
    if not args.base_url.startswith("https://") and "127.0.0.1" not in args.base_url:
        sys.exit("https 주소만 쓸 수 있습니다.")
    api = Api(args.base_url, key, secret)
    api._token()  # 키가 틀렸으면 DB 를 만들기 전에 여기서 끝낸다
    con = open_db(args.db)
    fn = {"universe": cmd_universe, "daily": cmd_daily, "intraday": cmd_intraday, "run": cmd_run}[args.command]
    fn(api, con, args)


if __name__ == "__main__":
    main()
