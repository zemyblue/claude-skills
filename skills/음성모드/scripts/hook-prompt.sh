#!/bin/bash
# UserPromptSubmit 훅: 음성 모드 스위치가 켜져 있으면 모델에게 음성 모드 안내를 넣는다. 꺼져 있으면 아무것도 하지 않는다.
[ -f "${HOME}/.claude/voice-mode/enabled" ] || exit 0
cat <<'MSG'
[음성 모드 켜짐] 음성모드 스킬을 따른다. 아직 이 세션에서 스킬을 읽지 않았으면 먼저 Skill 도구로 음성모드를 부른다.
화면 답을 쓰기 직전에 2~4문장 한국어 요약을 ~/.claude/skills/음성모드/scripts/speak.sh 로 읽는다(heredoc <<'EOF').
요약은 사용자 호칭 없이 바로 결론부터 말한다. 예/아니요 질문이면 "네,"/"아니요," 로 시작하고, 그 밖에는 매번 "네," 를 붙이지 않는다. 멈춰는 --stop(대기열도 비움), 다음은 --skip, 다시는 --replay("N번 다시"는 --replay N), 못 들은 것 다시는 --missed, 기록 보여줘는 --open(화면)과 --history(목록), 음성 모드 꺼는 --off. 세션 이름은 speak.sh 가 자동으로 붙이니 요약에 넣지 않는다.
MSG
