{
  pkgs,
  ...
}:
{
  config = {
    environment.systemPackages = [
      pkgs.devenv
    ];

    homebrew = {
      enable = true;
      casks = [
        "google-drive"
      ];
    };

    # Tailscale 위 SMB3 마운트 시 multichannel 끊김 및 네트워크 .DS_Store 생성을 방지한다.
    environment.etc."nsmb.conf".text = ''
      [default]
      mc_on=no
    '';

    system.defaults.CustomUserPreferences."com.apple.desktopservices" = {
      DSDontWriteNetworkStores = true;
    };

    programs.fish.enable = true;

    environment.shells = [
      pkgs.bashInteractive
      pkgs.zsh
      pkgs.fish
    ];

    fonts.packages = [
      pkgs.sarasa-gothic
      pkgs.nerd-fonts.d2coding
      pkgs.nerd-fonts.jetbrains-mono
    ];

    security.pam.services.sudo_local.touchIdAuth = true;

    # Determinate Nix 사용 — nix-darwin의 nix 관리 비활성화
    # https://determinate.systems/blog/nix-darwin-updates/#what-you-should-change
    nix.enable = false;
  };
}
