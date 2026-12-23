# Verified CLI & Script Playbook (`_tools.md`)

서브 에이전트는 추측으로 플래그를 탐색하거나 즉석 스크립트를 작성하기 전에 아래 검증된 도구·프로세스를 먼저 따른다.

## 1. 브라우저 QA (`ego-browser`, `input-replay`, `ego-rec`)
- **브라우저 조작**: Playwright를 띄우지 말고 반드시 `ego-browser`를 사용한다. 첫 호출 전에 `ego-browser skill`로 현재 버전 가이드를 확인하고 `ego-browser nodejs`로 실행한다. `p1` 페이지를 재사용하고 작업 종료 시 별도 스크립트로 `await task.finish({ keep: [] })`를 호출한다.
- **휠·트랙패드·터치 제스처 재현**: 임의의 `mouse.wheel` 대신 `input-replay` 스킬의 `scripts/replay.mjs`를 사용해 실측 장치 타이밍으로 재현한다.
- **녹화 기반 회귀 테스트**: `ego-rec` 녹화가 있으면 `ego-rec test <automation.mjs>`로 검증한다.
- **라이브 서버 URL 확인**: 하드코딩이나 포트 추측 대신 `hj-team servers --run <runId>`로 현재 런의 실제 URL을 먼저 조회한다.

## 2. VCS (`jj` vs `git`) & PR (`simple-pr`)
- 저장소 작업 전 `jj root >/dev/null 2>&1`로 `VCS_KIND`를 먼저 판별한다(성공 시 `jj`, 아니면 `git`).
- Bitbucket PR 생성·조회는 브라우저나 Bitbucket API를 직접 치지 말고 `simple-pr` CLI를 사용한다(GitHub는 `gh`).

## 3. 팀 협업 (`hj-team`, `hc`, `hj-team` MCP)
- **무인터럽트 진행 보고(Quiet work 기본)**: 단순 상태·진행 보고는 PTY를 깨우지 않는 `hj-team report "<summary>" --slice <S#> --run <runId>`(또는 MCP `team_report`)를 사용한다. 순수 ACK·감사 메시지는 보내지 않고 차단·속도 향상에 직접 필요한 델타만 전달한다.
- **상태·지표 조회**: `events.jsonl`을 직접 파싱하지 말고 O(1) 보드 `hj-team board <runId> --json`(또는 MCP `team_board`)·`hj-team inbox --run <runId>`·`hj-team meta-audit <runId> --json`·`hj-team meta-sweep --json`(MCP `team_meta_audit`)을 사용한다.
- **공유 자원/파일 예약(충돌 방지)**: 공용 Cargo 빌드·테스트나 파일 편집 전에는 `hj-team lease acquire cargo:workspace --kind resource --ttl 180 --run <runId>`(또는 MCP `team_lease`)로 예약하고 끝나면 `lease release`한다.
- **행동이 필요한 메시지/판정**: `hj-team send <role|parent> "<summary>" --kind <handoff|result|review|blocked|ask>`(또는 MCP `team_send`)를 사용한다. 다른 터미널 출력 확인은 `hc ls` 후 `hc read <addr>`를 사용한다.
- **시스템 개선 원장(SIM ledger)**: 병목·프로세스·검사 개선은 동일 작업 전후 수치를 확인한 뒤 `hj-team meta-ledger add|resolve`로 `keep`/`revert`를 기록해 다음 세션이 재시도나 회귀를 반복하지 않게 한다.

