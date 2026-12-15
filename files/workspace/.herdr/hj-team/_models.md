# Model Profiles (`_models.md`)

`_routes.json`의 역할-모델 배정 근거를 기록하는 운영자 문서다. 새 모델이 나오거나 체감이 바뀌면 `hc-team` 스킬의 갱신 절차에 따라 이 파일과 `_routes.json`을 함께 고친다. Pi `enabledModels`와 Claude Code `settings.json`에 있는 모델은 hc-team 카탈로그에 자동으로 들어오고, `--provider` 없이 적은 pi route는 Pi `enabledModels`에서 그 모델의 provider를 따른다.

## claude-fable-5-2 (`claude --model claude-fable-5-2 --effort xhigh|high`)  확인: 2026-11-23
- 강점: 시스템 전체 아키텍처 설계, 다단계 계획 수립, 트레이드오프 판단, 모션·UI 완성도 판정 [커뮤니티 + 로컬]
- 약점: 고비용 및 5시간 구독 한도 소모가 매우 빠름 — 일상 구현이나 반복 작업에 남발 금지 [커뮤니티]
- 쓰는 route: `plan` (`xhigh`), `team-lead` (`high`)

## claude-opus-5-5 (`claude --model claude-opus-5-5 --effort high`)  확인: 2026-11-23
- 강점: 터미널 중심 다중 턴 상태 추적, 안정적인 다중 파일 원인 분석·리팩터링, 픽셀 아트 제작(Fable 대비 절반 단가) [커뮤니티 + 로컬]
- 약점: 단순 정형 구현 워커로는 GPT-6.2 Sol 대비 비용 부담 [커뮤니티]
- 쓰는 route: `pixel-art`, `non-coding` (`high`, 문서·기획·릴리즈 노트·커뮤니케이션 등 비코딩 작업), `report` (`medium`, Claude 아티팩트 작업 보고서)

## gpt-6.3-astra (`pi --model gpt-6.3-astra`)  확인: 2026-12-17
- 강점: AA Intelligence Index 64(Fable 5.2의 65와 1점 차)·Terminal-Bench 4.1 1위·Vals Code Migration 89.6%·Terminal-Bench-Science 83% 1위이면서 Fable 대비 작업당 비용 ~4배 저렴(출력 토큰 ~6배 절감)하고 구독 사용량이 6.2 대비 영구 3배 확대됨. 3D/게임 로직·다중 파일 아키텍처·복잡한 리팩터링·기능 구현·자율 디버깅에 강하며, **네이티브 영상·모션·오디오 직접 인지**(Ramp Inspect 1위)로 녹화 기반 인터랙션·프레임 판정까지 강함 [공식 + AA + 커뮤니티 + 로컬]
- 약점: AA-Omniscience 환각률 64%(+5%p 악화, 모를 때 기권보다 과신 추측 경향) — 반드시 코드·파일:행·재현 근거를 요구해야 함. 완료 기준("done")이 모호하면 중단 경고를 무시하고 끝까지 밀어붙여 쿼터를 태우며, 272K 컨텍스트 초과 시 2배 과금 + ChatGPT/Codex 공유 한도이므로 열린 기획·1M 리서치 종합에는 몰아주지 않음 [공식 + AA + 커뮤니티]
- 어떨 때 쓰나: 완료 기준·계약·테스트가 명확한 기능 구현(`medium`)·고난도 구현/마이그레이션/게임플레이(`high`), 원인 불명 버그의 심층 추적, 영상·캡처 기반 모션·UI 완성도 판정
- 쓰는 route: `implement` (`pi`, `medium`), `implement-complex` (`pi`, `high`), `investigate` (`pi`, `high`), `design-review` (`pi`, `high`)

