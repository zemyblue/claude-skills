#!/usr/bin/env python3
"""음성모드 기록 저장소와 기록 화면 서버.

기록은 ~/.claude/voice-mode/history.jsonl 에 한 줄씩 쌓는다. 여러 세션이 동시에 쓰므로 fcntl 잠금을 잡고 고친다.
한 줄 = {"id": 번호, "ts": 시각(초), "session": 세션 이름, "text": 요약, "status": 상태}
상태: queued(대기) playing(읽는 중) played(끝까지) skipped(건너뜀) stopped(멈춤) dropped(못 읽고 지워짐)

  voice_history.py add <session>            표준입력 본문을 기록하고 번호를 출력
  voice_history.py status <id> <status>     상태 바꾸기
  voice_history.py get <id>                 "세션\\n본문" 출력 (없으면 종료 코드 1)
  voice_history.py last <session>          이 세션의 마지막 기록 번호
  voice_history.py missed                   다시 들을 것(skipped, stopped, dropped) 번호를 오래된 순으로 출력
  voice_history.py list [n] [session]       터미널용 목록
  voice_history.py serve <port> <speak.sh>  기록 화면 서버 (127.0.0.1 전용)
"""
import fcntl
import json
import os
import subprocess
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STATE_DIR = os.path.expanduser("~/.claude/voice-mode")
HISTORY = os.path.join(STATE_DIR, "history.jsonl")
LOCKFILE = os.path.join(STATE_DIR, "history.lock")
KEEP_COUNT = 200
KEEP_SECONDS = 7 * 24 * 3600
MISSED = ("skipped", "stopped", "dropped")
LABEL = {
    "queued": "대기",
    "playing": "읽는 중",
    "played": "끝까지",
    "skipped": "건너뜀",
    "stopped": "멈춤",
    "dropped": "못 읽음",
}


class Locked:
    def __enter__(self):
        os.makedirs(STATE_DIR, exist_ok=True)
        self.f = open(LOCKFILE, "a")
        fcntl.flock(self.f, fcntl.LOCK_EX)
        return self

    def __exit__(self, *a):
        fcntl.flock(self.f, fcntl.LOCK_UN)
        self.f.close()


