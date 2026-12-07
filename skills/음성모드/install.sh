#!/bin/bash
# 음성모드 스킬 설치 (다른 맥에서 실행). 이 폴더를 ~/.claude/skills/음성모드 에 둔 뒤 실행한다.
set -euo pipefail
SKILL_DIR="$(cd "$(dirname "$0")" && pwd)"
TARGET="$HOME/.claude/skills/음성모드"
SETTINGS="$HOME/.claude/settings.json"
HOOK_CMD='"$HOME/.claude/skills/음성모드/scripts/hook-prompt.sh"'

# 1. 스킬 폴더 자리 확인
if [ "$SKILL_DIR" != "$TARGET" ]; then
  mkdir -p "$HOME/.claude/skills"
  if [ -e "$TARGET" ]; then
    BACKUP="${TARGET}.bak.$(date +%Y%m%d-%H%M%S)"
    mv "$TARGET" "$BACKUP"
    echo "기존 스킬 백업: $BACKUP"
  fi
  cp -R "$SKILL_DIR" "$TARGET"
  echo "스킬 복사: $TARGET"
fi
chmod +x "$TARGET"/scripts/*.sh "$TARGET/install.sh"

# 2. UserPromptSubmit 훅 등록 (이미 있으면 건너뜀, 기존 설정은 유지)
command -v jq >/dev/null || { echo "jq 가 필요합니다: brew install jq"; exit 1; }
[ -f "$SETTINGS" ] || echo '{}' > "$SETTINGS"
if jq -e --arg c "$HOOK_CMD" '[.hooks.UserPromptSubmit[]?.hooks[]?.command] | index($c)' "$SETTINGS" >/dev/null; then
  echo "훅: 이미 등록됨"
else
  cp "$SETTINGS" "$SETTINGS.bak.voice-mode"
  jq --arg c "$HOOK_CMD" '.hooks.UserPromptSubmit = ((.hooks.UserPromptSubmit // []) + [{"hooks":[{"type":"command","command":$c,"timeout":5}]}])' "$SETTINGS.bak.voice-mode" > "$SETTINGS"
  echo "훅: 등록함 (백업 $SETTINGS.bak.voice-mode)"
fi

# 3. 목소리 확인
if say -v '?' | grep -q '^Yuna (Premium)'; then
  echo "목소리: Yuna (Premium) 있음"
else
  echo "목소리: Yuna (Premium) 없음 — 시스템 설정 > 손쉬운 사용 > 읽기 및 말하기 > 목소리 관리 > 한국어 에서 받으세요"
fi

# 4. 멈춤 단축어를 이 맥에서 서명하고 추가 창 열기 (추가 후 키 지정은 직접)
#    서명본에는 서명한 사람의 Apple 계정 식별자가 들어가므로 저장소에는 서명 안 된 파일만 둔다
SIGNED_DIR="$HOME/.claude/voice-mode"
mkdir -p "$SIGNED_DIR"
SIGNED="$SIGNED_DIR/음성 멈춤.shortcut"
if ! shortcuts sign --mode anyone --input "$TARGET/assets/음성 멈춤.unsigned.shortcut" --output "$SIGNED"; then
  echo "단축어 서명 실패 — 단축어 앱에서 '음성 멈춤' 을 직접 만드세요 (셸 스크립트: pkill -x say; rm -f \"\$HOME/.claude/voice-mode/say.pid\")"
  exit 1
fi
open "$SIGNED"
echo "단축어: 추가 창을 열었습니다. '단축어 추가' 후, 세부사항(ⓘ)에서 키보드 단축키 ⌃⌥⌘. 를 지정하고, 처음 실행 때 '항상 허용' 을 누르세요."
echo "끝. 음성 모드를 켜려면: $TARGET/scripts/speak.sh --on"