## gpt-6.2-sol (`pi --model gpt-6.2-sol --thinking high`)  확인: 2026-12-17
- 강점: 스펙과 계약이 명확히 주어진 정형 코딩·수집 반복 워커로 가성비 우수(Astra 대비 ~25% 비용) [커뮤니티 + 로컬]
- 약점: 창의적 아이디어·UX 감각·열린 기획·오케스트레이션과 모호한 의도 파악·복잡한 코드 구현이 약함. 복잡한 코드 작업은 `gpt-6.3-astra` `medium`으로 이관하고 저비용 수집 및 fallback 용도로 유지 [커뮤니티 + 로컬]
- 쓰는 route: `crawl` (`--thinking low`, 수집 명령 반복 실행용 — 속도 우선 배정이며 수집 품질은 아직 관찰 전) [로컬 가용성만 확인]

## gemini-4-neon (`pi --model gemini-4-neon --thinking high|medium|xhigh`, fallback `agy --model gemini-4-neon-{effort}`)  확인: 2026-12-17
- 강점: 사람 같은 자연스러운 UX 직관·창의적 UI/모션 변형 탐색·사용자 여정 설계·코드 블로트 제거, 1M 컨텍스트와 멀티모달 화면 이해(`Neon high`가 `Opus 5.5 high` 상회 평가 다수), Astra 구현물과의 이종 모델 적대적 코드 리뷰 교차 [커뮤니티 + 로컬]
- 약점: Pro/Ultra 구독 쿼터 소모가 빠름(Pi 서드파티 월간 한도 주의), 규칙 기반 단순 실행 워커로 쓰면 과신·날림(shortcuts) 불만 보고 [커뮤니티 + 로컬]
- 쓰는 route: `deep-review` (`high`, 적대적 코드 리뷰), `creative-dev` (`high`), `ux-ideate` (`high`), `research` (`high`, 기술·문서·외부 사례 조사), `ideate-optimize` (`xhigh`, 최적화·아이디어·이종 모델 검토), `synthesize` (`xhigh`, 리서치 누적 종합). Pi(`google-ai-ultra`)와 Antigravity(`agy`)의 할당량이 별개이므로 모든 Pi Neon route는 `readOnly` CLI 플래그 미강제 여부와 무관하게 1순위 fallback으로 `agy:gemini-4-neon`으로 전환

## gemini-4-hydrogen (`pi --model gemini-4-hydrogen --thinking xhigh`, fallback `agy --model gemini-4-hydrogen-xhigh`)  확인: 2026-12-14
- 강점: Gemini 4 Carbon 파생 일상 코딩·에이전틱 실행 워커/검증기. 외과적 최소 수정(`SWE-sweep` 강점), 병렬 파일 읽기·검색 배칭(2~2.8배 빠름), 1M 컨텍스트 멀티모달 검증(MKA 53.4%), 규칙·포맷 준수 및 3.8 Flash 대비 2.5배 속도 [공식 + 커뮤니티 + 로컬]
- 약점: 열린 설계·아키텍처(`/plan`) 및 미묘한 원인 불명 버그 추적에는 부적합. `low` thinking으로 낮추면 지능 급락(AA 51 → 27)하므로 `high` 이상 고정 권장. 무인 초경량 배치(`crawl`/`curate`)에는 단가($1.50/$7.50) 대비 과스펙 [공식 + 커뮤니티]
- 쓰는 route: `browser-qa` (`xhigh`), `implement-small` (`xhigh`), `triage-fast` (`xhigh`), `light-review` (`xhigh`, `--exclude-tools edit,write`). Pi와 Antigravity(`agy`) 모델 풀에 모두 등록되어 있으며, Pi 소진 시 `agy:gemini-4-hydrogen` (`xhigh`)으로 전환(`readOnly` 강제 route 제외)

## claude-haiku-5-5 (`claude --model claude-haiku-5-5 --effort low`)  확인: 2026-11-27
- 강점: 저비용·고속. 판단이 거의 필요 없는 선별·정리 작업용으로 배정 [배정 근거는 추정, 커뮤니티·로컬 관찰 없음]
- 약점: 미관찰. 선별자가 의미 있는 항목까지 지우면 `--effort medium` 또는 `crawl`과 같은 Sol로 교체 검토
- 쓰는 route: `curate`

