import json
import pathlib
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

WORKSPACE = pathlib.Path(sys.argv[1])
SCENARIO = sys.argv[2]
FILE_ID = "1835603479919075411"
DIR_ID = "dir+&item"
PAYLOAD = '{"content":"光鸭云盘"}\n'.encode()
FILE = {"fileId": FILE_ID, "fileName": "样例 + %.json", "parentId": DIR_ID, "resType": 1,
        "mineType": "application/json", "fileSize": len(PAYLOAD), "ctime": 1762845661, "utime": 1762931573}
ROOT = [
    {"fileId": "hidden", "fileName": ".hidden", "resType": 1, "fileSize": 0},
    {"fileId": DIR_ID, "fileName": "资料", "resType": 2, "ctime": 1762845661},
    {"fileId": "empty", "fileName": "空", "resType": 2},
]
LOCK = threading.Lock()
COUNTS = {}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def record(self, route, query=None, body=None):
        event = {"route": route, "query": query, "body": body, "timestamp": time.monotonic(),
                 "headers": dict((key.lower(), value) for key, value in self.headers.items())}
        with LOCK:
            with (WORKSPACE / "requests.jsonl").open("a", encoding="utf-8") as log:
                log.write(json.dumps(event) + "\n")
            COUNTS[route] = COUNTS.get(route, 0) + 1
            return COUNTS[route]

    def send_data(self, status, data, content_type, **headers):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        for key, value in headers.items():
            self.send_header(key, value)
        self.end_headers()
        try:
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def json(self, data=None, code=0, status=200):
        self.send_data(status, json.dumps({"code": code, "msg": "server-text", "data": data}).encode(), "application/json")

    def do_GET(self):
        url = urlsplit(self.path)
        query = {k: values[0] for k, values in parse_qs(url.query, keep_blank_values=True).items()}
        route = url.path.rsplit("/", 1)[-1]
        count = self.record(route, query=query)
        if self.server is CDN:
            if not url.path.startswith("/blob/") or query.get("sig") != "fixture+key":
                self.json(code=112, status=400)
                return
            if SCENARIO == "redirect":
                self.send_data(302, b"", "text/plain", Location=f"http://127.0.0.1:{API.server_port}/leak")
            elif SCENARIO == "expired-link" and count == 1:
                self.json(code=101, status=403)
            elif SCENARIO == "bad-length":
                self.send_data(200, PAYLOAD[:-1], "application/json")
            else:
                if SCENARIO == "slow":
                    time.sleep(2)
                self.send_data(200, PAYLOAD, "application/json")
            return
        bearer = self.headers.get("Authorization", "")
        if self.headers.get("x-client-id") != "fixture-app" or bearer not in (
            "Bearer fixture-old", "Bearer fixture-new", "Bearer fixture-other"
        ) or any(self.headers.get(key) is not None for key in ("sign", "timestamp", "x-device-id", "x-project-id")):
            self.json(code=120)
            return
        if url.path == "/openapi/v1/user/get_user_info":
            self.json(data={"userId": "other-account" if bearer.endswith("fixture-other") else "fixture-account"})
        elif url.path == "/openapi/v1/file/get_file_list":
            if SCENARIO in ("refresh", "refresh-other") and bearer.endswith("fixture-old"):
                self.json(code=117, data=[])
                return
            if SCENARIO == "rate-limit":
                self.send_data(429, b"", "application/json", **{"Retry-After": "3"})
                return
            page = int(query["page"])
            size = int(query["pageSize"])
            parent = query.get("parentId")
            items = ROOT if parent is None else [FILE] if parent == DIR_ID else []
            total = len(items)
            if SCENARIO == "partial" and parent is None:
                total += 1
            self.json(data={"total": total, "list": items[page * size:(page + 1) * size]})
        elif url.path == "/openapi/v1/file/get_file_detail":
            item = next((f for f in [*ROOT, FILE] if f["fileId"] == query.get("fileId")), None)
            if not item:
                self.json(code=146)
                return
            if SCENARIO == "changed" and item is FILE and COUNTS.get("part%2Fone"):
                item = {**item, "utime": item["utime"] + 1}
            self.json(data={"fileInfo": item})
        elif url.path == "/openapi/v1/file/get_res_download_url" and query.get("fileId") == FILE_ID:
            self.json(data={"signedURL": f"http://127.0.0.1:{CDN.server_port}/blob/part%2Fone?sig=fixture%2Bkey", "urlDuration": 21600})
        else:
            self.json(code=146)

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))))
        grant = body.get("grant_type")
        count = self.record(grant, body=body)
        if self.path != "/v1/auth/token" or body.get("client_id") != "fixture-app" or self.headers.get("x-client-id") != "fixture-app":
            self.json(code=120)
            return
        if any(self.headers.get(key) is not None for key in ("Authorization", "sign", "timestamp")):
            self.json(code=120)
            return
        if grant == "urn:ietf:params:oauth:grant-type:device_code":
            if self.headers.get("x-device-id") != "fixture-device" or self.headers.get("x-project-id") != "fixture-project" or body.get("device_code") != "secret-device-code":
                self.json(code=120)
                return
            if count == 1:
                self.send_data(400, b"authorization_pending", "text/plain")
                return
        elif grant == "refresh_token":
            if self.headers.get("x-device-id") or self.headers.get("x-project-id") or body.get("refresh_token") != "fixture-refresh":
                self.json(code=117)
                return
            if SCENARIO == "refresh":
                time.sleep(0.1)
        else:
            self.json(code=120)
            return
        sub = "other-account" if SCENARIO == "refresh-other" else "fixture-account"
        result = {"token_type": "Bearer", "access_token": "fixture-new", "expires_in": 1800, "sub": sub}
        if SCENARIO != "keep-refresh":
            result["refresh_token"] = "fixture-rotated"
        self.send_data(200, json.dumps(result).encode(), "application/json")


API = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
CDN = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
threading.Thread(target=CDN.serve_forever, daemon=True).start()
(WORKSPACE / "port.tmp").write_text(str(API.server_port), encoding="ascii")
(WORKSPACE / "port.tmp").replace(WORKSPACE / "port")
API.serve_forever()
