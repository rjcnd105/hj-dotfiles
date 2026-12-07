{
  config,
  lib,
  pkgs,
  ...
}:
{
  programs.ssh = {
    enable = true;
    enableDefaultConfig = false;

    includes = [ "~/.ssh/config.d/*" ];

    extraConfig = lib.optionalString pkgs.stdenv.hostPlatform.isDarwin ''
      UseKeychain yes
    '';

    settings = {
      "*" = {
        AddKeysToAgent = "yes";
        ForwardAgent = false;
        Compression = false;
        ServerAliveInterval = 0;
        ServerAliveCountMax = 3;
        HashKnownHosts = false;
        UserKnownHostsFile = "~/.ssh/known_hosts";
        ControlMaster = "no";
        ControlPath = "~/.ssh/master-%r@%n:%p";
        ControlPersist = "no";
      };
      "github.com" = {
        IdentityFile = [ "~/.ssh/id_ed25519" ];
        IdentitiesOnly = lib.mkDefault true;
      };
      "ssh.bitbucket.org" = {
        HostName = "altssh.bitbucket.org";
        Port = 443;
        HostKeyAlias = "ssh.bitbucket.org";
        IdentityFile = [ "~/.ssh/id_ed25519" ];
        IdentitiesOnly = lib.mkDefault true;
      };
    };
  };

  home.activation.addSSHKeyToAgent = lib.mkIf pkgs.stdenv.hostPlatform.isDarwin (
    lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      if [ -f "$HOME/.ssh/id_ed25519" ]; then
        run /usr/bin/ssh-add --apple-use-keychain "$HOME/.ssh/id_ed25519" || true
      fi
    ''
  );
}
