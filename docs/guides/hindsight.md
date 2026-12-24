# Hindsight 메모리 서버

Claude Code, Codex, pi, Antigravity가 공유하는 장기 기억 서버다. 용어는 [GLOSSARY.md](../../GLOSSARY.md), 임베딩 모델 결정은 [ADR 0001](../adr/0001-hindsight-embedding-kure-v3-1024.md)을 본다.

## 구성

| 부분 | 위치 | 내용 |
|---|---|---|
| 서버 | `systems/homelab/hindsight.nix` | Hindsight API 1.3.1-slim 컨테이너(`text2date` `hs-date-1` 포함), 외부 Vulkan 리랭커(`KURE-Reranker-nano`), 공유 PostgreSQL의 `hindsight` DB(pgvector) |
| 임베딩 | 같은 파일 | llama.cpp로 KURE-v3 서빙, 앞단 프록시가 1,024차원으로 절단 |
| LLM | 같은 파일 | OpenRouter `deepseek/deepseek-v4.1-flash-1214` (retain의 사실 추출, reflect). `modelrun/fp4`→`pearl-research/fp4`→`deepinfra/fp8` 순 + `max_price`($0.10/$0.32) 상한, retain만 `reasoning.enabled=false` 적용 |
| 공개 경로 | 같은 파일 | Caddy(loopback) → cloudflared. 인증은 Hindsight API 키 |
| 백업 | `systems/homelab/backup.nix` | 야간 논리 덤프에 `hindsight` DB 포함 |
| 클라이언트 | `homes/workspace/hindsight.nix` | `@vectorize-io/hindsight-coding-agents` 0.9.1을 store에 고정, 설정은 sops로 렌더 |

API 호스트명에는 Cloudflare Access를 걸지 않는다. 코딩 에이전트 클라이언트가 `Authorization: Bearer` 헤더만 보낼 수 있어서다. `/metrics`는 Caddy에서 막는다.

대시보드(Control Plane 1.3.1)는 별도 호스트명 `hindsight-ui.deopjib.cc`로 열고 Beszel과 같은 방식으로 Cloudflare Access(이메일 OTP) 뒤에 둔다. 대시보드 컨테이너가 API 키를 들고 API를 대신 호출하므로, 이 호스트명은 Access 앱 없이 열면 안 된다.

실시간 통합(auto consolidation), 코드베이스 조사, git 이력 시딩, 페이지, mental model은 쓰지 않고, observation 통합은 야간 배치(`hindsight-consolidate.timer`, 02:30)로 분리해 돌린다. 에이전트는 세션의 첫 프롬프트에 `world`+`experience` recall 결과(`max_tokens: 1000`, `injectTimeoutMs: 7000`)를 한 번 주입받고(결과가 없으면 다섯 번째 프롬프트까지 다시 시도), 응답이 끝날 때마다 그 세션 대화를 retain한다. 같은 세션은 문서 하나로 덮어쓴다.

## 기억 정책

bank는 저장소마다 하나씩 생기고(`coding-agent::<저장소>`), 모든 bank가 서버 기본값을 그대로 쓴다. 정책은 `systems/homelab/hindsight.nix` 한 곳에서 바꾼다. 클라이언트는 `manageBankConfig: false`라서 bank에 자기 mission이나 retain strategy를 쓰지 않는다.

bank 이름은 저장소 이름에서 나오고, 저장소 밖에서는 세션을 시작한 디렉터리 이름이 된다. 예외는 `homes/workspace/hindsight.nix`에 둔다. `mapPathToBank`는 clone이 여러 개이거나 이름을 고정할 프로젝트를 한 bank로 모으고, `paths.<경로>.disabled`는 Codex 앱의 프로젝트 없는 대화·자동화(`~/Documents/Codex`)처럼 기억이 필요 없는 경로를 끈다. 프로젝트 저장소의 mise env(`HINDSIGHT_BANK_ID`)는 하네스가 env를 물려받지 못하면 적용되지 않아 bank가 갈라졌다. `mapPathToBank`는 env보다 우선한다.

