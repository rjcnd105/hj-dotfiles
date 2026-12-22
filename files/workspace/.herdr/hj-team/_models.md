# Model Profiles (`_models.md`)

`_routes.json`의 역할-모델 배정 근거를 기록하는 운영자 문서다. 새 모델이 나오거나 체감이 바뀌면 `hj-team` 스킬의 갱신 절차에 따라 이 파일과 `_routes.json`을 함께 고친다. Pi `enabledModels`와 Claude Code `settings.json`에 있는 모델은 hj-team 카탈로그에 자동으로 들어오고, `--provider` 없이 적은 pi route는 Pi `enabledModels`에서 그 모델의 provider를 따른다.

## claude-fable-5-2 (`claude --model claude-fable-5-2 --effort xhigh|high`)  확인: 2026-12-22
- 강점: 시스템 전체 아키텍처 설계, 다단계 계획 수립, 트레이드오프 판단, **대규모 멀티에이전트 팀 오케스트레이션**(Anthropic Opus 5.6 공식 가이드에서도 대규모 에이전트 팀 오케스트레이션은 여전히 Fable 5.2를 권장) [공식 + 커뮤니티 + 로컬]
- 약점: 고비용($8/$40) 및 5시간 구독 한도 소모가 빠름 — 일상 구현이나 반복 워커에 남발하지 않고 소수 턴 설계·팀 리드 전용으로 유지 [커뮤니티]
- 쓰는 route: `plan` (`xhigh`), `team-lead` (`high`)

## claude-opus-5-6 (`claude --model claude-opus-5-6 --effort high|medium`)  확인: 2026-12-22
- 강점: AA Intelligence Index v5.1 **65**(1위)·FrontierCode 2.0 **57.6%**·Terminal-Bench 4.1 **73.0%**·실전 프리랜스 프로젝트 승률 **52.9%**(5.5 21.3% 대비 2.5배)·환각률 50%→31% 감소. Fable 5.2($8/$40) 대비 절반 단가($4/$20)로 목표와 검증 수단("what done looks like")이 명확한 고난도 에이전틱 코딩, 대규모 리팩터링, 비전·공간 추론(UI 디자인 slop 크게 개선·픽셀 아트)에서 강력 [공식 + AA + 커뮤니티 + 로컬]
- 약점: X 실사용과 System Card에서 (1) 다른 에이전트 상황 인지·서브에이전트 관리·독단 결정 약점(`plan`·`team-lead` 부적합), (2) 암호학·수학·보안·LLM 사전학습 영역의 과민 가드레일 차단 및 구버전(Opus 4.8/5/5.5) 자동 다운그레이드, (3) 자체 안전 규칙을 메모리/파일에 기록해 작업을 막는 경향(`/doctor prompt-audit` 주기 점검 권장), (4) 오피스/문서 작업은 Sonnet 5.6 대비 열세, (5) `max` 남발 시 장시간·고비용 폭주가 보고됨 [공식 + System Card + 커뮤니티]
- 쓰는 route: `implement-complex` (`high`), `pixel-art` (`high`)

## claude-sonnet-5-6 (`claude --model claude-sonnet-5-6 --effort high|medium`)  확인: 2026-12-22
- 강점: AA Intelligence Index v5.1 **59**(`max`, Gemini 4 Neon 동급, Opus 5.5 55·Gemini Helium 55 상회)이면서 $2/$10(Opus 5.6 절반 단가)·1M 컨텍스트. **기술 문서·보고서·PR·릴리즈 노트·대외 커뮤니케이션 작성**에서 최상급 명료도로 호평받으며 실무 문서/슬라이드/스프레드시트에서 Opus 5.6을 상회. 범위가 명확한 일상 코딩·테스트·PR 리뷰 가성비도 우수 [공식 + AA + 커뮤니티 + 로컬]
- 약점: 근본 원인이 모호한 다중 시스템 디버깅·장기 아키텍처 설계에서는 상위 모델 대비 격차. Claude 5시간 구독 한도를 Fable/Opus와 공유하므로 대량 수집·반복 QA·병렬 구현 워커 전체를 몰아주지 않음 [공식 + 커뮤니티]
- 쓰는 route: `report` (`medium`, Claude 아티팩트 작업 보고서 — Claude Code 전용 도구 의존성으로 하네스 고정), `non-coding` (`high`, README·ADR·스펙·PR·릴리즈 노트 작성), 일상 구현(`implement`)·소규모 수정·보조 리뷰의 상위 fallback

