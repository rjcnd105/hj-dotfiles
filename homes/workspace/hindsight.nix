# Hindsight 코딩 에이전트 클라이언트 (Claude Code, Codex, pi, Antigravity 공용).
# 서버는 systems/homelab/hindsight.nix. 네 에이전트가 같은 런타임과 설정 파일을 읽는다.
# 에이전트별 hook·MCP·extension 등록은 files/workspace 아래 각 설정 파일에 있고,
# 모두 ~/.hindsight/coding-agents/dist/* 를 가리킨다. 절차는 docs/guides/hindsight.md.
{ config, pkgs, ... }:
let
  version = "0.9.1";
  # npm tarball에 번들된 dist만 쓴다(의존성 없음). 버전을 올릴 때 hash도 같이 바꾼다.
  # pi extension은 사용자 prompt만 읽어서 intercom 등 custom message로 시작한 턴에는
  # 주입이 비어 있었다. patch는 그 턴의 본문을 대신 읽게 한다. 버전을 올려 patch가
  # 적용되지 않으면 upstream이 고쳤는지 확인하고 patch를 지우거나 다시 만든다.
  client = pkgs.applyPatches {
    name = "hindsight-coding-agents-${version}";
    src = pkgs.fetchzip {
      url = "https://registry.npmjs.org/@vectorize-io/hindsight-coding-agents/-/hindsight-coding-agents-${version}.tgz";
      hash = "sha256-jW5XsWAiIcUckEw0PVrs1ESEDOENQjjLCklM9L5PyRE=";
    };
    patches = [
      ./hindsight-pi-custom-turn.patch
      ./hindsight-async-efficiency.patch
    ];
  };