- 추출은 `custom` 모드다. `HINDSIGHT_API_RETAIN_CUSTOM_INSTRUCTIONS`가 실패(원인과 해결), 검증된 성공, 사용자 피드백, 확정된 결정만 남기게 하고, 에이전트가 한 일·사용자 요청·그 작업에 한정된 승인과 위임·진행 보고·조사 배경·저장소에 이미 있는 내용·기억에서 인용된 내용(자동 주입, recall, reflect 답)은 버리게 한다.
- 규칙은 chunk마다 따로 적용된다. 그래서 "조각 하나에서 3건을 넘는 일은 드물다"처럼 조각 기준으로 썼다. Hindsight 문서는 `HINDSIGHT_API_RETAIN_MISSION`을 출발점으로 권하지만, 실제 세션 조각 4개로 비교하면 mission 방식(`concise` + mission)이 25건, 이전 `custom` 규칙이 22건, 지금 규칙이 13건이었다(2026-11-12, `dry-run-extract`). mission과 `custom`을 함께 두지 않는다.
- 제외 조항은 건수를 줄이기보다 다른 사실로 자리를 채운다. chunk당 3–4건은 거의 그대로이고, 뺀 자리에 덜 중요한 사실이 들어온다. 그래서 효과가 측정된 조항만 둔다. 승인·위임과 기억 인용 조항은 chunk 9개를 5회씩 번갈아 돌려 198건이 176건이 됐고(2026-11-12), 일회성 승인 사실이 5회 중 2회에서 0회로, 주입된 기억을 다시 뽑는 경우가 5회 중 5회에서 1회로 줄었으며 꼭 남아야 하는 사실은 그대로였다. "요약·보고에서 다시 뽑지 말라"는 조항은 효과가 없었고, "건수를 채우지 말라"는 문장은 넣으면 204건으로 늘고 기각된 요청까지 선호로 뽑혔다. 둘 다 채택하지 않았다.
- 사실은 입력 언어로 쓰게 되어 있지만 프롬프트 수준 지시라 가끔 영어로 나온다(영어 사실이 섞인 실행이 이전 규칙 45회 중 3회, 지금 규칙 8회). 영어 사실을 겨냥한 한국어 질문 5개에서는 16–19건 중 1–3위로 검색됐다. 강제하려면 `HINDSIGHT_API_LLM_OUTPUT_LANGUAGE`가 있는데 서버 전체에 걸리고 reflect 답 언어도 바꾼다. 지금은 설정하지 않았다.
- chunk 크기는 12,000자다. 긴 세션은 여러 chunk로 나뉜다(157,000자 세션이 14개). 크게 잡는 이유는 한 조각 안에서 대화가 스스로 고친 내용의 최종 상태를 보게 하려는 것이다.
- reflect에는 `HINDSIGHT_API_REFLECT_MISSION`으로 물은 것만 기억에서 120단어 안으로, 값은 그대로 인용해 답하게 했다. "짧게"라고만 쓰면 줄지 않는다. 같은 질문에서 출력 1,201토큰·25.7초가 배포 후 362토큰·16.5초가 됐다(2026-11-12, 입력은 약 40,000토큰으로 같다). reflect는 에이전트가 `hindsight_reflect`를 부를 때만 돈다. 문구는 배포 전에 bank override(`PATCH .../config`의 `reflect_mission`)로 시험하고 `DELETE .../config`로 지운다.
- 클라이언트 recall은 `world`, `experience` 타입(`max_tokens: 1000`)을 찾는다. 야간 배치로 observation이 쌓이더라도 라이브 A/B 실측(2026-12-07)상 `world`+`experience`가 `observation` 대비 35–42% 빠르고(2.4s vs 3.6–4.1s) 동일 Top-1 정확도를 유지하며 당일 기억 지연도 없다.
- 자동 주입 recall(`budget=low`)은 리랭커 후보를 80개로 제한한다(`HINDSIGHT_API_RERANKER_MAX_CANDIDATES_LOW`, 기본 300). 리랭커는 CPU에서 후보 1개에 약 44ms가 들어, 사실이 943건인 little-bird-village bank에서는 질의 10개 중 9개가 후보 118–239개를 리랭킹하는 데 3.6–11초를 썼고, 요청 전체로는 10개 중 8개가 8.7–17초로 클라이언트 제한 7초(`injectTimeoutMs`)를 넘겨 주입이 빈손으로 끝났다. 실제 질의 10개의 trace에서 최종 결과 148건이 RRF 순위 몇 위 안에 있었는지 세면 40위 72%, 60위 80%, 80위 88%, 100위 91%, 150위 97%였다(2026-11-13). 80은 후보당 44ms로 계산하면 리랭킹이 약 3.5초인 값이다. 배포 후 같은 질의에서 리랭킹은 2.5–3.3초, 요청 전체는 2.6–7.9초가 됐고(7초 초과 10개 중 8개 → 2개), 클라이언트 자동 주입은 8회 모두 4.0–5.8초에 15–17건을 받았다. 그래도 `inject_recall_failed`가 이어지면 상한을 더 낮추지 말고 `injectTimeoutMs`를 올린다. 리랭킹 밖에서 요청마다 1–8초가 더 걸리는 때가 있기 때문이다. `mid`·`high` recall은 그대로다. `HINDSIGHT_API_RERANKER_LOCAL_BUCKET_BATCHING`은 길이순으로 배치를 묶어 패딩을 줄이는 설정이고 점수는 바뀌지 않는다. recall은 LLM을 쓰지 않으므로 `"trace": true`로 단계별 시간을 비용 없이 잴 수 있다.
- 페이지는 observation에서 만들어지므로 통합이 꺼진 동안에는 내용이 생기지 않는다. 그래서 클라이언트의 턴마다 하는 페이지 조회와 도구 안내 재주입을 `pageRefreshEveryTurns`로 사실상 껐고(0은 기본값 1로 되돌아가 큰 값을 쓴다), 끌 수 없는 세션 시작 안내문에는 `toolGuideExtra`로 "페이지 대신 `hindsight_reflect`"를 덧붙였다.