def _read():
    rows = []
    try:
        with open(HISTORY, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if line:
                    try:
                        rows.append(json.loads(line))
                    except ValueError:
                        pass
    except FileNotFoundError:
        pass
    return rows


def _write(rows):
    tmp = HISTORY + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        for r in rows:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")
    os.replace(tmp, HISTORY)


def add(session, text):
    with Locked():
        rows = _read()
        new_id = (rows[-1]["id"] + 1) if rows else 1
        now = time.time()
        rows.append({"id": new_id, "ts": now, "session": session, "text": text, "status": "queued"})
        rows = [r for r in rows if now - r["ts"] < KEEP_SECONDS][-KEEP_COUNT:]
        _write(rows)
    return new_id


def set_status(entry_id, status):
    with Locked():
        rows = _read()
        for r in rows:
            if r["id"] == entry_id:
                r["status"] = status
                if status == "played":
                    r["played_at"] = time.time()
        _write(rows)


def get(entry_id):
    for r in _read():
        if r["id"] == entry_id:
            return r
    return None


def rows_for(session=None):
    rows = _read()
    if session:
        rows = [r for r in rows if r["session"] == session]
    return rows


def fmt_time(ts):
    return time.strftime("%m-%d %H:%M", time.localtime(ts))


def cmd_list(n, session):
    rows = rows_for(session)[-n:]
    for r in reversed(rows):
        text = " ".join(r["text"].split())
        print(f"#{r['id']:<4} {fmt_time(r['ts'])}  {LABEL.get(r['status'], r['status']):<5} {r['session'][:22]:<22} {text[:60]}")
    if not rows:
        print("기록 없음")


PAGE = """<!doctype html>
<html lang="ko"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>음성 기록</title>
<style>
:root{--bg:#fafaf9;--fg:#1c1917;--muted:#78716c;--line:#e7e5e4;--card:#fff;--accent:#2563eb;--warn:#b45309;--bad:#b91c1c;--ok:#15803d}
@media (prefers-color-scheme:dark){:root{--bg:#1c1917;--fg:#f5f5f4;--muted:#a8a29e;--line:#44403c;--card:#292524;--accent:#60a5fa;--warn:#fbbf24;--bad:#f87171;--ok:#4ade80}}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--fg);font:14px/1.5 -apple-system,"Apple SD Gothic Neo",sans-serif}
header{position:sticky;top:0;background:var(--bg);border-bottom:1px solid var(--line);padding:10px 16px;display:flex;gap:8px;flex-wrap:wrap;align-items:center}
h1{font-size:16px;margin:0 8px 0 0}select,button{font:inherit;border:1px solid var(--line);background:var(--card);color:var(--fg);border-radius:6px;padding:4px 10px;cursor:pointer}
button.primary{background:var(--accent);border-color:var(--accent);color:#fff}
#state{color:var(--muted);font-size:12px;margin-left:auto}
ul{list-style:none;margin:0;padding:8px 16px}li{background:var(--card);border:1px solid var(--line);border-radius:8px;margin:6px 0;padding:8px 10px}
.row{display:flex;gap:8px;align-items:center;cursor:pointer}.id{color:var(--muted);min-width:38px}.time{color:var(--muted);white-space:nowrap}
.ses{font-weight:600;white-space:nowrap;max-width:180px;overflow:hidden;text-overflow:ellipsis}
.st{font-size:12px;border-radius:10px;padding:0 8px;white-space:nowrap;border:1px solid currentColor}
.st.played{color:var(--ok)}.st.skipped,.st.stopped,.st.dropped{color:var(--bad)}.st.queued,.st.playing{color:var(--warn)}
.sum{flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;color:var(--muted)}
.full{display:none;margin-top:6px;white-space:pre-wrap}li.open .full{display:block}li.open .sum{display:none}
.play{flex:none}
</style></head><body>
<header><h1>음성 기록</h1>
<select id="ses"><option value="">세션: 전체</option></select>
<label><input type="checkbox" id="onlyMissed"> 못 들은 것만</label>
<button class="primary" id="missed">못 들은 것 다시</button>
<button id="skip">다음</button><button id="stop">멈춤</button>
<span id="state"></span></header>
<ul id="list"></ul>
<script>
const H={'X-Voice-History':'1'};
const LABEL=__LABEL__;
let rows=[],openIds=new Set();
async function post(p){const r=await fetch(p,{method:'POST',headers:H});const t=await r.text();document.getElementById('state').textContent=t;load();}
function esc(s){const d=document.createElement('div');d.textContent=s;return d.innerHTML;}
function fmt(ts){const d=new Date(ts*1000);return (d.getMonth()+1)+'-'+d.getDate()+' '+String(d.getHours()).padStart(2,'0')+':'+String(d.getMinutes()).padStart(2,'0');}
function render(){
  const sel=document.getElementById('ses'),cur=sel.value;
  const names=[...new Set(rows.map(r=>r.session))];
  sel.innerHTML='<option value="">세션: 전체</option>'+names.map(n=>'<option'+(n===cur?' selected':'')+'>'+esc(n)+'</option>').join('');
  const only=document.getElementById('onlyMissed').checked;
  const view=rows.filter(r=>(!cur||r.session===cur)&&(!only||['skipped','stopped','dropped'].includes(r.status))).slice().reverse();
  document.getElementById('list').innerHTML=view.map(r=>'<li data-id="'+r.id+'" class="'+(openIds.has(r.id)?'open':'')+'"><div class="row"><span class="id">#'+r.id+'</span><span class="time">'+fmt(r.ts)+'</span><span class="ses">'+esc(r.session)+'</span><span class="st '+r.status+'">'+(LABEL[r.status]||r.status)+'</span><span class="sum">'+esc(r.text)+'</span><button class="play" data-play="'+r.id+'">▶</button></div><div class="full">'+esc(r.text)+'</div></li>').join('')||'<li>기록 없음</li>';
}
async function load(){try{const r=await fetch('/api/history',{headers:H});rows=await r.json();render();}catch(e){document.getElementById('state').textContent='서버에 연결하지 못했습니다';}}
document.getElementById('list').addEventListener('click',e=>{const p=e.target.dataset.play;if(p){e.stopPropagation();post('/api/replay/'+p);return;}
  const li=e.target.closest('li[data-id]');if(!li)return;const id=+li.dataset.id;openIds.has(id)?openIds.delete(id):openIds.add(id);render();});
document.getElementById('ses').onchange=render;document.getElementById('onlyMissed').onchange=render;
document.getElementById('missed').onclick=()=>post('/api/missed');
document.getElementById('skip').onclick=()=>post('/api/skip');document.getElementById('stop').onclick=()=>post('/api/stop');
load();setInterval(load,2000);
</script></body></html>"""


def serve(port, speak):
    allowed_hosts = {f"127.0.0.1:{port}", f"localhost:{port}"}

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def _send(self, code, body, ctype="text/plain; charset=utf-8"):
            data = body.encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(data)

        def _host_ok(self):
            # 다른 사이트가 이름을 127.0.0.1 로 돌려 접근하는 것을 막는다
            return self.headers.get("Host", "") in allowed_hosts

        def do_GET(self):
            if not self._host_ok():
                return self._send(403, "forbidden")
            if self.path in ("/", "/index.html"):
                page = PAGE.replace("__LABEL__", json.dumps(LABEL, ensure_ascii=False))
                return self._send(200, page, "text/html; charset=utf-8")
            if self.path == "/api/history":
                if self.headers.get("X-Voice-History") != "1":
                    return self._send(403, "forbidden")
                return self._send(200, json.dumps(_read(), ensure_ascii=False), "application/json; charset=utf-8")
            return self._send(404, "not found")

        def do_POST(self):
            # 사용자 정의 헤더를 요구한다. 다른 사이트의 페이지는 사전 확인 없이 이 헤더를 붙일 수 없다
            if not self._host_ok() or self.headers.get("X-Voice-History") != "1":
                return self._send(403, "forbidden")
            p = self.path
            if p.startswith("/api/replay/") and p[len("/api/replay/"):].isdigit():
                args = ["--replay", p[len("/api/replay/"):]]
            elif p == "/api/missed":
                args = ["--missed"]
            elif p == "/api/skip":
                args = ["--skip"]
            elif p == "/api/stop":
                args = ["--stop"]
            else:
                return self._send(404, "not found")
            r = subprocess.run([speak] + args, capture_output=True, text=True, timeout=20)
            return self._send(200, (r.stdout or r.stderr).strip()[:300])

    ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()


def main():
    a = sys.argv[1:]
    if not a:
        print(__doc__)
        return 2
    c = a[0]
    if c == "add":
        print(add(a[1], sys.stdin.read().rstrip("\n")))
    elif c == "status":
        set_status(int(a[1]), a[2])
    elif c == "get":
        r = get(int(a[1]))
        if not r:
            return 1
        sys.stdout.write(r["session"] + "\n" + r["text"] + "\n")
    elif c == "last":
        rows = [r for r in _read() if r["session"] == a[1]]
        if not rows:
            return 1
        print(rows[-1]["id"])
    elif c == "missed":
        for r in _read():
            if r["status"] in MISSED:
                print(r["id"])
    elif c == "list":
        cmd_list(int(a[1]) if len(a) > 1 else 20, a[2] if len(a) > 2 else None)
    elif c == "serve":
        serve(int(a[1]), a[2])
    else:
        print(__doc__)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
