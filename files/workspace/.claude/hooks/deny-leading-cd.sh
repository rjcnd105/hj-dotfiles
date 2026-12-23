#!/bin/sh
# PreToolUse(Bash) 훅. `cd <dir> && ...`처럼 cd로 시작하는 복합 명령을 막고 고쳐 쓸 방법을 돌려준다.
# Claude Code auto 모드 분류기가 이런 명령을 자주 막아서(2026-11-25 집계: 차단 35건 중 12건),
# 분류기까지 가기 전에 바로 되돌려 보내는 편이 빠르다. cd만 단독으로 쓴 명령은 그대로 둔다.
[ -x "$HOME/.local/bin/hj-guard" ] && exec "$HOME/.local/bin/hj-guard" --cd-only
exec sh "$(dirname "$0")/ask-protected-push.sh" --cd-only