in
{
  # 런타임은 store에 고정한다. autoUpdate가 꺼져 있으면 클라이언트는 이 디렉터리에 쓰지 않는다.
  home.file = {
    ".hindsight/coding-agents".source = client;
    # 버전 독립 스킬 별칭: out-of-store 심링크(.agents/skills, .claude/skills)가
    # 패키지 내부 디렉터리 구조 변경이나 롤백 경계에 흔들리지 않도록 이 경로만 가리킨다.
    ".hindsight/skill".source = "${client}/skill/hindsight-coding-agent";
    # Antigravity 전역 스킬 디렉터리(~/.gemini/config/skills)에는 외부 링크(ego-browser 등)가
    # 공존하므로 디렉터리 전체가 아니라 hindsight-coding-agent만 링크한다.
    ".gemini/config/skills/hindsight-coding-agent".source = "${client}/skill/hindsight-coding-agent";
  };

  sops.secrets.HINDSIGHT_API_KEY.mode = "600";

  sops.templates."hindsight-coding-agent.json" = {
    path = "${config.home.homeDirectory}/.hindsight/coding-agent.json";
    mode = "600";
    content = builtins.toJSON {
      serverMode = "self-hosted";
      apiUrl = "https://hindsight.deopjib.cc";
      apiToken = config.sops.placeholder.HINDSIGHT_API_KEY;
      autoUpdate = false;
      # 동적 이름(`coding-agent::<저장소>`)으로 두면 갈라지는 프로젝트만 고정한다.
      # 별도 clone과 하위 디렉터리를 한 bank로 모으고, mise env와 달리 하네스가 env를
      # 물려받지 못해도 적용된다.
      mapPathToBank = {
        "${config.home.homeDirectory}/work/gm/gentle-renewal" = "gentle-renewal";
        "${config.home.homeDirectory}/work/gm/gentle-renewal-2" = "gentle-renewal";
        "${config.home.homeDirectory}/study_ex/my-backend/deopjib" = "deopjib";
        # 이미 185건이 축적된 기존 뱅크(`coding-agent::hj-agent-tools`)에 고정해
        # 뱅크 분열 없이 모든 서브디렉터리·복제본을 동일 뱅크로 유지한다.
        "${config.home.homeDirectory}/study/hj-agent-tools" = "coding-agent::hj-agent-tools";
        # 동적 이름과 같은 기존 뱅크에 고정한다(usage.jsonl 4,120턴이 이 id로 쌓여 있다).
        "${config.home.homeDirectory}/study-g/little-bird-village" = "coding-agent::little-bird-village";
      };
      # Codex 앱의 프로젝트 없는 대화와 자동화는 `~/Documents/Codex/<날짜>/<이름>`에서 떠서
      # 이름마다 bank를 만든다. hj-team worktree와 /tmp·/var/folders 테스트 디렉터리도
      # 불필요한 임시 bank를 만들지 않도록 기억을 끈다.
      paths = {
        "${config.home.homeDirectory}/Documents/Codex".disabled = true;
        "${config.home.homeDirectory}/.local/state/hj-team/runs".disabled = true;
        "/tmp".disabled = true;
        "/private/tmp".disabled = true;
        "/var/folders".disabled = true;
        "/private/var/folders".disabled = true;
      };
      # 최소 구성: 세션 첫 프롬프트에 recall 결과를 한 번 주입하고, LLM을 쓰는 부가 기능은 끈다.
      autoInject = "recall";
      # 대형 뱅크(little-bird-village 4.0~5.8s)와 중형 뱅크(hj-agent-tools 2.3~2.8s) 실측을 모두 커버한다.
      injectTimeoutMs = 7000;
      # 긴 로그·코드 붙여넣기 프롬프트가 리랭커 후보 채점을 6초+까지 끌어올리는 것을 방지한다.
      injectQueryMaxChars = 300;
      # 야간 배치 통합으로 observation도 생성되지만, 라이브 A/B 실측상 world+experience가
      # 동일 Top-1 결과를 2.4s(vs observation 3.6~4.1s)에 반환하고 당일 기억 지연도 없다.
      recallOptions = {
        types = [
          "world"
          "experience"
        ];
        budget = "low";
        max_tokens = 1000;
      };
      autoSeed = false;
      codebaseSurvey = false;
      pageTriggerType = "manual";
      # 기억 정책은 서버 기본값 한 곳에 둔다. 클라이언트가 bank에 자기 mission과 strategy를 쓰지 못하게 한다.
      manageBankConfig = false;
      # 페이지를 쓰지 않으므로 턴마다 하던 페이지 조회와 도구 안내 재주입을 사실상 끈다.
      # 0은 클라이언트가 기본값 1로 되돌리므로 큰 값을 준다(조회는 세션당 한 번만 남는다).
      pageRefreshEveryTurns = 100000;
      # 세션 시작 안내문은 끌 수 없고 페이지 검색부터 하라고 시킨다. 한 줄을 덧붙여 바로잡는다.
      toolGuideExtra = "- This bank keeps no pages: skip hindsight_search_pages, hindsight_list_pages and hindsight_capture_initiative. When a past failure, fix, decision or user feedback would help, call hindsight_reflect(query). Each call is a paid LLM request of about 40,000 input tokens, so read the memories injected at session start first and ask one focused question per topic instead of re-confirming what you already have.";
      # pi는 APPEND_SYSTEM.md에 판단 기준 본문을 한 번만 두고, 여기서는 첫 턴 preamble과
      # search_pages 도구 설명에 중복 팽창이 생기지 않도록 페이지 금지·참조 한 줄만 남긴다.
      # Antigravity(Neon)는 첫 턴 preamble이 없고 search_pages 스키마도 읽지 않으므로
      # files/workspace/.gemini/AGENTS.md가 단일 기준이며 별도 override를 두지 않는다.
      # Claude Code·Codex는 위 공통 toolGuideExtra를 그대로 유지한다.
      harnesses.pi.toolGuideExtra = "- No pages in this bank: skip page/initiative tools and follow the Hindsight rule in Pi notes.";
    };
  };
}
