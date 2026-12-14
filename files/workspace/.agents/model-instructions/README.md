# 모델별 지침

`~/.agents/model-instructions/<모델 ID에 포함될 문자열>/*.md`에 지침을 둔다. 예를 들어 `6.3-astra/10-acceptance.md`는 `gpt-6.3-astra`와 `openai/gpt-6.3-astra:batch`에 모두 적용된다. 다른 모델은 폴더만 추가하면 된다.

[load.mjs](./load.mjs)는 도구가 전달한 모델 ID를 대소문자까지 그대로 비교한다. 폴더명은 정규식이 아니다. 일치하는 폴더가 여러 개면 폴더명 순으로, 각 폴더 바로 아래의 `.md` 파일은 파일명 순으로 합친다. 숨김 파일·심볼릭 링크·빈 파일은 제외한다. 이 파일처럼 최상위에 놓인 문서는 전달하지 않는다.

- **Pi**: [minimal-prompt.js](../../.config/pi/extensions/minimal-prompt.js)가 요청마다 현재 모델의 지침만 붙인다. 대화 기록에 저장하지 않는다. 파일을 수정한 뒤 열린 세션에서는 `/reload`로 캐시를 갱신한다.
- **Codex**: [hooks.json](../../.codex/hooks.json)의 `SessionStart`, `UserPromptSubmit`, `SubagentStart`를 사용한다. `/hooks`에서 새 `model-instructions/hook.mjs` 항목을 검토하고 신뢰해야 한다. 같은 지침이 매번 쌓이지 않도록 세션·에이전트별로 마지막 지침의 해시만 캐시하고 압축·초기화 후 다시 전달한다.
- **Claude Code**: [settings.json](../../.claude/settings.json)의 `SessionStart`와 `PostModelSwitch`에서 각각 `model`과 `to_model`을 사용한다. 모델 ID가 없으면 건너뛴다.
- **Antigravity CLI (`agy`)**: [hooks.json](../../.gemini/config/hooks.json)의 [PreInvocation](https://antigravity.google/docs/hooks/)에서 `modelName`으로 선택한다. 예를 들어 `gemini-4-neon/`은 `gemini-4-neon-high`에 적용된다. 같은 대화·모델에서는 지침이 바뀌지 않으면 `--continue`로 이어도 다시 넣지 않는다.

Codex, Claude Code, `agy`의 훅은 이미 대화에 들어간 내용을 지울 수 없다. 모델 간 지침까지 완전히 분리하려면 새 세션을 쓴다. 다른 도구에 연결할 때는 사용자 입력 대신 도구가 제공하는 모델 ID를 `modelInstructions(id)`에 넘기고, 결과가 비어 있으면 아무것도 추가하지 않는다.
