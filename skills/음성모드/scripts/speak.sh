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
#   speak.sh --clear 조건  옛 기록 지우기 (--days N, --hours N, --id 3,5, --session 이름, --played, --all; 대기·읽는 중 제외)
#   speak.sh --log [줄]   동작 기록(worker.log) 끝부분과 최근 진단 파일을 보여준다
# 동작 기록은 ~/.claude/voice-mode/worker.log (1MB 넘으면 .1 로 돌림). say 가 VOICE_MODE_SAY_TIMEOUT(기본 60초),
# afplay 가 VOICE_MODE_PLAY_TIMEOUT(기본 180초)을 넘기면 diag/ 에 상태·스택 샘플을 남기고 그 글만 건너뛴다.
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
# say 가 끝나지 않고 멈추면 대기열 전체가 막힌다(2026-12-08 6시간). 넘으면 진단을 남기고 그 글만 건너뛴다
SAY_TIMEOUT="${VOICE_MODE_SAY_TIMEOUT:-60}"
PLAY_TIMEOUT="${VOICE_MODE_PLAY_TIMEOUT:-180}"
LOGFILE="${STATE_DIR}/worker.log"
DIAGDIR="${STATE_DIR}/diag"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SELF="${SCRIPT_DIR}/$(basename "$0")"
HIST="${SCRIPT_DIR}/voice_history.py"
URL="http://127.0.0.1:${PORT}/"
mkdir -p "$QUEUE" "$LASTDIR"

is_on() { [ -f "$SWITCH" ]; }

# 동작 기록. 1MB 를 넘으면 worker.log.1 로 한 번 돌린다
wlog() {
  if [ -f "$LOGFILE" ] && [ "$(stat -f %z "$LOGFILE" 2>/dev/null || echo 0)" -gt 1048576 ]; then
    mv -f "$LOGFILE" "${LOGFILE}.1"
  fi
  printf '%s [%s] %s\n' "$(perl -MPOSIX=strftime -MTime::HiRes=time -e '$t=time; printf "%s.%03d", strftime("%Y-%m-%d %H:%M:%S",localtime $t), ($t-int $t)*1000')" "$$" "$*" >> "$LOGFILE"
}

# 그때의 화면 상태(가볍게, 글마다)
env_snapshot() {
  local disp
  disp="$(pmset -g log 2>/dev/null | awk '$4=="Notification" && /Display is turned/' | tail -1 | sed -E 's/[[:space:]]+/ /g')"
  echo "last-display: ${disp:-?}"
}

# 기본 오디오 출력 장치(system_profiler 라 몇 초 걸린다 — 진단 때만)
audio_output() {
  SwitchAudioSource -c 2>/dev/null && return
  system_profiler SPAudioDataType 2>/dev/null | awk '/Default Output Device: Yes/{print prev; exit} {gsub(/^ +|:$/,""); prev=$0}'
}