규칙을 바꿀 때는 배포 전에 `POST /v1/default/banks/<bank>/memories/dry-run-extract`에 실제 chunk 본문과 `retain_custom_instructions`를 넣어 건수와 내용을 비교한다. 이 호출은 저장하지 않는다. 서버가 실제로 쓰는 프롬프트는 `POST .../prompts/preview`로 본다.

특정 bank만 다르게 하려면 대시보드나 `PATCH /v1/default/banks/<bank>/config`로 그 bank에 override를 건다.

### 규칙으로 막지 못하는 것과 정리

규칙은 chunk 하나만 보고, retain에는 중복 제거가 없으며 통합은 꺼져 있다. 그래서 같은 사실이 다른 chunk나 다른 세션에서 다시 저장되는 것, 나중에 채택하지 않은 선택지의 조사 내용, 이후에 바뀌어 낡은 사실은 규칙으로 막지 못한다. 2026-11-12에 125건을 읽어 보니 42건이 도움이 되지 않았고, 그중 35건이 이 세 가지였다(다른 기억이나 현재 상태와 어긋남 13, 중복 13, 채택하지 않은 선택지 조사 9). 나머지 7건은 일회성 승인과 원인 없는 증상으로, 승인 쪽은 위 조항이 줄인다.

이런 기억은 지우지 않고 무효화한다. recall과 `memories/list`에서 빠지고 기록은 남으며 되돌릴 수 있다.

```sh
# 무효화. 되돌릴 때는 {"state":"valid"}
curl -X PATCH "$HINDSIGHT_URL/v1/default/banks/<bank>/memories/<memory_id>" \
  -H "Authorization: Bearer $HINDSIGHT_API_KEY" -H 'Content-Type: application/json' \
  -d '{"state":"invalidated","reason":"중복"}'
```

진행 중인 세션은 길어질 때마다 마지막 chunk를 다시 추출해 그 chunk의 사실 id가 바뀐다. 정리는 끝난 세션의 기억을 대상으로 한다. `reprocess`는 무효화한 사실을 되살리므로 함께 쓰지 않는다.

## 서버 배포 순서

새 sops secret과 그것을 `LoadCredential`로 읽는 서비스를 한 switch에 넣으면 `243/CREDENTIALS`로 실패한다. 그래서 단계별 옵션이 셋이다.

1. `homelab.hindsight.enable` — secret, DB, 임베딩, 리랭커, API 라우팅.
2. `homelab.hindsight.server.enable` — DB 설정 oneshot과 API 컨테이너.
3. `homelab.hindsight.dashboard.enable` — 대시보드 컨테이너와 그 라우팅. 대시보드용 env 템플릿은 1에 들어 있다.

