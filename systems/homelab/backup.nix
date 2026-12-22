{
  config,
  lib,
  pkgs,
  ...
}:
let
  dumpDir = "/var/backup/deopjib";
  diskBackupEnabled = config.homelab.disk.enable;
  diskSnapDir = "/var/backup/homelab-disk-snap";
  databases = lib.unique config.services.postgresql.ensureDatabases;
in
{
  assertions = [
    {
      assertion = config.services.postgresql.enable;
      message = "homelab backup requires services.postgresql.enable.";
    }
  ];

  sops.secrets = {
    BACKUP_R2_ACCESS_KEY_ID.mode = "0400";
    BACKUP_R2_SECRET_ACCESS_KEY.mode = "0400";
    BACKUP_RESTIC_REPOSITORY.mode = "0400";
    BACKUP_RESTIC_PASSWORD.mode = "0400";
  };

  sops.templates."restic-r2.env" = {
    content = ''
      AWS_ACCESS_KEY_ID=${config.sops.placeholder.BACKUP_R2_ACCESS_KEY_ID}
      AWS_SECRET_ACCESS_KEY=${config.sops.placeholder.BACKUP_R2_SECRET_ACCESS_KEY}
    '';
    mode = "0400";
    owner = "root";
  };

  # 디스크 백업은 DB 백업과 같은 R2 버킷의 별도 prefix를 사용해 forget --prune 배타 락 충돌을 막는다.
  sops.templates."restic-homelab-disk-repo" = lib.mkIf diskBackupEnabled {
    content = ''
      ${config.sops.placeholder.BACKUP_RESTIC_REPOSITORY}/homelab-disk
    '';
    mode = "0400";
    owner = "root";
  };

  systemd.tmpfiles.rules = [ "d ${dumpDir} 0700 root root - -" ];

  services.restic.backups.homelab = {
    initialize = true;
    repositoryFile = config.sops.secrets.BACKUP_RESTIC_REPOSITORY.path;
    passwordFile = config.sops.secrets.BACKUP_RESTIC_PASSWORD.path;
    environmentFile = config.sops.templates."restic-r2.env".path;
    paths = [ dumpDir ];
    exclude = [ "*.tmp.*" ];
    backupPrepareCommand = ''
      set -euo pipefail
      rm -f ${dumpDir}/.*.sql.zst.tmp.*
      trap 'rm -f ${dumpDir}/.*.sql.zst.tmp.$$' EXIT
      for db in ${lib.escapeShellArgs databases}; do
        tmp=${dumpDir}/."$db".sql.zst.tmp.$$
        ${pkgs.util-linux}/bin/runuser -u postgres -- \
          ${config.services.postgresql.package}/bin/pg_dump --clean --if-exists "$db" \
          | ${pkgs.zstd}/bin/zstd -q -f -o "$tmp"
        mv -f "$tmp" ${dumpDir}/"$db".sql.zst
      done
    '';
    pruneOpts = [
      "--keep-daily 7"
      "--keep-weekly 4"
    ];
    timerConfig = {
      OnCalendar = "*-*-* 04:30:00";
      Persistent = true;
      RandomizedDelaySec = "15m";
    };
  };

  services.restic.backups.homelab-disk = lib.mkIf diskBackupEnabled {
    initialize = true;
    repositoryFile = config.sops.templates."restic-homelab-disk-repo".path;
    passwordFile = config.sops.secrets.BACKUP_RESTIC_PASSWORD.path;
    environmentFile = config.sops.templates."restic-r2.env".path;
    paths = [ diskSnapDir ];
    exclude = [ "*.tmp.*" ];
    extraBackupArgs = [
      "--exclude-if-present"
      ".nobackup"
    ];
    backupPrepareCommand = ''
      set -euo pipefail
      if [ -e ${diskSnapDir} ]; then
        ${pkgs.btrfs-progs}/bin/btrfs subvolume delete ${diskSnapDir}
      fi
      if [ -d ${lib.escapeShellArg config.homelab.disk.dataDir} ]; then
        ${pkgs.btrfs-progs}/bin/btrfs subvolume snapshot -r ${lib.escapeShellArg config.homelab.disk.dataDir} ${diskSnapDir}
      fi
    '';
    backupCleanupCommand = ''
      if [ -e ${diskSnapDir} ]; then
        ${pkgs.btrfs-progs}/bin/btrfs subvolume delete ${diskSnapDir} || true
      fi
    '';
    pruneOpts = [
      "--keep-daily 7"
      "--keep-weekly 4"
    ];
    timerConfig = {
      OnCalendar = "*-*-* 04:45:00";
      Persistent = true;
      RandomizedDelaySec = "15m";
    };
  };

  systemd.services.restic-backups-homelab = {
    requires = [ "sops-install-secrets.service" ];
    # requires면 postgres가 멈춰 있을 때 백업이 postgres를 띄운다. switch 중이면 옛 unit 정의로
    # 떠서 새 설정이 적용되지 않는다(2026-10-15 실측). requisite는 postgres가 떠 있거나 시작
    # 중일 때만 진행하고 멈춰 있으면 백업만 실패시킨다.
    requisite = [ "postgresql.service" ];
    after = [
      "sops-install-secrets.service"
      "postgresql.service"
      "network-online.target"
    ];
    wants = [ "network-online.target" ];
    onFailure = [ "homelab-unit-notify@%n.service" ];
  };

  systemd.services.restic-backups-homelab-disk = lib.mkIf diskBackupEnabled {
    requires = [ "sops-install-secrets.service" ];
    after = [
      "sops-install-secrets.service"
      "homelab-disk-quota.service"
      "network-online.target"
    ];
    wants = [ "network-online.target" ];
    onFailure = [ "homelab-unit-notify@%n.service" ];
  };
}
