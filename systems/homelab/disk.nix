# Homelab 외장 디스크(SMB3 직결 + Btrfs 스냅샷):
# 동기화 데몬·DB·프록시 없이 Tailscale(tailscale0) TCP 445 전용 Samba만 올려
# 저메모리(smbd 수십 MB)·유선 1GbE 대역폭·단순 복구를 확보한다.
#
# 2단계 배포 규칙:
#   1) homelab.disk.enable = true (samba.enable = false): Btrfs /srv/homelab-disk/data 서브볼륨·쿼터·btrbk·sops 시크릿 선반영
#   2) homelab.disk.samba.enable = true: Samba + smbpasswd 동기화 + tailscale0 TCP 445 활성화
{
  config,
  lib,
  pkgs,
  myOptions,
  ...
}:
let
  cfg = config.homelab.disk;
  tailscaleInterface = config.services.tailscale.interfaceName;

  portInRanges = port: ranges: lib.any (r: port >= r.from && port <= r.to) ranges;

  otherFirewallInterfaces = lib.filterAttrs (
    name: _: name != tailscaleInterface
  ) config.networking.firewall.interfaces;
  otherInterfacesAllowSmb = lib.any (
    iface:
    builtins.elem 445 (iface.allowedTCPPorts or [ ])
    || builtins.elem 139 (iface.allowedTCPPorts or [ ])
    || portInRanges 445 (iface.allowedTCPPortRanges or [ ])
    || portInRanges 139 (iface.allowedTCPPortRanges or [ ])
  ) (builtins.attrValues otherFirewallInterfaces);
