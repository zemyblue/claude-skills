#!/bin/bash
# 음성모드 스킬의 읽기 도구. 여러 세션이 동시에 읽어도 끊지 않고 차례로 읽는다(대기열).
#   speak.sh              표준입력의 글을 기록하고 대기열에 넣는다. 앞 글이 끝나면 차례로 읽는다
#   speak.sh --replay     이 세션이 마지막으로 읽은 글을 대기열에 다시 넣는다
#   speak.sh --replay N   기록 N 번 글을 다시 읽는다 (세션 상관없이)
#   speak.sh --missed     건너뛰거나 멈춰서 못 들은 글을 오래된 순으로 다시 읽는다
#   speak.sh --history [개수] [세션]   기록 목록을 화면에 보여준다 (기본 20개)
#   speak.sh --open       기록 화면을 연다 (cmux 안이면 옆 브라우저 창, 아니면 기본 브라우저)
#   speak.sh --server start|stop|status   기록 화면 서버 (127.0.0.1 전용)
#   speak.sh --skip       지금 읽는 글만 건너뛰고 다음 글로 넘어간다
#   speak.sh --stop       지금 읽는 것을 멈추고 대기열도 비운다
#   speak.sh --on         음성 모드 스위치를 켜고 기록 화면 서버를 띄운다
#   speak.sh --off        스위치를 끄고 읽던 것, 대기열, 서버를 멈춘다
#   speak.sh --status     스위치 상태, 대기열 길이, 기록 화면 주소를 알려준다
# 읽을 때 앞 글과 세션이 다르거나 뒤에 다른 세션 글이 기다리면 "<세션 이름> 세션입니다." 를 먼저 읽는다.
# 세션 이름은 VOICE_MODE_SESSION > ~/.claude/sessions/<claude pid>.json 의 name > 현재 폴더 이름 순으로 정한다.
# 단축어 "음성 멈춤"(pkill -x say) 처럼 say 가 밖에서 죽으면 --stop 과 같이 대기열을 비운다.
# 목소리와 빠르기는 환경변수로 바꾼다: VOICE_MODE_VOICE (기본 "Yuna (Premium)"), VOICE_MODE_RATE (기본 200)
# 기록은 ~/.claude/voice-mode/history.jsonl (최근 200개, 7일). 기록 화면 포트는 VOICE_MODE_PORT (기본 47391)
set -u
STATE_DIR="${HOME}/.claude/voice-mode"
QUEUE="${STATE_DIR}/queue"
LASTDIR="${STATE_DIR}/last"
LOCK="${STATE_DIR}/worker.lock"
PIDFILE="${STATE_DIR}/say.pid"
SKIPFLAG="${STATE_DIR}/skip"
LASTSESSION="${STATE_DIR}/last-session"
SWITCH="${STATE_DIR}/enabled"
SERVERPID="${STATE_DIR}/server.pid"
VOICE="${VOICE_MODE_VOICE:-Yuna (Premium)}"
RATE="${VOICE_MODE_RATE:-200}"
HEAD_MS="${VOICE_MODE_HEAD_MS:-600}"
TAIL_MS="${VOICE_MODE_TAIL_MS:-800}"
PORT="${VOICE_MODE_PORT:-47391}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SELF="${SCRIPT_DIR}/$(basename "$0")"
HIST="${SCRIPT_DIR}/voice_history.py"
URL="http://127.0.0.1:${PORT}/"
mkdir -p "$QUEUE" "$LASTDIR"

is_on() { [ -f "$SWITCH" ]; }
hist() { python3 "$HIST" "$@"; }

session_name_from_pid() {
  local f="${HOME}/.claude/sessions/$1.json"
  [ -f "$f" ] || return 1
  python3 -c 'import json,sys
n=json.load(open(sys.argv[1])).get("name") or ""
print(n.strip())' "$f" 2>/dev/null
}

resolve_session() {
  if [ -n "${VOICE_MODE_SESSION:-}" ]; then echo "$VOICE_MODE_SESSION"; return; fi
  local name=""
  if [ -n "${CMUX_CLAUDE_PID:-}" ]; then name="$(session_name_from_pid "$CMUX_CLAUDE_PID")"; fi
  if [ -z "$name" ]; then
    # 부모 프로세스를 거슬러 올라가 claude 세션 파일이 있는 pid 를 찾는다
    local p=$PPID i=0
    while [ -n "$p" ] && [ "$p" -gt 1 ] && [ $i -lt 10 ]; do
      name="$(session_name_from_pid "$p")"
      [ -n "$name" ] && break
      p="$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')"
      i=$((i + 1))
    done
  fi
  [ -z "$name" ] && name="$(basename "$PWD")"
  echo "$name"
}

# 세션 이름을 파일 이름에 쓸 수 있게 바꾼다
session_key() { printf '%s' "$1" | tr '/:' '__'; }

# 대기열 파일의 둘째 줄 "#번호" 에서 기록 번호를 꺼낸다 (예전 형식이면 빈 값)
item_id() { sed -n '2p' "$1" 2>/dev/null | sed -n 's/^#\([0-9][0-9]*\)$/\1/p'; }