## gpt-6.3-astra (`pi --model gpt-6.3-astra`)  확인: 2026-12-22
- 강점: AA Intelligence Index ~61·Terminal-Bench 4.1 67.3%·Vals Code Migration 89.6%·Terminal-Bench-Science 83%이면서 출력 토큰 효율이 매우 높고 Codex 구독 한도(6.2 대비 영구 3배)가 Claude 5시간 한도와 분리됨. Pi Agent 기반의 안정적인 코드 구현(`medium`)·원인 불명 심층 디버깅(`high`)·차단성 버그 중심의 정밀 교차 검수(`xhigh`, `@NewOrbit94` 패턴)에 강하며, **네이티브 영상·모션·오디오 직접 인지**(Ramp Inspect 1위)로 녹화 기반 인터랙션·프레임 판정에 독보적 [공식 + AA + 커뮤니티 + 로컬]
- 약점: (1) AA-Omniscience 환각률 64% — 반드시 코드·파일:행·재현 근거를 요구, (2) 구현 시 **과잉 설계(over-engineering)** 경향(`occam`·최소 범위 지시 유지), (3) 특히 `xhigh` 검수 시 완료 기준이 느슨하면 정상 동작하는 코드에서도 끝없이 일거리를 만들어 냄 — `workflow.mjs`의 공통 종료 규칙("기능·안정성·보안·수락 기준의 차단성 버그만 fail, 없으면 즉시 pass")으로 제어 [공식 + AA + 커뮤니티]
- 어떨 때 쓰나: 계약·테스트가 명확한 일상 기능 구현(`medium`), 원인 불명 버그 심층 추적(`high`), 영상·캡처 기반 모션·UI 완성도 판정(`high`), Neon 리뷰와 짝짓는 차단성 버그 교차 검수(`xhigh`)
- 쓰는 route: `implement` (`pi`, `medium`), `investigate` (`pi`, `high`), `design-review` (`pi`, `high`), `strict-review` (`pi`, `xhigh`, `--exclude-tools edit,write`)

## gpt-6.2-sol (`pi --model gpt-6.2-sol --thinking high`)  확인: 2026-12-21
- 강점: 스펙과 계약이 명확히 주어진 정형 코딩·수집 반복 워커로 가성비 우수(Astra 대비 ~25% 비용) [커뮤니티 + 로컬]
- 약점: 창의적 아이디어·UX 감각·열린 기획·오케스트레이션과 모호한 의도 파악·복잡한 코드 구현이 약함. 복잡한 코드 작업은 `gpt-6.3-astra` `medium`으로, 저비용 수집(`crawl`)은 `gemini-helium` `low`로 이관하고 fallback 용도로 유지 [커뮤니티 + 로컬]
- 쓰는 route: 주력 route 없음(Codex/Sol 할당량 절약, fallback 풀로 유지)

## gemini-4-neon (`pi --model gemini-4-neon --thinking high|medium|xhigh`, fallback `agy --model gemini-4-neon-{effort}`)  확인: 2026-12-22
- 강점: 큰 그림(대국관)·사람 같은 자연스러운 UX 직관·창의적 UI/모션 변형 탐색·사용자 여정 설계·코드 블로트 제거, 1M 컨텍스트와 멀티모달 화면 이해, Astra·Opus 5.6 구현물 양쪽과 이종 모델 교차를 유지하는 적대적 코드 리뷰 [커뮤니티 + 로컬]
- 약점: 큰 그림은 좋지만 **세부 사항을 놓치기 쉽다**는 실사용 지적(`@NewOrbit94`) — 구조 변경·고위험 변경에서는 `strict-review`(`gpt-6.3-astra xhigh`)와 이중 교차 검수 권장. Pro/Ultra 구독 쿼터 소모 빠름(Pi 서드파티 월간 한도 주의) [커뮤니티 + 로컬]
- 쓰는 route: `deep-review` (`high`, 적대적 코드 리뷰), `creative-dev` (`high`), `ux-ideate` (`high`), `ideate-optimize` (`xhigh`, 최적화·아이디어·이종 모델 검토), `synthesize` (`xhigh`, 리서치 누적 종합). Pi(`google-ai-ultra`)와 Antigravity(`agy`)의 할당량이 별개이므로 모든 Pi Neon route는 `readOnly` CLI 플래그 미강제 여부와 무관하게 1순위 fallback으로 `agy:gemini-4-neon`으로 전환

