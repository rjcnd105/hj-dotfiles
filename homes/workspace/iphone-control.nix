# iPhone 네이티브 제어 데몬(iOS 27+)과 로컬 웹 뷰어(http://127.0.0.1:8200, /mcp).
# 바이너리는 files/workspace/.config/mise/config.toml의 [bootstrap.packages]
# ("brew:derrors/tap/iphone-control")로 설치한다.
# 런타임 설정(IPHONE_CONTROL_LANG, IPHONE_CONTROL_DEV_TOOLS, ICTL_SOCKET, 알림 토큰 등)은
# 바이너리가 시작 시 직접 읽는 ~/.config/iphone-control/env (0600, 저장소 밖) 한 곳에서만 관리한다.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  homeDir = config.home.homeDirectory;
  bin = "/opt/homebrew/opt/iphone-control/bin/iphone-control";
  logDir = "${homeDir}/Library/Logs";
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
  launchd.agents.iphone-control = {
    enable = true;
    config = {
      Label = "com.github.derrors.iphone-control";
      ProgramArguments = [
        bin
        "daemon"
      ];
      EnvironmentVariables = commonEnv;
      StandardOutPath = "${logDir}/iphone-control.log";
      StandardErrorPath = "${logDir}/iphone-control.log";
      KeepAlive = {
        SuccessfulExit = false;
      };
      RunAtLoad = true;
      LimitLoadToSessionType = [
        "Aqua"
        "Background"
        "LoginWindow"
        "StandardIO"
        "System"
      ];
    };
  };

  launchd.agents.iphone-control-viewer = {
    enable = true;
    config = {
      Label = "com.github.derrors.iphone-control-viewer";
      ProgramArguments = [
        bin
        "viewer"
      ];
      EnvironmentVariables = commonEnv;
      StandardOutPath = "${logDir}/iphone-control-viewer.log";
      StandardErrorPath = "${logDir}/iphone-control-viewer.log";
      KeepAlive = {
        SuccessfulExit = false;
      };
      ThrottleInterval = 10;
      RunAtLoad = true;
      LimitLoadToSessionType = [ "Aqua" ];
    };
  };
}