# 멈춘 프로세스의 진단: 상태, 스택 샘플, 열린 오디오 관련 파일, 환경
diagnose() {
  local pid="$1" what="$2" f
  mkdir -p "$DIAGDIR"
  f="${DIAGDIR}/$(date +%Y%m%d-%H%M%S)-${what}-${pid}.txt"
  {
    echo "== ${what} pid ${pid} timeout at $(date '+%F %T')"
    echo "== ps"; ps -o pid,ppid,stat,etime,time,command -p "$pid"
    echo "== env"; env_snapshot; echo "output=$(audio_output)"
    echo "== pmset (최근 화면·잠자기)"; pmset -g log 2>/dev/null | awk '$4=="Notification"||$4=="Sleep"||$4=="Wake"||$4=="DarkWake"' | tail -8
    echo "== pmset assertions"; pmset -g assertions 2>/dev/null | head -30
    echo "== coreaudiod"; ps -o pid,stat,etime,%cpu,command -p "$(pgrep -x coreaudiod | head -1)" 2>/dev/null
    echo "== lsof"; lsof -p "$pid" 2>/dev/null | tail -40
    echo "== sample (3초 스택)"; sample "$pid" 3 2>&1 | head -200
  } > "$f" 2>&1
  # 진단 파일은 최근 30개만 둔다
  ls -t "$DIAGDIR"/*.txt 2>/dev/null | tail -n +31 | while read -r old; do rm -f "$old"; done
  echo "$f"
}

# pid 가 끝날 때까지 기다린다. pid 파일이 사라지면(밖에서 멈춤) 죽이고, 제한 시간을 넘으면 진단 뒤 죽인다
# 돌려주는 값: 프로세스 종료 코드, 제한 시간 초과는 124
wait_with_timeout() {
  local pid="$1" limit="$2" what="$3" start now
  start=$(date +%s)
  while kill -0 "$pid" 2>/dev/null; do
    [ -f "$PIDFILE" ] || { kill "$pid" 2>/dev/null; break; }
    now=$(date +%s)
    if [ $((now - start)) -ge "$limit" ]; then
      wlog "TIMEOUT ${what} pid=${pid} after ${limit}s — diag $(diagnose "$pid" "$what")"
      kill "$pid" 2>/dev/null
      sleep 1
      kill -0 "$pid" 2>/dev/null && { kill -9 "$pid" 2>/dev/null; wlog "${what} pid=${pid} needed SIGKILL"; }
      wait "$pid" 2>/dev/null
      return 124
    fi
    sleep 0.1
  done
  wait "$pid"
}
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
  [ -d "$LOCK" ] && wlog "stale worker lock (pid $(cat "$LOCK/pid" 2>/dev/null || echo none) not alive) — restarting worker"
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
  wlog "worker start voice=${VOICE} rate=${RATE} say_timeout=${SAY_TIMEOUT}s play_timeout=${PLAY_TIMEOUT}s"
  while :; do
    local item; item="$(next_item)"
    if [ -z "$item" ]; then
      rm -rf "$LOCK"
      # 잠금을 푸는 사이에 들어온 글이 있으면 다시 맡는다
      [ -n "$(next_item)" ] && mkdir "$LOCK" 2>/dev/null && { echo $$ > "$LOCK/pid"; continue; }
      wlog "worker exit (queue empty)"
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
    wlog "item #${id:-?} session=${session} chars=${#body}"
    # 화면 상태 조회(pmset)는 몇 초 걸리므로 재생을 막지 않게 뒤에서 남긴다
    ( wlog "env #${id:-?} $(env_snapshot)" ) &
    local t0 t1 sp rc timedout=""
    t0=$(date +%s)
    say -v "$VOICE" -r "$RATE" -o "$audio" -f "${STATE_DIR}/speaking.txt" 2>>"$LOGFILE" &
    sp=$!
    echo "$sp" > "$PIDFILE"
    wlog "say start pid=${sp}"
    # 단축어 "음성 멈춤"은 say 만 죽이고 say.pid 를 지운다. pid 파일이 사라지면 멈춤으로 본다
    wait_with_timeout "$sp" "$SAY_TIMEOUT" say
    rc=$?
    t1=$(date +%s)
    wlog "say end pid=${sp} rc=${rc} took=$((t1 - t0))s audio=$(stat -f %z "$audio" 2>/dev/null || echo none)B"
    [ $rc -eq 124 ] && timedout=say
    if [ $rc -eq 0 ] && [ -f "$PIDFILE" ]; then
      t0=$(date +%s)
      afplay "$audio" 2>>"$LOGFILE" &
      sp=$!
      echo "$sp" > "$PIDFILE"
      wlog "afplay start pid=${sp} duration=$(afinfo "$audio" 2>/dev/null | awk '/estimated duration/{print $3}')s"
      wait_with_timeout "$sp" "$PLAY_TIMEOUT" afplay
      rc=$?
      t1=$(date +%s)
      wlog "afplay end pid=${sp} rc=${rc} took=$((t1 - t0))s"
      [ $rc -eq 124 ] && timedout=afplay
    elif [ $rc -eq 0 ]; then
      rc=1
    fi
    rm -f "$PIDFILE" "$playing"
    if [ $rc -eq 0 ]; then
      [ -n "$id" ] && hist status "$id" played
      wlog "result #${id:-?} played"
    elif [ -n "$timedout" ]; then
      # 제한 시간 초과는 그 글만 건너뛰고 다음 글로 간다 ("못 들은 것 다시"로 다시 들을 수 있다)
      rm -f "$SKIPFLAG"
      [ -n "$id" ] && hist status "$id" skipped
      wlog "result #${id:-?} skipped (timeout in ${timedout})"
    elif [ -f "$SKIPFLAG" ]; then
      rm -f "$SKIPFLAG"
      [ -n "$id" ] && hist status "$id" skipped
      wlog "result #${id:-?} skipped (--skip) rc=${rc}"
    else
      # 밖에서 멈춤(--stop, 단축어 pkill) — 대기열을 비우고 끝낸다
      [ -n "$id" ] && hist status "$id" stopped
      wlog "result #${id:-?} stopped rc=${rc} — clearing queue, worker exit"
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
    wlog "cmd --off from $(resolve_session)"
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
    wlog "cmd --stop from $(resolve_session) (playing pid=$(cat "$PIDFILE" 2>/dev/null || echo none))"
    stop_all
    echo "stopped (queue cleared)"
    exit 0
    ;;
  --skip)
    wlog "cmd --skip from $(resolve_session) (playing pid=$(cat "$PIDFILE" 2>/dev/null || echo none))"
    touch "$SKIPFLAG"
    kill_current
    echo "skipped"
    exit 0
    ;;
  --clear)
    # 옛 기록 지우기. 예: --clear --days 3 / --clear --id 5,7 / --clear --session 이름 / --clear --all
    shift
    [ $# -eq 0 ] && { echo "조건이 필요합니다: --days N | --hours N | --id 3,5 | --session 이름 | --played | --all"; exit 2; }
    wlog "cmd --clear $* from $(resolve_session)"
    hist clear "$@"
    exit $?
    ;;
  --log)
    # 동작 기록 끝부분과 최근 진단 파일 목록
    tail -n "${2:-40}" "$LOGFILE" 2>/dev/null || echo "no log yet (${LOGFILE})"
    ls -t "$DIAGDIR"/*.txt 2>/dev/null | head -5 | sed 's/^/diag: /'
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