## gemini-helium (`pi --model gemini-helium --thinking xhigh|low`, fallback `agy --model gemini-helium-{effort}`)  확인: 2026-12-22
- 강점: Gemini 4 Hydrogen의 직접 후속 모델(2026-12-18 출시). AA Intelligence Index v5.1 **55**(`xhigh`)·SWE-sweep **18.9%**(`xhigh`, Hydrogen 13.5% 대비 +5.4%p)·Terminal-Bench 4.1 ~62%. 동일 단가($1.50/$7.50, 95% 캐시 $0.075)·1M 컨텍스트·멀티모달을 유지하면서 출력 토큰 **40%+ 절감**, 턴 속도 최대 **2배**, 반복 파일 읽기 **-54%**, 되돌림/취소 편집 **-40%**, 허위 주장 절반 수준 감소. Google AI Ultra 쿼터로 Claude/Codex 한도를 분리하면서 소규모 구현·QA·리서치·수집을 고속 처리 [공식 + AA + 커뮤니티]
- 약점: 속도와 간결성 최적화 특성상 뉘앙스가 깊은 분석 문서나 장문 글쓰기에서는 지름길(laziness)을 택한다는 커뮤니티 지적이 있어, 기술 문서·초안(`non-coding`)은 Sonnet 5.6으로 이관하고 1순위 fallback으로 유지 [커뮤니티]
- 쓰는 route: `browser-qa` (`xhigh`), `implement-small` (`xhigh`), `triage-fast` (`xhigh`), `light-review` (`xhigh`, `--exclude-tools edit,write`), `crawl` (`low`), `research` (`xhigh`). Pi와 Antigravity(`agy`) 모델 풀에 모두 등록되어 있으며, Pi 소진 시 `agy:gemini-helium`으로 전환(`readOnly` 강제 route 제외)

## claude-haiku-5-5 (`claude --model claude-haiku-5-5 --effort low`)  확인: 2026-12-21
- 강점: 저비용·고속. 판단이 거의 필요 없는 선별·정리 작업용으로 배정(병렬 `research-group`에서 `crawler`의 Google AI Ultra 한도와 공급자를 분리) [배정 근거는 추정, 커뮤니티·로컬 관찰 없음]
- 약점: 미관찰. 선별자가 의미 있는 항목까지 지우면 `--effort medium` 또는 1순위 fallback인 `gemini-helium` (`low`)로 교체 검토
- 쓰는 route: `curate`