## 관찰 로그
- 2026-11-21 `plan`: `claude-fable-5-2`가 `hc-team` 설계 검토에서 P0 8건을 사전 차단하고 `_routes.json` 분리안을 제시함.
- 2026-11-21 `deep-review`: `codex -m gpt-6.2-astra` `xhigh`가 실측 기반 적대적 리뷰에서 P1 11건·P2 24건을 정확히 탐지함.
- 2026-11-21 `implement`: `pi` `gpt-6.2-sol` 4개 병렬 레인이 계약대로 CLI/Mod/Skill을 빠르게 구현함.
- 2026-11-23 X·Reddit 재검토: GPT-6.2 Sol/Astra의 의도 파악·창의성 약점과 Astra의 false positive 경향, Gemini 4 Neon의 UX/창의 강점 및 쿼터 특성을 반영해 `creative-dev`·`ux-ideate`(Neon High), `implement-complex`(Astra High), `browser-qa`(Neon Medium)로 역할을 재분리함.
- 2026-11-27 `research-group` 프리셋용 `crawl`·`curate`·`synthesize` route 추가. 세 route 모두 CLI 플래그·모델 가용성만 확인했고 실제 런 관찰은 없음.
- 2026-12-10 `creative-dev`·`ux-ideate`·`browser-qa`·`synthesize`의 Gemini 4 Neon을 Antigravity(`agy`)에서 Pi 1.9 `google-ai-ultra` provider로 옮김. `pi --model gemini-4-neon --thinking xhigh` 단발 응답(약 3.5초)만 확인했고 Antigravity 대비 품질·쿼터 차이는 아직 관찰 전.
- 2026-12-14 `last30`·공식 발표·AA 벤치마크 검토 후: (1) `gemini-4-hydrogen` (`xhigh`)을 `browser-qa`·`implement-small`·`triage-fast`·`light-review`에 배정하고 `agy:gemini-4-neon`·`agy:gemini-4-hydrogen`을 등록해 Pi 소진 시 Antigravity(`agy`)로 fallback 연결, (2) `gpt-6.2-astra`를 모두 `gpt-6.3-astra`로 교체하고 6.3의 강점(Terminal-Bench 4.1 1위, 네이티브 영상·모션 인지, 3D/게임 로직, 3x 쿼터)에 맞춰 `investigate`·`design-review`·`godot-game-loop`(`gameplay-dev`/`code-reviewer`)까지 확장 배정(단 일상 구현 `implement`와 열린 기획 `plan`은 쿼터·환각 관리상 기존 모델 유지).
- 2026-12-14 범용 팀(`general-squad`) 신설 및 `arch-plan-review` 정렬: `team-lead`(Fable 5.2 `high`), `ideate-optimize`(Gemini 4 Neon `xhigh`), `research`(Gemini 4 Neon `high`), `non-coding`(Opus 5.5 `high`) route 추가. `general-squad`와 `arch-plan-review`에서 팀 리드(Fable 5.2 `high`) · 구현(GPT-6.3 Astra `high`) · 최적화/리뷰(Gemini 4 Neon `xhigh`) 3사 이종 모델 조합 적용.
- 2026-12-17 사용자 요청으로 `deep-review`를 `gpt-6.3-astra`(`high`)에서 `gemini-4-neon`(`high`)으로 전환하고 모든 Pi Neon route와 동일하게 1순위 fallback을 `agy:gemini-4-neon`으로 연결(라우트 `readOnly` 강제 해제, 각 reviewer role의 `readOnly`/`verify` 및 비-`agy` fallback 읽기 전용 플래그 유지). `implement`를 `gpt-6.2-sol`(`high`)에서 `gpt-6.3-astra`(`medium`)로 상향해 기능 구현 품질을 높이고 `crawl`만 `gpt-6.2-sol`(`low`)로 유지.
