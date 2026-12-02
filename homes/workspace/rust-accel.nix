# Rust 워크스페이스 빌드/테스트 가속 도구.
# - sccache: worktree·브랜치 간 의존 크레이트 컴파일 아티팩트를 공유 캐시(~/.cache/sccache)로 재사용.
# - cargo-nextest: 프로세스 격리 병렬 테스트 러너로 대규모 workspace 테스트 대기 시간을 단축.
# - llvmPackages.lld: 선택적 고속 링커(macOS 기본 ld_prime은 Metal/AppKit/codesign 호환성 때문에 전역 기본값으로 유지).
{
  config,
  lib,
  pkgs,
  ...
}:
{
  home.packages = [
    pkgs.sccache
    pkgs.cargo-nextest
    pkgs.llvmPackages.lld
  ];

  # non-login 서브셸(`hc run`, IDE, 에이전트)에서도 동일한 캐시 경로와 상한으로 sccache가
  # 기동되도록 `[build]`와 `[env]`를 `~/.cargo/config.toml` 한 곳에 둔다.
  # 필요 시 환경변수 `RUSTC_WRAPPER=""`로 일시 우회할 수 있다.
  home.file.".cargo/config.toml".text = ''
    [build]
    rustc-wrapper = "${lib.getExe pkgs.sccache}"

    [env]
    SCCACHE_DIR = "${config.home.homeDirectory}/.cache/sccache"
    SCCACHE_CACHE_SIZE = "20G"
    SCCACHE_IDLE_TIMEOUT = "1800"
  '';
}