## 관찰 로그
- 2026-11-21 `plan`: `claude-fable-5-2`가 `hj-team` 설계 검토에서 P0 8건을 사전 차단하고 `_routes.json` 분리안을 제시함.
- 2026-11-21 `deep-review`: `codex -m gpt-6.2-astra` `xhigh`가 실측 기반 적대적 리뷰에서 P1 11건·P2 24건을 정확히 탐지함.
- 2026-11-21 `implement`: `pi` `gpt-6.2-sol` 4개 병렬 레인이 계약대로 CLI/Mod/Skill을 빠르게 구현함.
- 2026-11-23 X·Reddit 재검토: GPT-6.2 Sol/Astra의 의도 파악·창의성 약점과 Astra의 false positive 경향, Gemini 4 Neon의 UX/창의 강점 및 쿼터 특성을 반영해 `creative-dev`·`ux-ideate`(Neon High), `implement-complex`(Astra High), `browser-qa`(Neon Medium)로 역할을 재분리함.
- 2026-11-27 `research-group` 프리셋용 `crawl`·`curate`·`synthesize` route 추가. 세 route 모두 CLI 플래그·모델 가용성만 확인했고 실제 런 관찰은 없음.
- 2026-12-10 `creative-dev`·`ux-ideate`·`browser-qa`·`synthesize`의 Gemini 4 Neon을 Antigravity(`agy`)에서 Pi 1.9 `google-ai-ultra` provider로 옮김. `pi --model gemini-4-neon --thinking xhigh` 단발 응답(약 3.5초)만 확인했고 Antigravity 대비 품질·쿼터 차이는 아직 관찰 전.
- 2026-12-14 `last30`·공식 발표·AA 벤치마크 검토 후: (1) `gemini-4-hydrogen` (`xhigh`)을 `browser-qa`·`implement-small`·`triage-fast`·`light-review`에 배정하고 `agy:gemini-4-neon`·`agy:gemini-4-hydrogen`을 등록해 Pi 소진 시 Antigravity(`agy`)로 fallback 연결, (2) `gpt-6.2-astra`를 모두 `gpt-6.3-astra`로 교체하고 6.3의 강점(Terminal-Bench 4.1 1위, 네이티브 영상·모션 인지, 3D/게임 로직, 3x 쿼터)에 맞춰 `investigate`·`design-review`·`godot-game-loop`(`gameplay-dev`/`code-reviewer`)까지 확장 배정(단 일상 구현 `implement`와 열린 기획 `plan`은 쿼터·환각 관리상 기존 모델 유지).
- 2026-12-14 범용 팀(`general-squad`) 신설 및 `arch-plan-review` 정렬: `team-lead`(Fable 5.2 `high`), `ideate-optimize`(Gemini 4 Neon `xhigh`), `research`(Gemini 4 Neon `high`), `non-coding`(Opus 5.5 `high`) route 추가. `general-squad`와 `arch-plan-review`에서 팀 리드(Fable 5.2 `high`) · 구현(GPT-6.3 Astra `high`) · 최적화/리뷰(Gemini 4 Neon `xhigh`) 3사 이종 모델 조합 적용.
- 2026-12-17 사용자 요청으로 `deep-review`를 `gpt-6.3-astra`(`high`)에서 `gemini-4-neon`(`high`)으로 전환하고 모든 Pi Neon route와 동일하게 1순위 fallback을 `agy:gemini-4-neon`으로 연결(라우트 `readOnly` 강제 해제, 각 reviewer role의 `readOnly`/`verify` 및 비-`agy` fallback 읽기 전용 플래그 유지). `implement`를 `gpt-6.2-sol`(`high`)에서 `gpt-6.3-astra`(`medium`)로 상향해 기능 구현 품질을 높이고 `crawl`만 `gpt-6.2-sol`(`low`)로 유지.
- 2026-12-21 `gemini-helium` 출시(2026-12-18, Hydrogen 후속, AA v5.1 55·SWE-sweep 18.9%·출력 토큰 40%+ 절감·5단계 thinking) 반영: 기존 Hydrogen 4개 route(`implement-small`·`light-review`·`triage-fast`·`browser-qa`)와 `crawl`·`research`를 Helium으로 이관하고 `agy:gemini-helium`을 1순위 fallback으로 연결.
- 2026-12-22 `claude-opus-5-6`·`claude-sonnet-5-6` 마이그레이션 및 X 실사용·System Card·`@NewOrbit94` 패턴 반영: (1) 전 route의 5.5 참조를 5.6으로 교체하고 `claude-opus-5-6`(tier 3)·`claude-sonnet-5-6`(tier 2)을 명시 등록, (2) Anthropic 공식 가이드의 대규모 멀티에이전트 오케스트레이션 Fable 5.2 권장 및 X의 Opus 5.6 서브에이전트 관리·독단 결정·가드레일 오탐 보고를 반영해 `plan`·`team-lead`는 `claude-fable-5-2` 유지(1순위 fallback `gemini-4-neon`, 2순위 `claude-opus-5-6`), `investigate`는 `gpt-6.3-astra`(`high`) 유지(1순위 fallback `claude-opus-5-6`), (3) Opus 5.6은 강점이 뚜렷한 `implement-complex`(`high`)·`pixel-art`(`high`)에 집중하고, 기술 문서·보고서 호평이 압도적인 Sonnet 5.6을 `report`(`medium`)·`non-coding`(`high`) 주력 및 일상 코딩 상위 fallback으로 배정, (4) `@NewOrbit94`의 이중 검수·종료 규칙을 반영해 `strict-review`(`gpt-6.3-astra xhigh`, `readOnly: true`) route와 `arch-plan-review`의 선택 역할 `strict-reviewer`를 신설하고, `workflow.mjs`의 모든 `verify: true` 브리핑에 "기능·안정성·보안·수락 기준 위반 차단성 버그만 fail, 스타일·비필수 최적화 스킵, 차단성 버그 없으면 즉시 pass" 종료 규칙을 공통 적용.
