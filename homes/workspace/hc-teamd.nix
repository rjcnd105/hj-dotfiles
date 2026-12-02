# hc-teamd: 초경량 Rust kqueue + 동적 libsqlite3 로컬 UDS 브로커 데몬.
# 바이너리는 hj-agent-tools의 `just hc-team`으로 ~/.local/bin/hc-teamd에 설치한다.
# macOS 재부팅 시 launchd가 자동 기동하며, Herdr 앱 재시작 시 `hc events --json` 파이프를
# 지수 백오프(0.5s~30s)로 자동 재연결한다.
# 참고: 첫 `just darwin-switch`로 수동 plist를 Home Manager로 인계할 때는
# 사전에 `launchctl bootout gui/$(id -u)/com.hj.hc-teamd && rm -f ~/Library/LaunchAgents/com.hj.hc-teamd.plist`
# 로 정리한 뒤 전환하면 복구 분기 없이 깔끔하게 인계된다.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  homeDir = config.home.homeDirectory;
  bin = "${homeDir}/.local/bin/hc-teamd";
  logDir = "${homeDir}/Library/Logs";
  # 새 머신에서 `just hc-team` 실행 전 5초마다 크래시 루프를 돌지 않도록
  # 바이너리가 없으면 정상 종료(exit 0)하고, 설치되면 exec으로 직접 대체한다.
  launcher = pkgs.writeShellScript "hc-teamd-launch" ''
    if [ ! -x "${bin}" ]; then
      exit 0
    fi
    exec "${bin}"
  '';
  commonEnv = {
    HOME = homeDir;
    PATH = lib.concatStringsSep ":" [
      "${homeDir}/.local/bin"
      "${homeDir}/.cache/.bun/bin"
      "${homeDir}/.local/share/mise/shims"
      "/opt/homebrew/bin"
      "/etc/profiles/per-user/${config.home.username}/bin"
      "/run/current-system/sw/bin"
      "/usr/bin"
      "/bin"
    ];
  };
in
lib.mkIf pkgs.stdenv.hostPlatform.isDarwin {
  launchd.agents.hc-teamd = {
    enable = true;
    config = {
      Label = "com.hj.hc-teamd";
      ProgramArguments = [ "${launcher}" ];
      EnvironmentVariables = commonEnv;
      StandardOutPath = "${logDir}/hc-teamd.log";
      StandardErrorPath = "${logDir}/hc-teamd.log";
      KeepAlive = {
        SuccessfulExit = false;
      };
      ThrottleInterval = 5;
      RunAtLoad = true;
      ProcessType = "Interactive";
      LimitLoadToSessionType = [
        "Aqua"
        "Background"
      ];
    };
  };
}