## 4. 기존 프로젝트 메모리 · 시행착오 재사용
- **현재 런 사실·제약·waiver 조회**: `hj-team board <runId> --json`(또는 MCP `team_board`)의 `facts`/`waivers`와 프로젝트 `docs/agent-presets/<preset>/` 오버레이를 먼저 확인한다.
- **장기 메모리(Hindsight)**: 이 환경의 Hindsight는 `no-pages` 모드이므로 `hindsight_list_pages`·`hindsight_search_pages`는 호출하지 않는다. 과거 실패 원인·아키텍처 결정이 필요할 때만 `hindsight_reflect(query)`를 한 번 집중 질의로 호출한다. `hindsight_ingest_document`는 호출하지 않는다. 지속할 결정·교훈은 PO 세션의 retain으로 저장되고, run 회고는 `hj-team meta-retro <runId> --write`로 run 디렉터리에 남긴다.
- 새로 알아낸 작동 명령·주의점은 `hj-team fact add` 또는 최종 `hj-team report`/`send --kind result` 요약에 1줄로 남겨 다음 런이 같은 시행착오를 반복하지 않게 한다.

## 5. 리서치 수집 (`last30`, keyless HTTP API)  확인: 2026-11-27
- **원칙**: 수집 출력은 화면이 아니라 파일로 받는다(`last30 … -o <file>`, `curl -o <file>`, `> <file>`). 화면에는 건수와 소스 상태만 찍는다. 여러 요청은 `&`와 `wait`로 병렬 실행한다(GNU `parallel` 없음).
- **`last30`**: `last30 search "<q>" --days <N> --no-browser --format json --per-source 50 --max-per-source 50 --max-items 300 -o <file>`은 HN·GitHub·Bluesky·YouTube를 HTTP로 긁고 `.sources[]`에 소스별 `status`·`note`를 남긴다(기본 상한은 소스당 6건이라 반드시 올린다). `last30 show <id>... --comments`는 HN 댓글만 HTTP다.
- **브라우저가 필요한 것**: Reddit(`--no-browser`와 직접 `curl` 모두 403), X, Threads, YouTube 자막(`last30 show --transcript`, `last30 transcripts`). 공용 브라우저 충돌 때문에 한 번에 한 세션만 쓴다.
- **공통 호출**: `curl -sL --compressed --max-time 20 -A "research-cli/1.0" -o <file> "<url>"`
- **검증된 keyless 엔드포인트** (2026-11-27 advisor 리뷰에서 200 응답 실측. HN·arXiv·Bluesky·Stack Overflow는 한 번 더 재확인):
  - HN: `https://hn.algolia.com/api/v1/search_by_date?query=<q>&tags=(story,comment)&numericFilters=created_at_i%3E<epoch>&hitsPerPage=100` (`>`는 `%3E`로 인코딩)
  - arXiv: `https://export.arxiv.org/api/query?search_query=<q>&sortBy=submittedDate&sortOrder=descending&max_results=50` (Atom, `xmllint --xpath`)
  - Bluesky: `https://api.bsky.app/xrpc/app.bsky.feed.searchPosts?q=<q>&sort=latest&limit=100`
  - Stack Overflow: `https://api.stackexchange.com/2.3/search/advanced?order=desc&sort=creation&q=<q>&site=stackoverflow&pagesize=50`
  - dev.to: `https://dev.to/api/articles?tag=<tag>&per_page=50&top=30` (태그 단위)
  - npm: `https://registry.npmjs.org/-/v1/search?text=<q>&size=50` / crates.io: `https://crates.io/api/v1/crates?q=<q>&sort=recent-updates&per_page=50` (`User-Agent` 필요)
  - Google News RSS: `https://news.google.com/rss/search?q=<q>%20when:30d&hl=en-US&gl=US&ceid=US:en` (건수가 적다)
  - GitHub: `gh search issues|prs|repos "<q>" --json url,title,createdAt,body`, `gh api`
- **정규화**: 모든 소스를 `{item_id, source, url, published_at, title, text}` 한 줄 JSON으로 맞춘다. HN 예: `jq -c '.hits[]|{item_id:("hn-"+.objectID),source:"hn",url:(.url//("https://news.ycombinator.com/item?id="+.objectID)),published_at:.created_at,title:(.title//.story_title//""),text:(.story_text//.comment_text//"")}'`
- **이 머신에 없는 것**: `yt-dlp`, `htmlq`, `pup`, `duckdb`, `mlr`, `parallel`, `wget`, `trafilatura`. Python은 표준 라이브러리만 있다.
