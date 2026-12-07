# claude-skills

직접 만든 Claude Code 스킬 모음. 스킬 하나가 `skills/` 아래 폴더 하나다.

| 스킬 | 버전 | 내용 |
|---|---|---|
| [음성모드](skills/음성모드/SKILL.md) | 0.3.0 | 답변을 한국어 음성 요약으로 읽어 줌. 대기열, 기록 화면·지우기, 다시 듣기, 동작 기록·멈춤 진단 (macOS) |

## 설치

```sh
git clone https://github.com/zemyblue/claude-skills.git ~/projects/claude-skills
cp -R ~/projects/claude-skills/skills/<스킬 이름> ~/.claude/skills/
```

스킬 폴더에 `install.sh`가 있으면 복사 대신 그것을 실행한다(훅 등록 같은 설정까지 한다).

```sh
~/projects/claude-skills/skills/음성모드/install.sh
```

## 스킬을 넣거나 고칠 때

- `skills/<이름>/SKILL.md`가 있어야 한다. 버전을 올리면 그 파일의 버전 표와 위 표를 같이 고친다.
- 쓰는 쪽(`~/.claude/skills/<이름>`)에서 고쳤으면 이 저장소로 복사해 온 뒤 커밋한다.
- 계정 식별자, 토큰, 개인 경로가 든 파일은 넣지 않는다. 서명한 단축어(`*.shortcut`)는 `.gitignore`가 막는다.

## 라이선스

[MIT](LICENSE)
