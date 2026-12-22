# Homelab 외장 디스크 운영 가이드

홈랩 NVMe의 Btrfs 서브볼륨(`/srv/homelab-disk/data`)을 Tailscale(`tailscale0`) TCP 445 전용 Samba SMB3로 노출하고, `btrbk` 시간별 스냅샷과 별도 Restic R2 백업으로 보호하는 구성의 운영 런북이다.

- 구현 모듈: `systems/homelab/disk.nix`, `systems/homelab/backup.nix`, `systems/homelab/unit-notify.nix`, `systems/homelab/operator.nix`
- Mac 클라이언트 설정: `systems/workspace/default.nix`

## 연결 정보

- 쓰기 공유: `smb://homelab.tailae8790.ts.net/disk` (사용자 `hj`, 비밀번호는 `secrets/homelab/services.yaml`의 `HOMELAB_SMB_PASS`)
- 스냅샷 복원(읽기 전용): `smb://homelab.tailae8790.ts.net/disk-snapshots`
- 프로토콜 상태 확인(홈랩 SSH):
  ```sh
  sudo smbstatus -b
  ```

## 스냅샷 복원 (`btrbk`, 1시간~4주)

1. Finder 또는 폴드8에서 `disk-snapshots` 공유를 열어 원하는 시점(`data.YYYYMMDDTHHMM`)의 파일을 복사한다.
2. 서버에서 직접 확인·복원할 때:
   ```sh
   ls -la /srv/homelab-disk/snapshots
   cp -a --reflink=auto /srv/homelab-disk/snapshots/data.<TIMESTAMP>/<경로> /srv/homelab-disk/data/<대상>
   ```

## R2 원격 백업 복원 (`restic-homelab-disk`)

디스크 백업은 DB 백업(`restic-homelab`)과 분리된 잡(`restic-backups-homelab-disk.service`, 매일 04:45)과 별도 R2 prefix(`/homelab-disk`)를 사용한다.

- 스냅샷 목록 확인:
  ```sh
  sudo restic-homelab-disk snapshots
  ```
- 특정 파일·폴더 복원 테스트:
  ```sh
  sudo restic-homelab-disk restore latest --target /tmp/disk-restore --include /var/backup/homelab-disk-snap/<경로>
  ```
- 대용량 재다운로드 가능 폴더(ISO, 캐시 등)를 R2 백업에서 제외하려면 해당 폴더 안에 빈 `.nobackup` 파일을 둔다:
  ```sh
  touch /Volumes/disk/<폴더>/.nobackup
  ```

## Btrfs simple quota(550G) 초과 시 복구

`btrfs quota enable --simple`은 extent를 처음 만든 서브볼륨(`data`)에 스냅샷 수명(최대 4주) 동안 계속 과금한다. `disk`에서 대용량 파일을 삭제해도 이전 `btrbk` 스냅샷이 붙잡고 있으면 쓰기가 `EDQUOT`로 막힐 수 있으며, Samba Bug 10541 때문에 클라이언트는 쿼터 대신 전체 여유 공간을 표시한다.

1. 사용량 확인:
   ```sh
   sudo btrfs qgroup show -re /srv/homelab-disk
   ```
2. 불필요한 오래된 스냅샷 삭제:
   ```sh
   ls -1 /srv/homelab-disk/snapshots
   sudo btrfs subvolume delete /srv/homelab-disk/snapshots/data.<TIMESTAMP>
   ```

## 클라이언트 주의 사항

- **Mac 재연결**: 마운트된 `disk`를 Finder 사이드바 즐겨찾기에 두면 재부팅·언마운트 후에도 클릭 한 번으로 Keychain 인증으로 다시 붙는다.
- **Mac → 홈랩 직접 `rsync`**: Samba는 한글을 서버에 NFC로 저장하지만 `rsync`는 NFD를 그대로 보낼 수 있으므로 `--iconv=utf-8-mac,utf-8`을 붙인다.
- **장애 알림**: `restic-backups-homelab`, `restic-backups-homelab-disk`, `btrbk-homelab-disk`, `btrfs-scrub@-`, `homelab-disk-quota` 중 하나라도 실패하면 `homelab-unit-notify@`가 Telegram으로 알림을 보낸다.
