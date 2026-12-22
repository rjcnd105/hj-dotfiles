# systemd 유닛 장애(onFailure) 시 Telegram 알림을 보내는 공용 템플릿 유닛.
# 일반 유닛은 `onFailure = [ "homelab-unit-notify@%n.service" ];`,
# 템플릿 유닛(예: btrfs-scrub@)은 `@` 중첩을 피하기 위해 `%p`를 사용한다.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  notify = pkgs.writeShellApplication {
    name = "homelab-unit-notify";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.gawk
      pkgs.systemd
    ];
    text = ''
      unit="''${1:-unknown}"
      if [ "$unit" = "btrfs-scrub" ]; then
        failed="$(systemctl list-units --all --state=failed --no-legend 'btrfs-scrub@*' 2>/dev/null | awk 'NR==1 {print $1}' || true)"
        unit="''${failed:-btrfs-scrub@-.service}"
      fi

      cred_dir="''${CREDENTIALS_DIRECTORY:-}"
      token_file="$cred_dir/telegram-bot-token"
      chat_id_file="$cred_dir/telegram-chat-id"
      [ -r "$token_file" ] && [ -r "$chat_id_file" ] || {
        echo "homelab-unit-notify: telegram credentials unreadable" >&2
        exit 0
      }

      status="$(systemctl show -p ActiveState -p SubState -p Result "$unit" 2>/dev/null | tr '\n' ' ' || true)"
      logs="$(journalctl -u "$unit" -n 8 --no-pager --output=short-iso 2>/dev/null | tail -c 800 || true)"
      text="$(printf '⚠️ homelab %s 장애\n상태: %s\n%s' "$unit" "$status" "$logs")"

      umask 077
      workdir="$(mktemp -d)"
      trap 'rm -rf "$workdir"' EXIT
      printf '%s' "$text" > "$workdir/text"
      tr -d '\n' < "$chat_id_file" > "$workdir/chat"

      printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' \
        "$(tr -d '\n' < "$token_file")" |
        curl -fsS --config - \
          --connect-timeout 5 --max-time 15 --retry 2 \
          --data-urlencode "chat_id@$workdir/chat" \
          --data-urlencode "text@$workdir/text" \
          -o /dev/null || {
        echo "homelab-unit-notify: Telegram send failed" >&2
        exit 0
      }
    '';
  };
in
{
  systemd.services."homelab-unit-notify@" = {
    description = "Send Telegram alert when homelab unit %i fails";
    requires = [ "sops-install-secrets.service" ];
    after = [
      "sops-install-secrets.service"
      "network-online.target"
    ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${lib.getExe notify} %i";
      DynamicUser = true;
      SupplementaryGroups = [ "systemd-journal" ];
      LoadCredential = [
        "telegram-bot-token:${config.sops.secrets.TELEGRAM_BOT_TOKEN.path}"
        "telegram-chat-id:${config.sops.secrets.TELEGRAM_CHAT_ID.path}"
      ];
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
    };
  };
}