# 대기열을 비운다. 지워지는 글은 기록에 "못 읽음" 으로 남긴다
clear_queue() {
  local f id
  for f in "$QUEUE"/*.txt; do
    [ -f "$f" ] || continue
    id="$(item_id "$f")"
    rm -f "$f"
    [ -n "$id" ] && hist status "$id" dropped
  done
}

kill_current() {
  if [ -f "$PIDFILE" ]; then
    kill "$(cat "$PIDFILE")" 2>/dev/null
    rm -f "$PIDFILE"
  fi
}

stop_all() {
  clear_queue
  # 일꾼은 say 가 죽은 것을 보고 스스로 끝난다(건너뛰기 표시가 없으므로)
  rm -f "$SKIPFLAG"
  kill_current
}

# 대기열 파일 하나 = 첫 줄 세션 이름, 둘째 줄 "#기록번호", 나머지 본문
enqueue() {
  local session="$1" id="$2" body="$3"
  local tmp="${QUEUE}/.tmp.$$"
  printf '%s\n#%s\n%s\n' "$session" "$id" "$body" > "$tmp"
  mv "$tmp" "${QUEUE}/$(perl -MTime::HiRes=time -e 'printf "%.6f", time')-$$.txt"
}

# 기록 번호의 글을 다시 대기열에 넣는다
requeue_id() {
  local id="$1" entry session body
  entry="$(hist get "$id")" || return 1
  session="$(printf '%s\n' "$entry" | head -1)"
  body="$(printf '%s\n' "$entry" | tail -n +2)"
  hist status "$id" queued
  enqueue "$session" "$id" "$body"
}

lock_alive() {
  [ -d "$LOCK" ] || return 1
  local wp; wp="$(cat "$LOCK/pid" 2>/dev/null)"
  if [ -z "$wp" ]; then
    # 다른 글이 막 잠금을 잡고 pid 를 쓰는 중일 수 있다 — 10초 안이면 살아 있다고 본다
    [ $(( $(date +%s) - $(stat -f %m "$LOCK" 2>/dev/null || echo 0) )) -lt 10 ]
    return
  fi
  kill -0 "$wp" 2>/dev/null
}

start_worker() {
  if lock_alive; then return; fi
  rm -rf "$LOCK" 2>/dev/null
  if mkdir "$LOCK" 2>/dev/null; then
    nohup "$SELF" --worker >/dev/null 2>&1 &
    echo $! > "$LOCK/pid"
  fi
}

server_alive() { [ -f "$SERVERPID" ] && kill -0 "$(cat "$SERVERPID")" 2>/dev/null; }

start_server() {
  server_alive && return 0
  nohup python3 "$HIST" serve "$PORT" "$SELF" >"${STATE_DIR}/server.log" 2>&1 &
  echo $! > "$SERVERPID"
  sleep 0.5
  server_alive
}

stop_server() {
  server_alive && kill "$(cat "$SERVERPID")" 2>/dev/null
  rm -f "$SERVERPID"
}

next_item() { ls "$QUEUE"/*.txt 2>/dev/null | sort | head -1; }

run_worker() {
  while :; do
    local item; item="$(next_item)"
    if [ -z "$item" ]; then
      rm -rf "$LOCK"
      # 잠금을 푸는 사이에 들어온 글이 있으면 다시 맡는다
      [ -n "$(next_item)" ] && mkdir "$LOCK" 2>/dev/null && { echo $$ > "$LOCK/pid"; continue; }
      exit 0
    fi
    local playing="${STATE_DIR}/playing.txt"
    mv "$item" "$playing" 2>/dev/null || continue
    local session body prev others prefix id
    session="$(head -1 "$playing")"
    id="$(item_id "$playing")"
    if [ -n "$id" ]; then body="$(tail -n +3 "$playing")"; else body="$(tail -n +2 "$playing")"; fi
    [ -n "$id" ] && hist status "$id" playing
    prev="$(cat "$LASTSESSION" 2>/dev/null)"
    others="$(for f in "$QUEUE"/*.txt; do [ -f "$f" ] && head -1 "$f"; done | grep -v -x -F "$session" | head -1)"
    prefix=""
    if [ "$session" != "$prev" ] || [ -n "$others" ]; then prefix="${session} 세션입니다. "; fi
    printf '%s\n' "$session" > "$LASTSESSION"
    printf '%s\n' "$body" > "${LASTDIR}/$(session_key "$session").txt"
    # 끝에 무음을 붙인다. Bluetooth 출력은 지연이 있어 say 가 바로 끝나면 마지막 말이 잘린다
    printf '[[slnc %s]] %s%s [[slnc %s]]\n' "$HEAD_MS" "$prefix" "$body" "$TAIL_MS" > "${STATE_DIR}/speaking.txt"
    # 파일로 먼저 만든 뒤 afplay 로 튼다. say 로 바로 틀면 Bluetooth 출력에서 끝이 잘리거나 엉뚱한 소리가 붙는다
    local audio="${STATE_DIR}/speaking.aiff"
    rm -f "$audio"
    say -v "$VOICE" -r "$RATE" -o "$audio" -f "${STATE_DIR}/speaking.txt" &
    local sp=$!
    echo "$sp" > "$PIDFILE"
    wait "$sp"
    local rc=$?
    if [ $rc -eq 0 ] && [ -f "$PIDFILE" ]; then
      afplay "$audio" &
      sp=$!
      echo "$sp" > "$PIDFILE"
      # 단축어 "음성 멈춤"은 say 만 죽이고 say.pid 를 지운다. pid 파일이 사라지면 멈춤으로 본다
      while kill -0 "$sp" 2>/dev/null; do
        [ -f "$PIDFILE" ] || { kill "$sp" 2>/dev/null; break; }
        sleep 0.1
      done
      wait "$sp"
      rc=$?
    elif [ $rc -eq 0 ]; then
      rc=1
    fi
    rm -f "$PIDFILE" "$playing"
    if [ $rc -eq 0 ]; then
      [ -n "$id" ] && hist status "$id" played
    elif [ -f "$SKIPFLAG" ]; then
      rm -f "$SKIPFLAG"
      [ -n "$id" ] && hist status "$id" skipped
    else
      # 밖에서 멈춤(--stop, 단축어 pkill) — 대기열을 비우고 끝낸다
      [ -n "$id" ] && hist status "$id" stopped
      clear_queue
      rm -rf "$LOCK"
      exit 0
    fi
  done
}

case "${1:-}" in
  --worker)
    run_worker
    exit 0
    ;;
  --on)
    touch "$SWITCH"
    if start_server; then echo "voice mode on (history ${URL})"; else echo "voice mode on (history server failed, see ${STATE_DIR}/server.log)"; fi
    exit 0
    ;;
  --off)
    rm -f "$SWITCH"
    stop_all
    stop_server
    echo "voice mode off"
    exit 0
    ;;
  --status)
    n=$(ls "$QUEUE"/*.txt 2>/dev/null | wc -l | tr -d ' ')
    s="off"; is_on && s="on"
    srv="server off"; server_alive && srv="history ${URL}"
    echo "${s} (queue ${n}, ${srv})"
    exit 0
    ;;
  --stop)
    stop_all
    echo "stopped (queue cleared)"
    exit 0
    ;;
  --skip)
    touch "$SKIPFLAG"
    kill_current
    echo "skipped"
    exit 0
    ;;
  --history)
    hist list "${2:-20}" "${3:-}"
    exit 0
    ;;
  --server)
    case "${2:-status}" in
      start) if start_server; then echo "history server ${URL}"; else echo "failed, see ${STATE_DIR}/server.log"; exit 1; fi ;;
      stop) stop_server; echo "history server stopped" ;;
      *) if server_alive; then echo "history server ${URL}"; else echo "history server off"; fi ;;
    esac
    exit 0
    ;;
  --open)
    start_server || { echo "history server failed, see ${STATE_DIR}/server.log"; exit 1; }
    if [ -n "${CMUX_WORKSPACE_ID:-}" ] && command -v cmux >/dev/null 2>&1; then
      cmux browser open "$URL" --focus false >/dev/null 2>&1 || open "$URL"
    else
      open "$URL"
    fi
    echo "opened ${URL}"
    exit 0
    ;;
esac

if ! is_on; then
  [ -z "${1:-}" ] && cat >/dev/null
  echo "voice mode is off, not spoken"
  exit 0
fi

# 켜져 있으면 기록 화면 서버도 살려 둔다 (재부팅 뒤 등)
server_alive || start_server >/dev/null 2>&1

SESSION="$(resolve_session)"

case "${1:-}" in
  --replay)
    if [ -n "${2:-}" ]; then
      id="${2#\#}"
      if requeue_id "$id"; then start_worker; echo "replaying #${id}"; else echo "no history #${id}"; fi
    else
      id="$(hist last "$SESSION")"
      if [ -n "$id" ] && requeue_id "$id"; then
        start_worker
        echo "replaying #${id} for ${SESSION}"
      else
        echo "nothing to replay for ${SESSION}"
      fi
    fi
    ;;
  --missed)
    ids="$(hist missed)"
    if [ -z "$ids" ]; then echo "nothing missed"; exit 0; fi
    for id in $ids; do requeue_id "$id"; done
    start_worker
    echo "replaying missed: $(echo $ids | tr ' ' ',')"
    ;;
  *)
    text="$(cat)"
    if [ -z "${text//[[:space:]]/}" ]; then
      echo "empty text, nothing spoken" >&2
      exit 1
    fi
    id="$(printf '%s' "$text" | hist add "$SESSION")"
    enqueue "$SESSION" "$id" "$text"
    start_worker
    n=$(ls "$QUEUE"/*.txt 2>/dev/null | wc -l | tr -d ' ')
    echo "queued #${id} for ${SESSION} (${#text} chars, waiting ${n})"
    ;;
esac