sops 템플릿의 `restartUnits`에는 이미 있는 유닛만 넣는다. 없는 유닛이 들어가면 `sops-install-secrets`가 try-restart 실패로 죽어 switch가 깨지고, 이 유닛에 의존하는 `cloudflared`와 `hindsight`가 멈춘다(2026-11-12 실측, 약 4분 중단).

새 호스트에 올릴 때는 1을 먼저 배포하고 2와 3을 따로 배포한다. 대시보드 호스트명은 DNS 레코드보다 Access 앱을 먼저 만든다. 공개 호스트명은 Cloudflare DNS에 터널 레코드로 직접 추가한다.

## 에이전트 연결

네 에이전트가 `~/.hindsight/coding-agents`(Nix store 링크)의 같은 런타임과 `~/.hindsight/coding-agent.json`을 읽는다. 등록 위치는 다음과 같다.

| 에이전트 | hook / extension | MCP |
|---|---|---|
| Claude Code | `files/workspace/.claude/settings.json`의 `hooks` | `~/.claude.json` (아래 명령) |
| Codex | `files/workspace/.codex/hooks.json` | `files/workspace/.codex/config.toml`의 `mcp_servers.hindsight` |
| pi | `files/workspace/.config/pi/settings.json`의 `extensions` | extension이 도구를 직접 등록 |
| Antigravity | `files/workspace/.gemini/config/hooks.json` | `files/workspace/.gemini/config/mcp_config.json`의 `mcpServers.hindsight` |

스킬 `hindsight-coding-agent`는 `homes/workspace/hindsight.nix`가 버전 독립 별칭 `~/.hindsight/skill`로 노출하고, `files/workspace/.agents/skills`·`.claude/skills`의 out-of-store 심링크는 이 별칭만 가리킨다(Antigravity용 `~/.gemini/config/skills/hindsight-coding-agent`도 동일 모듈이 직접 링크한다). 별칭 도입 이전 generation으로 롤백할 때는 두 out-of-store 심링크도 함께 되돌려야 한다.

`hj-team`은 Hindsight에 직접 쓰지 않는다. run 회고(`retro.md`)와 SIM ledger(`.hj-team/sim-ledger.jsonl`)는 로컬 파일이고, 세션을 넘는 교훈은 PO 세션 retain으로만 들어간다.

Codex, Claude Code, Antigravity는 `files/workspace/.local/scripts/hindsight-mcp-launcher` (`~/.local/scripts/hindsight-mcp-launcher`)를 통해 Hindsight MCP를 실행한다. 이 런처는 `~/.local/bin/mcp-lazy`가 있으면 180초 유휴 회수·`HINDSIGHT_*` 환경 변수 및 `~/.hindsight/coding-agent.json` 기반 캐시 키로 실행하고, 새 머신이나 롤백 등으로 `mcp-lazy`가 아직 없으면 `node --preserve-symlinks-main`으로 자동 폴백한다. Codex는 위 표의 `config.toml`, Antigravity는 `mcp_config.json`에서 관리한다. 동일하게 `agent-device`(mise `latest/package.json` `--cache-file`), `iphone`, `agent-desktop`도 180초 유휴 회수 `mcp-lazy`로 감싸며(`hj-team`은 이미 대기 ~2 MiB·응답 ~3.7ms의 네이티브 Rust 프론트도어이므로 직결 유지), `agent-device`가 호출 시 별도로 띄우는 백그라운드 데몬(`PPID=1`)은 자체 유휴 TTL(기본 약 5분, `AGENT_DEVICE_DAEMON_IDLE_TIMEOUT_MS`) 뒤 자동 종료된다.

Claude Code의 사용자 범위 MCP는 저장소 밖 `~/.claude.json`에 있어 새 머신에서는 한 번 등록한다.

```sh
claude mcp add --scope user hindsight \
  --env HINDSIGHT_MCP_HARNESS=claude-code -- \
  "$HOME/.local/scripts/hindsight-mcp-launcher"
```

Claude Code를 대상으로 `hindsight-coding-agents install`을 다시 실행하면 `~/.claude.json`의 Hindsight MCP 명령이 덮어써진다. `claude mcp remove --scope user hindsight`로 기존 등록을 지운 뒤 위 명령으로 런처를 복원한다.

`--preserve-symlinks-main`은 빼면 안 된다. 런타임이 store로 가는 symlink라서 이 플래그가 없으면 MCP 서버가 자기를 main 모듈로 인식하지 못하고 출력 없이 종료한다. hook 스크립트와 pi extension은 플래그 없이 동작한다.