in
{
  options.homelab.disk = {
    enable = lib.mkEnableOption "Homelab Btrfs external-disk storage, simple quota, btrbk snapshots, and SMB secret";

    samba.enable = lib.mkEnableOption "Tailscale-only SMB3 server for homelab disk (requires HOMELAB_SMB_PASS sops secret deployed first)";

    rootDir = lib.mkOption {
      type = lib.types.str;
      default = "/srv/homelab-disk";
      description = "Parent directory holding the Btrfs data subvolume and sibling read-only snapshots.";
    };

    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "${cfg.rootDir}/data";
      defaultText = lib.literalExpression ''"''${config.homelab.disk.rootDir}/data"'';
      description = "Btrfs subvolume exposed as the writable SMB disk share.";
    };

    snapshotDir = lib.mkOption {
      type = lib.types.str;
      default = "${cfg.rootDir}/snapshots";
      defaultText = lib.literalExpression ''"''${config.homelab.disk.rootDir}/snapshots"'';
      description = "Directory containing read-only btrbk snapshots exposed as a read-only SMB share.";
    };

    quotaLimit = lib.mkOption {
      type = lib.types.str;
      default = "550G";
      description = "Btrfs simple qgroup cap for the data subvolume so uploads cannot exhaust root NVMe.";
    };

    minProtocol = lib.mkOption {
      type = lib.types.enum [
        "SMB2_10"
        "SMB3_00"
        "SMB3"
        "SMB3_11"
      ];
      default = "SMB2_10";
      description = "Minimum SMB protocol version (use SMB3_00 or SMB3_11 after verifying client dialects via smbstatus).";
    };
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      sops.secrets.HOMELAB_SMB_PASS = {
        mode = "0400";
        restartUnits = lib.optional cfg.samba.enable "homelab-disk-smbpasswd.service";
      };

      # tmpfiles v는 미존재 시 Btrfs 서브볼륨을 안전하게 생성하므로 fileSystems 부팅 실패 위험이 없다.
      systemd.tmpfiles.rules = [
        "d ${cfg.rootDir} 0755 root root - -"
        "v ${cfg.dataDir} 0750 ${myOptions.userName} users - -"
        "d ${cfg.snapshotDir} 0755 root root - -"
      ];

      systemd.services.homelab-disk-quota = {
        description = "Apply Btrfs simple quota limit to homelab external disk";
        wantedBy = [ "multi-user.target" ];
        after = [ "systemd-tmpfiles-setup.service" ];
        onFailure = [ "homelab-unit-notify@%n.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          set -euo pipefail
          if ! ${pkgs.btrfs-progs}/bin/btrfs qgroup show ${lib.escapeShellArg cfg.rootDir} >/dev/null 2>&1; then
            ${pkgs.btrfs-progs}/bin/btrfs quota enable --simple ${lib.escapeShellArg cfg.rootDir}
          fi
          ${pkgs.btrfs-progs}/bin/btrfs qgroup limit ${lib.escapeShellArg cfg.quotaLimit} ${lib.escapeShellArg cfg.dataDir}
        '';
      };

      services.btrbk.instances.homelab-disk = {
        onCalendar = "hourly";
        snapshotOnly = false;
        settings = {
          timestamp_format = "long";
          snapshot_preserve_min = "24h";
          snapshot_preserve = "24h 7d 4w";
          volume.${cfg.rootDir} = {
            snapshot_dir = "snapshots";
            subvolume.data = { };
          };
        };
      };

      systemd.services.btrbk-homelab-disk = {
        after = [
          "systemd-tmpfiles-setup.service"
          "homelab-disk-quota.service"
        ];
        onFailure = [ "homelab-unit-notify@%n.service" ];
      };

      services.btrfs.autoScrub = {
        enable = true;
        interval = "monthly";
        fileSystems = [ "/" ];
      };

      systemd.services."btrfs-scrub@".onFailure = [ "homelab-unit-notify@%p.service" ];
    })

    (lib.mkIf (cfg.enable && cfg.samba.enable) {
      assertions = [
        {
          assertion = config.services.tailscale.enable;
          message = "homelab.disk.samba requires services.tailscale.enable.";
        }
        {
          assertion = !config.services.samba.openFirewall;
          message = "homelab.disk.samba must keep services.samba.openFirewall = false (Tailscale-only).";
        }
        {
          assertion = !config.services.samba.nmbd.enable && !config.services.samba.winbindd.enable;
          message = "homelab.disk.samba must disable nmbd and winbindd.";
        }
        {
          assertion =
            !(builtins.elem 445 config.networking.firewall.allowedTCPPorts)
            && !(builtins.elem 139 config.networking.firewall.allowedTCPPorts)
            && !(portInRanges 445 config.networking.firewall.allowedTCPPortRanges)
            && !(portInRanges 139 config.networking.firewall.allowedTCPPortRanges)
            && !(builtins.elem 137 config.networking.firewall.allowedUDPPorts)
            && !(builtins.elem 138 config.networking.firewall.allowedUDPPorts)
            && !(builtins.elem 445 config.networking.firewall.allowedUDPPorts)
            && !otherInterfacesAllowSmb;
          message = "SMB ports (445/139/137/138) must be allowed ONLY on ${tailscaleInterface} TCP 445.";
        }
      ];

      # 인터페이스 바인딩 대신 커널 방화벽으로 tailscale0만 허용해 부팅 순서 바인딩 실패를 피한다.
      networking.firewall.interfaces.${tailscaleInterface}.allowedTCPPorts = [ 445 ];

      services.samba = {
        enable = true;
        openFirewall = false;
        nmbd.enable = false;
        winbindd.enable = false;
        settings = {
          global = {
            security = "user";
            "invalid users" = [ "root" ];
            "map to guest" = "never";
            "disable netbios" = "yes";
            "smb ports" = "445";
            "server min protocol" = cfg.minProtocol;
            "smb encrypt" = "desired";
            "server multi channel support" = "no";
            "vfs objects" = "catia fruit streams_xattr btrfs";
            "fruit:aapl" = "yes";
            "fruit:copyfile" = "yes";
            "fruit:encoding" = "native";
            "fruit:metadata" = "stream";
            "fruit:model" = "MacSamba";
            "fruit:posix_rename" = "yes";
            "fruit:veto_appledouble" = "no";
            "fruit:nfs_aces" = "no";
            "fruit:wipe_intentionally_left_blank_rfork" = "yes";
            "fruit:delete_empty_adfiles" = "yes";
            "kernel share modes" = "no";
            "posix locking" = "no";
            keepalive = 60;
            deadtime = 15;
          };
          disk = {
            path = cfg.dataDir;
            "valid users" = [ myOptions.userName ];
            "read only" = "no";
            browseable = "yes";
            "guest ok" = "no";
            "create mask" = "0640";
            "directory mask" = "0750";
            "force user" = myOptions.userName;
            "force group" = "users";
          };
          "disk-snapshots" = {
            path = cfg.snapshotDir;
            "valid users" = [ myOptions.userName ];
            "read only" = "yes";
            browseable = "yes";
            "guest ok" = "no";
          };
        };
      };

      systemd.services.homelab-disk-smbpasswd = {
        description = "Sync Samba password for ${myOptions.userName} from sops";
        wantedBy = [ "samba.target" ];
        before = [ "samba-smbd.service" ];
        requires = [ "sops-install-secrets.service" ];
        after = [ "sops-install-secrets.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          LoadCredential = [ "smb-pass:${config.sops.secrets.HOMELAB_SMB_PASS.path}" ];
        };
        script = ''
          set -euo pipefail
          pw="$(<"$CREDENTIALS_DIRECTORY/smb-pass")"
          printf '%s\n%s\n' "$pw" "$pw" | ${config.services.samba.package}/bin/smbpasswd -s -a ${lib.escapeShellArg myOptions.userName}
          ${config.services.samba.package}/bin/smbpasswd -e ${lib.escapeShellArg myOptions.userName}
        '';
      };

      systemd.services.samba-smbd = {
        after = [
          "homelab-disk-smbpasswd.service"
          "homelab-disk-quota.service"
        ];
        wants = [
          "homelab-disk-smbpasswd.service"
          "homelab-disk-quota.service"
        ];
        serviceConfig = {
          Restart = "on-failure";
          RestartSec = "5s";
          # cgroup v2는 회수 가능한 커널 file page cache까지 과금하므로 MemoryHigh를 두면
          # 1GbE 대용량 전송이 스로틀된다. 폭주 방지용 MemoryMax만 넉넉하게 둔다.
          MemoryMax = "2G";
        };
      };
    })
  ];
}
