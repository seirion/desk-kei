"""메리츠증권 Open API 조회용 공용 클라이언트 (조회 전용).

토큰 발급·재발급, 오류 코드 처리, 호출 한도 재시도를 맡는다. 앱키·시크릿은 호출하는 쪽이 환경변수에서 읽어 넘긴다.
meritz-investor-poll.py 와 meritz-investor-collect.py 가 함께 쓴다.
"""
import json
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

    def get(self, path, params):
        return self.get_page(path, params)[0]

    def get_page(self, path, params, _retries=2, _token_retried=False):
        """(data, tr_cont, tr_cont_key). 연속조회 값은 본문에 없으면 응답 헤더에서 찾는다."""
        url = f"{self.base}{path}?{urllib.parse.urlencode(params)}"
        req = urllib.request.Request(url, headers={"authorization": f"Bearer {self._token()}", "mac_address": self.mac})
        try:
            with urllib.request.urlopen(req, timeout=15) as r:
                body, headers = json.load(r), r.headers
        except urllib.error.HTTPError as e:  # 오류는 HTTP 500 으로 오므로 본문의 rsp_cd 로 가른다
            try:
                body, headers = json.load(e), e.headers
            except ValueError:
                raise RuntimeError(f"HTTP {e.code}, 본문을 해석할 수 없음")
        code = str(body.get("rsp_cd") or "").replace("\x00", "").strip()
        if code in TOKEN_DEAD and not _token_retried:
            self.token = None
            return self.get_page(path, params, _retries, True)
        if code in RATE_LIMITED and _retries > 0:
            time.sleep(0.5)
            return self.get_page(path, params, _retries - 1, _token_retried)
        data = body.get("data")
        # 국내 시세 계열은 rsp_cd 가 손상돼 올 수 있어 data 가 있으면 정상으로 본다.
        if data is None and code not in OK_CODES:
            msg = " — ".join(x for x in (str(body.get("rsp_msg") or "").strip(), str(body.get("rsp_sub_msg") or "").strip()) if x)
            raise RuntimeError(f"{code or '?'} {msg}".strip())
        cont = str(body.get("tr_cont") or headers.get("tr_cont") or "").strip()
        cont_key = str(body.get("tr_cont_key") or headers.get("tr_cont_key") or "")  # 오른쪽 공백까지 원본 그대로
        return data or [], cont, cont_key