클라이언트 버전을 올릴 때는 `homes/workspace/hindsight.nix`의 `version`과 `hash`를 함께 바꾼다. `autoUpdate`는 꺼 두었으므로 클라이언트가 스스로 갱신하지 않는다.

클라이언트에는 패치가 두 개 있다(`homes/workspace/hindsight-pi-custom-turn.patch`, `homes/workspace/hindsight-async-efficiency.patch`).
- `hindsight-pi-custom-turn.patch`: 0.9.1의 pi extension은 `before_agent_start`에서 사용자 prompt만 읽는다. pi-intercom 메시지처럼 custom message로 시작한 턴은 prompt가 없어서 도구 안내와 recall 주입이 모두 빠지고 `diag.jsonl`에 `inject_empty`만 남았다. patch는 그런 턴에서 메시지 본문(`details.bodyText`, 없으면 `content`)을 질의로 쓴다.
- `hindsight-async-efficiency.patch`: `pageRefreshEveryTurns >= 10000`일 때 `SessionStart`·첫 턴의 빈 `listPages()` 왕복을 생략하고, `<hc>`·`[PO Digest]`·`Decision: inbox.*`·단순 확인(`계속`, `ok` 등) 프롬프트는 턴 카운터·재시도 횟수를 소모하지 않고 스킵하며, `pi.js`가 공용 로컬 인덱스(`~/.cache/hindsight-prefetch`)를 인프로세스로 재사용하게 한다. `homes/workspace/hindsight.nix`에는 `injectQueryMaxChars = 300`을 함께 고정했다.

Claude Code·Codex·Antigravity 훅(`SessionStart`, `UserPromptSubmit`/`PreInvocation`, `Stop`)은 상주 메모리 0B의 무의존성 Rust 바이너리(`~/.local/bin/hj-hindsight`, `hj-agent-tools/crates/hj-hindsight`)를 우선 실행하고, 바이너리가 없는 환경에서는 Node 래퍼(`files/workspace/.local/scripts/hindsight-hook-wrapper.mjs`)로 자동 폴백한다.
- **로컬 SQL 뱅크 인덱스 + `.inv.bin` 역색인**: `SessionStart` 시 뱅크당 1회 싱글플라이트 `GET /memories/list`(순수 PostgreSQL 조회, 리랭커 CPU 0ms·GPU 0%)로 `world`+`experience` 기억을 `~/.cache/hindsight-prefetch/banks/`에 동기화하고 사전 토큰화 바이너리 역색인(`.inv.bin`)을 생성한다(권한 `0700`/`0600`, `apiToken` 미기록). Turn 1에서는 한국어 조사 분리·코드 식별자·바이그램 BM25로 프롬프트별 기억을 ~5~11ms에 즉시 주입하고, 로컬 신뢰도가 낮을 때만 백그라운드에서 뱅크당 1건의 시맨틱 `/memories/recall`을 돌려 다음 턴/스텝에 델타만 추가 주입한다.
- **비동기 `Stop` retain**: 훅 본문은 세션 키별 큐(`retain-queue/<bank>/<session>.json`)에 원자적으로 병합 적재하고 ~5~10ms 만에 종료한다. 뱅크당 단일 락을 잡은 detached 워커가 공식 `*-stop-hook.js`를 순차 실행해 100에이전트 동시 종료에도 홈랩 retain 동시성을 뱅크당 1로 제한한다.

버전을 올려 patch가 적용되지 않으면 빌드가 실패한다. upstream이 고쳤으면 patch를 지운다. pi는 extension을 시작할 때 읽으므로 switch 뒤에 pi 세션을 다시 시작해야 반영된다.

`toolGuideExtra`에는 reflect 비용도 적었다. `hindsight_reflect`는 한 번에 입력 약 40,000토큰짜리 유료 LLM 호출이고, budget을 `low`로 낮춰도 줄지 않는다(little-bird-village bank, 같은 질문에서 `low` 39,237 / `high` 33,082 토큰, 2026-11-13). 그래서 `reflectBudget`은 건드리지 않고 호출 횟수를 줄이는 쪽으로 안내한다. `pi`와 `antigravity-cli`(Neon)의 판단 기준 본문은 각 하네스 전용 지침(`files/workspace/.config/pi/APPEND_SYSTEM.md`, `files/workspace/.gemini/AGENTS.md`)에 한 번씩만 둔다: 답이 이번 판단·답변을 바꾸고 주변 파일·주입 기억에 없어 긴 이력 조사나 재작업이 예상될 때만 1회 호출하며, 워커 브리프·단순 수정에서는 생략한다. `pi`는 첫 턴 `<hindsight_pages>`와 `hindsight_search_pages` 설명의 중복 팽창을 막기 위해 `harnesses.pi.toolGuideExtra`를 한 줄 포인터로 축소했고, `antigravity-cli`는 첫 턴 preamble이 없고 `search_pages` 스키마도 읽지 않으므로 별도 `harnesses` override를 두지 않는다(Claude Code·Codex는 기본 `toolGuideExtra` 유지).

## 확인

```sh
curl -s https://hindsight.deopjib.cc/health
tail ~/.hindsight/coding-agents-logs/diag.jsonl
claude mcp get hindsight
codex mcp get hindsight
```

`diag.jsonl`에는 hook마다 `session_start`, `inject_recall`, `retain_ok` 같은 이벤트와 걸린 시간이 남는다.

## 측정 (2026-11-12)

| 항목 | 값 | 조건 |
|---|---|---|
| 서버 기동 | push 후 135초 뒤 `/health` 정상 | 이미지 약 1GB 첫 pull 포함 |
| retain 2건 | 10.3초 | 공개 경로 왕복, LLM 사실 추출 포함 |
| recall API | 1.5–4.0초 | 공개 경로 왕복, 사실 2건 뱅크. 서버 내부 단계 합계는 0.1초 미만 |
| recall API (빈 뱅크) | 1.1–1.4초 | 공개 경로 왕복 |
| 자동 주입 hook | 1.1–1.4초 | `inject_recall` |
| 세션 시작 hook | 1.4–2.3초 | `session_start` |
| 홈랩 임베딩 1건 | 0.22초 | loopback, CPU |
| 홈랩 임베딩 32건 배치 | 4.7초 | loopback, CPU. Mac에서는 같은 GGUF로 0.71초 |
| `hindsight` 컨테이너 메모리 | 1.3GB, 최대 1.7GB | 리랭커 포함 |
| `hindsight-embedding` 메모리 | 1.6GB, 배치 후 2.7GB | 컨텍스트 16,384 토큰 |
| `postgresql` 메모리 | 139MB, 최대 148MB | 앱 DB와 공유 |

홈랩은 RAM 30GB 중 24GB가 남고 swap은 쓰지 않는다. 뱅크가 작아 리랭커가 후보 수십 건을 채점하는 부하와,
사실이 수백 건 쌓인 뱅크에서의 recall 시간은 아직 재지 못했다.

## 실험 목록 (TODO)

기본값으로 두고 나중에 비교해 볼 것들이다. 위에서부터 우선한다.

- [ ] LLM A/B: `deepseek/deepseek-v4.1-flash`와 Spark-X2.6의 사실 추출 품질·비용·지연 비교.
- [ ] 통합 켜기(`HINDSIGHT_API_ENABLE_AUTO_CONSOLIDATION`): observation이 recall 품질에 주는 이득과 CPU·LLM 비용. 과거 CPU 적체 사례는 `docs/solutions/performance-issues/hindsight-auto-consolidation-cpu-backlog.md`.
- [ ] 클라이언트 `codebaseSurvey`, `autoSeed`: 새 저장소에서 초기 뱅크를 채우는 효과와 비용. bank에 플러그인 mission을 쓰게 하려면 `manageBankConfig`도 켜야 한다.
- [ ] 페이지 켜기: 통합이 먼저 필요하다. 켤 때는 `pageRefreshEveryTurns`, `toolGuideExtra`, `pageTriggerType`을 함께 되돌린다.
- [ ] `autoInject: "reflect"`: recall 주입 대비 품질과 프롬프트당 지연.
- [ ] 임베딩 Vulkan 가속: CPU 대비 처리량. 리랭커 사례는 `docs/solutions/performance-issues/hindsight-reranker-vulkan-acceleration-2026-04-19.md`.
- [ ] 임베딩을 Ollama로 서빙: 기존 Ollama와 합쳐 프로세스를 줄일 수 있는지.
