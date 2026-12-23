# 폴드8(Android 17+) ↔ 맥 초저메모리 양방향 클립보드·스크린샷 동기화 데몬 (v3-nano).
#
# 아키텍처 (Scale-to-Zero + Zero-5555 하이브리드):
#   - 폴드 상주 (~0.9 MB PSS, Java Heap 0 KB):
#     * 순수 C 네이티브 바이너리(fold-watch): libbinder_ndk.so로 IClipboard 콜백 구독 +
#       커널 inotify 스크린샷 직통 전송(Java 기동 0회) + Tailscale Raw Binary TCP(HMAC-SHA256 상호 인증) +
#       인증 채널 기반 무-ADB OTA 자가 업그레이드(execv).
#     * 실제 복사/붙여넣기 순간에만 FoldClipBridge(Java, -Xms2m -Xmx64m)를 온디맨드 기동하고
#       30초간 추가 복사가 없으면 자동 종료(Scale-to-Zero)해 메모리를 ~0.9 MB PSS로 회수.
#   - 폴드 부팅·종료 자동 복구 (FoldSyncBoot, ~22 KB APK):
#     * 재부팅·충전·주기 감시 시 인증된 루프백 헬스 프로브로 생존 확인 후, 죽어 있을 때만
#       로컬 무선 디버깅 ON → 시리얼 선필터 NSD + Settings.Global shell 챌린지 검증 →
#       127.0.0.1 TLS 1.3 mTLS로 fold-watch 자동 기동(A/B .prev 롤백 지원) → 즉시 OFF.
#     * 평시·재부팅 시 모두 5555 포트와 USB 케이블 불필요 (FOLD_ADB_BOOTSTRAP=0).
#   - 맥 상주 (~2–7 MB 물리 Footprint, 유휴 CPU 0%, 상주 adb 프로세스 0개):
#     * Nix가 clang(ARC)으로 빌드한 네이티브 Objective-C 바이너리(fold-sync-mac, CFRunLoop) 1개.
#     * NSPasteboardItemDataProvider(Lazy Pasteboard): JPEG 원본 0 ms 등록, 필요 시만 PNG 변환.
#
# 런타임 설정: ~/.config/fold-sync/env (0600), 인증 토큰: ~/.config/fold-sync/token (0600, 자동 생성).
# 초기 1회 자가 점화 설치: fold-sync-setup-boot --help
# 상세 운영·복구·보안 가이드는 docs/guides/fold-sync.md 참고.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  homeDir = config.home.homeDirectory;
  logDir = "${homeDir}/Library/Logs";
  logFile = "${logDir}/fold-sync.log";
  configDir = "${homeDir}/.config/fold-sync";
  envFile = "${configDir}/env";
  tokenFile = "${configDir}/token";
  stateDir = "${homeDir}/.local/share/fold-sync";

  scrcpyServerVer = "v5.1";
  scrcpyServer = pkgs.fetchurl {
    url = "https://github.com/Genymobile/scrcpy/releases/download/${scrcpyServerVer}/scrcpy-server-${scrcpyServerVer}";
    hash = "sha256-etuCyWNOAV3zs01+70SioP3kzSpdMCqIbkOOR/FcFzk=";
  };

  bridgeJava = ./fold-sync/FoldClipBridge.java;
  bridgeSourceHash = builtins.hashFile "sha256" bridgeJava;
  bridgeHash8 = builtins.substring 0 8 bridgeSourceHash;

  watchC = ./fold-sync/fold-watch.c;
  watchSourceHash = builtins.hashFile "sha256" watchC;
  watchHash8 = builtins.substring 0 8 watchSourceHash;

  bootSrcDir = ./fold-sync/boot;

  foldSyncMac = pkgs.runCommand "fold-sync-mac" { } ''
    mkdir -p "$out/bin"
    ${pkgs.stdenv.cc}/bin/clang \
      -fobjc-arc -O2 -Wall -Wextra -Werror \
      -framework Foundation -framework AppKit -framework ImageIO -framework UniformTypeIdentifiers -framework Security \
      ${./fold-sync/fold-sync-mac.m} \
      -o "$out/bin/fold-sync-mac"
  '';

  launcher = pkgs.writeShellApplication {
    name = "fold-sync-launch";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
      pkgs.gnugrep
      pkgs.openssl
    ];
    text = ''
      set -uo pipefail

      ENV_FILE="${envFile}"
      if [ ! -r "$ENV_FILE" ]; then
        exit 0
      fi

      # shellcheck disable=SC1090
      . "$ENV_FILE"

      SERIAL="''${FOLD_ADB_SERIAL:-}"
      ADB_BOOTSTRAP="''${FOLD_ADB_BOOTSTRAP:-1}"
      SCREENSHOT_DIR="''${FOLD_SCREENSHOT_DIR:-/sdcard/DCIM/Screenshots}"
      SYNC_PORT="''${FOLD_SYNC_PORT:-49876}"

      if [ "$ADB_BOOTSTRAP" != "0" ] && [ -z "$SERIAL" ]; then
        exit 0
      fi

      ADB_BIN="$(command -v adb || true)"
      if [ "$ADB_BOOTSTRAP" != "0" ] && [ -z "$ADB_BIN" ]; then
        echo "[fold-sync] missing adb in PATH" >&2
        exit 0
      fi

      # 로그 크기 관리: 시작 시 5MB 초과면 1세대(.log.1)로 rotate
      LOG_FILE="${logFile}"
      if [ -f "$LOG_FILE" ]; then
        log_sz="$(/usr/bin/stat -f%z "$LOG_FILE" 2>/dev/null || echo 0)"
        if [ "$log_sz" -gt 5242880 ]; then
          mv -f "$LOG_FILE" "$LOG_FILE.1" 2>/dev/null || true
        fi
      fi

      # 안전한 상태/런타임 디렉터리 및 256-bit HMAC 공유 토큰 보장
      CONFIG_DIR="${configDir}"
      TOKEN_FILE="${tokenFile}"
      STATE_DIR="${stateDir}"
      RUN_DIR="$STATE_DIR/run"
      mkdir -p "$CONFIG_DIR" "$STATE_DIR" "$RUN_DIR"
      chmod 700 "$CONFIG_DIR" "$STATE_DIR" "$RUN_DIR"
      if [ -L "$RUN_DIR" ] || [ ! -O "$RUN_DIR" ]; then
        echo "[fold-sync] unsafe runtime dir: $RUN_DIR" >&2
        exit 1
      fi
      if [ ! -s "$TOKEN_FILE" ]; then
        (umask 077 && openssl rand -hex 32 > "$TOKEN_FILE")
      fi
      chmod 600 "$TOKEN_FILE"

      # 실제 설치된 JDK 탐색 (/usr/bin/javac 스텁의 macOS 설치 팝업 회피)
      find_real_javac() {
        if [ -n "''${JAVA_HOME:-}" ] && [ -x "''${JAVA_HOME}/bin/javac" ]; then
          printf '%s\n' "''${JAVA_HOME}/bin/javac"
          return 0
        fi
        local candidate
        for candidate in \
          /Library/Java/JavaVirtualMachines/*/Contents/Home/bin/javac \
          "${homeDir}"/Library/Java/JavaVirtualMachines/*/Contents/Home/bin/javac \
          /opt/homebrew/opt/openjdk*/bin/javac; do
          if [ -x "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
          fi
        done
        return 1
      }

      ANDROID_SDK="''${ANDROID_HOME:-${homeDir}/Library/Android/sdk}"

      # 1. FoldClipBridge.jar 빌드 캐시 (소스 + SDK 경로 변경 시만 재빌드)
      BRIDGE_JAR="$STATE_DIR/fold-clip-bridge-${bridgeHash8}.jar"
      BRIDGE_META="$STATE_DIR/fold-clip-bridge.meta"
      android_jar="$(find "$ANDROID_SDK/platforms" -maxdepth 2 -name android.jar 2>/dev/null | sort -V | tail -n 1 || true)"
      d8_bin="$(find "$ANDROID_SDK/build-tools" -maxdepth 2 -name d8 2>/dev/null | sort -V | tail -n 1 || true)"
      expected_bridge_meta="${bridgeSourceHash}|''${android_jar}|''${d8_bin}"

      current_bridge_meta=""
      if [ -r "$BRIDGE_META" ]; then
        current_bridge_meta="$(cat "$BRIDGE_META" 2>/dev/null || true)"
      fi

      if [ ! -f "$BRIDGE_JAR" ] || [ "$current_bridge_meta" != "$expected_bridge_meta" ]; then
        javac_bin="$(find_real_javac || true)"
        if [ -n "$javac_bin" ] && [ -n "$android_jar" ] && [ -n "$d8_bin" ]; then
          jdk_home="$(dirname "$(dirname "$javac_bin")")"
          build_tmp="$(mktemp -d "$RUN_DIR/jbuild.XXXXXX")"
          mkdir -p "$build_tmp/classes"
          cp "${bridgeJava}" "$build_tmp/FoldClipBridge.java"
          if "$javac_bin" --release 11 -cp "$android_jar" -d "$build_tmp/classes" "$build_tmp/FoldClipBridge.java" \
            && PATH="$jdk_home/bin:$PATH" JAVA_HOME="$jdk_home" "$d8_bin" --lib "$android_jar" --output "$build_tmp/out.jar" "$build_tmp"/classes/*.class; then
            mv -f "$build_tmp/out.jar" "$BRIDGE_JAR"
            chmod 644 "$BRIDGE_JAR"
            printf '%s\n' "$expected_bridge_meta" > "$BRIDGE_META"
            for old in "$STATE_DIR"/fold-clip-bridge-*.jar; do
              [ "$old" = "$BRIDGE_JAR" ] || rm -f "$old"
            done
          else
            echo "[fold-sync] failed to build FoldClipBridge.java" >&2
            /usr/bin/osascript -e 'display notification "FoldClipBridge.java 빌드 실패 — 직전 캐시로 폴백 시도" with title "fold-sync 경고"' >/dev/null 2>&1 || true
          fi
          rm -rf "$build_tmp"
        fi
      fi
      # M7: Fall back to latest existing cached bridge jar if rebuild failed.
      if [ ! -f "$BRIDGE_JAR" ]; then
        fallback_jar="$(find "$STATE_DIR" -maxdepth 1 -type f -name 'fold-clip-bridge-*.jar' 2>/dev/null | sort -V | tail -n 1 || true)"
        if [ -n "$fallback_jar" ]; then
          echo "[fold-sync] falling back to cached $fallback_jar" >&2
          BRIDGE_JAR="$fallback_jar"
        fi
      fi

      # 2. fold-watch (aarch64-linux-android 네이티브 ~0.9 MB PSS 바이너리) 빌드 캐시
      WATCH_BIN="$STATE_DIR/fold-watch-${watchHash8}"
      WATCH_META="$STATE_DIR/fold-watch.meta"
      ndk_clang="$(find "$ANDROID_SDK/ndk" -maxdepth 8 \( -type f -o -type l \) -path '*/toolchains/llvm/prebuilt/darwin-*/bin/aarch64-linux-android34-clang' 2>/dev/null | sort -V | tail -n 1 || true)"
      if [ -z "$ndk_clang" ]; then
        ndk_clang="$(find "$ANDROID_SDK/ndk" -maxdepth 8 \( -type f -o -type l \) -path '*/toolchains/llvm/prebuilt/darwin-*/bin/aarch64-linux-android[0-9]*-clang' 2>/dev/null | sort -V | tail -n 1 || true)"
      fi
      expected_watch_meta="${watchSourceHash}|''${ndk_clang}"

      current_watch_meta=""
      if [ -r "$WATCH_META" ]; then
        current_watch_meta="$(cat "$WATCH_META" 2>/dev/null || true)"
      fi

      if [ ! -x "$WATCH_BIN" ] || [ "$current_watch_meta" != "$expected_watch_meta" ]; then
        if [ -n "$ndk_clang" ]; then
          cbuild_tmp="$(mktemp -d "$RUN_DIR/cbuild.XXXXXX")"
          if "$ndk_clang" -O2 -Wall -Wextra -Werror "${watchC}" -lbinder_ndk -ldl -o "$cbuild_tmp/fold-watch"; then
            mv -f "$cbuild_tmp/fold-watch" "$WATCH_BIN"
            chmod 755 "$WATCH_BIN"
            printf '%s\n' "$expected_watch_meta" > "$WATCH_META"
            for old in "$STATE_DIR"/fold-watch-*; do
              [ "$old" = "$WATCH_BIN" ] || [ "$old" = "$WATCH_META" ] || rm -f "$old"
            done
          else
            echo "[fold-sync] failed to build fold-watch.c" >&2
            /usr/bin/osascript -e 'display notification "fold-watch.c 빌드 실패 — 직전 캐시로 폴백 시도" with title "fold-sync 경고"' >/dev/null 2>&1 || true
          fi
          rm -rf "$cbuild_tmp"
        fi
      fi
      # M7: Fall back to latest existing cached fold-watch binary if rebuild failed.
      if [ ! -x "$WATCH_BIN" ]; then
        fallback_watch="$(find "$STATE_DIR" -maxdepth 1 -type f -perm -111 -name 'fold-watch-*' ! -name '*.meta' 2>/dev/null | sort -V | tail -n 1 || true)"
        if [ -n "$fallback_watch" ]; then
          echo "[fold-sync] falling back to cached $fallback_watch" >&2
          WATCH_BIN="$fallback_watch"
        fi
      fi

      if [ ! -f "$BRIDGE_JAR" ] || [ ! -x "$WATCH_BIN" ]; then
        echo "[fold-sync] missing bridge jar or native fold-watch binary (SDK/NDK unavailable)" >&2
        exit 0
      fi

      export FOLD_ADB_BIN="$ADB_BIN"
      export FOLD_ADB_SERIAL="$SERIAL"
      export FOLD_ADB_BOOTSTRAP="$ADB_BOOTSTRAP"
      export FOLD_SCREENSHOT_DIR="$SCREENSHOT_DIR"
      export FOLD_SYNC_PORT="$SYNC_PORT"
      export FOLD_TOKEN_FILE="$TOKEN_FILE"
      export FOLD_SCRCPY_SERVER_PATH="${scrcpyServer}"
      export FOLD_SCRCPY_VER="${scrcpyServerVer}"
      export FOLD_BRIDGE_JAR_PATH="$BRIDGE_JAR"
      export FOLD_BRIDGE_HASH="${bridgeHash8}"
      export FOLD_WATCH_BIN_PATH="$WATCH_BIN"
      export FOLD_WATCH_HASH="${watchHash8}"

      exec "${foldSyncMac}/bin/fold-sync-mac"
    '';
  };

  # 초기 1회 FoldSyncBoot 빌드·전용 키 페어링·프로비저닝·5555 폐쇄 CLI
  setupBoot = pkgs.writeShellApplication {
    name = "fold-sync-setup-boot";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
      pkgs.gnugrep
      pkgs.gnused
      pkgs.openssl
      pkgs.zip
    ];
    text = ''
      set -euo pipefail

      CONFIG_DIR="${configDir}"
      ENV_FILE="${envFile}"
      TOKEN_FILE="${tokenFile}"
      STATE_DIR="${stateDir}"
      BOOT_APK="$STATE_DIR/FoldSyncBoot.apk"
      SIGN_JKS="$CONFIG_DIR/boot-apk.jks"
      SIGN_PASS_FILE="$CONFIG_DIR/boot-apk.pass"
      BOOT_ADB_KEY="$CONFIG_DIR/boot-adb-key"
      BOOT_P12="$CONFIG_DIR/boot-client.p12"
      P12_PASS_FILE="$CONFIG_DIR/boot-client.pass"
      ANDROID_SDK="''${ANDROID_HOME:-${homeDir}/Library/Android/sdk}"

      usage() {
        cat <<'EOF'
      Usage: fold-sync-setup-boot <subcommand> [args]

      Subcommands:
        build                                Build FoldSyncBoot.apk and dedicated RSA-2048 ADB key
        pair <ip:pair_port> <6digit_code>    Pair dedicated key with Fold Wireless Debugging (once)
        install [adb_serial]                 Install APK, grant permissions, stream config/key, test ignite
        recover <ip:tls_port>                Connect via manual Wireless Debugging, push fresh bins & reinstall
        lock-5555 [adb_serial]               Set FOLD_ADB_BOOTSTRAP=0 and close port 5555 (adb usb)
      EOF
      }

      find_real_javac() {
        if [ -n "''${JAVA_HOME:-}" ] && [ -x "''${JAVA_HOME}/bin/javac" ]; then
          printf '%s\n' "''${JAVA_HOME}/bin/javac"
          return 0
        fi
        local candidate
        for candidate in \
          /Library/Java/JavaVirtualMachines/*/Contents/Home/bin/javac \
          "${homeDir}"/Library/Java/JavaVirtualMachines/*/Contents/Home/bin/javac \
          /opt/homebrew/opt/openjdk*/bin/javac; do
          if [ -x "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
          fi
        done
        return 1
      }

      find_local_tailscale_ip() {
        /sbin/ifconfig | awk '/inet 100\./ {print $2; exit}'
      }

      ensure_build() {
        mkdir -p "$CONFIG_DIR" "$STATE_DIR"
        chmod 700 "$CONFIG_DIR" "$STATE_DIR"

        local javac_bin jdk_home bt_dir android_jar adb_bin
        javac_bin="$(find_real_javac || true)"
        if [ -z "$javac_bin" ]; then
          echo "[fold-sync-setup-boot] real JDK javac not found" >&2
          exit 1
        fi
        jdk_home="$(dirname "$(dirname "$javac_bin")")"
        export PATH="$jdk_home/bin:$PATH" JAVA_HOME="$jdk_home"

        android_jar="$(find "$ANDROID_SDK/platforms" -maxdepth 2 -name android.jar 2>/dev/null | sort -V | tail -n 1 || true)"
        bt_dir="$(dirname "$(find "$ANDROID_SDK/build-tools" -maxdepth 2 -name aapt2 2>/dev/null | sort -V | tail -n 1 || true)")"
        adb_bin="$(command -v adb || true)"
        if [ -z "$android_jar" ] || [ ! -x "$bt_dir/aapt2" ] || [ -z "$adb_bin" ]; then
          echo "[fold-sync-setup-boot] missing Android SDK build-tools/platform or adb" >&2
          exit 1
        fi

        # 1. Persistent APK signing keystore with per-machine random password (0600)
        if [ ! -s "$SIGN_PASS_FILE" ]; then
          (umask 077 && openssl rand -hex 24 > "$SIGN_PASS_FILE")
          chmod 600 "$SIGN_PASS_FILE"
        fi
        if [ ! -f "$SIGN_JKS" ]; then
          local ks_pass
          ks_pass="$(tr -d '\r\n' < "$SIGN_PASS_FILE")"
          (umask 077 && KS_PASS="$ks_pass" keytool -genkeypair -keystore "$SIGN_JKS" \
            -storepass:env KS_PASS -keypass:env KS_PASS \
            -alias foldsync -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=FoldSyncBoot" >/dev/null 2>&1)
          chmod 600 "$SIGN_JKS"
        fi

        # 2. Dedicated RSA-2048 ADB keypair (isolated from ~/.android/adbkey) + PKCS#12 with random password
        if [ ! -f "$BOOT_ADB_KEY" ]; then
          (umask 077 && "$adb_bin" keygen "$BOOT_ADB_KEY")
          chmod 600 "$BOOT_ADB_KEY" "$BOOT_ADB_KEY.pub"
        fi
        if [ ! -s "$P12_PASS_FILE" ]; then
          (umask 077 && openssl rand -hex 24 > "$P12_PASS_FILE")
          chmod 600 "$P12_PASS_FILE"
        fi
        if [ ! -f "$BOOT_P12" ]; then
          local tmp_cert
          tmp_cert="$(mktemp)"
          trap 'rm -f "$tmp_cert"' RETURN
          (umask 077 \
            && openssl req -new -x509 -key "$BOOT_ADB_KEY" -subj "/CN=fold-sync-boot" -days 3650 -out "$tmp_cert" 2>/dev/null \
            && openssl pkcs12 -export -inkey "$BOOT_ADB_KEY" -in "$tmp_cert" -name adb -passout "file:$P12_PASS_FILE" -out "$BOOT_P12" 2>/dev/null)
          chmod 600 "$BOOT_P12"
          rm -f "$tmp_cert"
        fi

        # 3. Compile resources + Java, dex, align, and sign FoldSyncBoot.apk
        local tmpd
        tmpd="$(mktemp -d)"
        mkdir -p "$tmpd/cls" "$tmpd/dex"
        "$bt_dir/aapt2" compile --dir "${bootSrcDir}/res" -o "$tmpd/res.zip"
        "$bt_dir/aapt2" link -I "$android_jar" --manifest "${bootSrcDir}/AndroidManifest.xml" \
          -o "$tmpd/base.apk" "$tmpd/res.zip"
        "$javac_bin" --release 11 -Xlint:all -Werror -cp "$android_jar" -d "$tmpd/cls" \
          "${bootSrcDir}"/src/com/hj/foldsync/boot/*.java
        "$bt_dir/d8" --min-api 34 --lib "$android_jar" --output "$tmpd/dex" \
          "$tmpd"/cls/com/hj/foldsync/boot/*.class
        (cd "$tmpd/dex" && zip -q "$tmpd/base.apk" classes.dex)
        "$bt_dir/zipalign" -f 4 "$tmpd/base.apk" "$tmpd/aligned.apk"
        "$bt_dir/apksigner" sign --ks "$SIGN_JKS" --ks-pass "file:$SIGN_PASS_FILE" \
          --out "$tmpd/signed.apk" "$tmpd/aligned.apk"
        mv -f "$tmpd/signed.apk" "$BOOT_APK"
        chmod 644 "$BOOT_APK"
        rm -rf "$tmpd"
        echo "[fold-sync-setup-boot] built $BOOT_APK ($(/usr/bin/stat -f%z "$BOOT_APK") B)"
        echo "[fold-sync-setup-boot] dedicated ADB key ready: $BOOT_ADB_KEY"
      }

      cmd_pair() {
        if [ $# -lt 2 ]; then
          echo "Usage: fold-sync-setup-boot pair <ip:pair_port> <6digit_code>" >&2
          exit 2
        fi
        local target="$1"
        local code="$2"
        local adb_bin
        adb_bin="$(command -v adb || true)"
        ensure_build
        local tmphome
        tmphome="$(mktemp -d)"
        mkdir -p "$tmphome/.android"
        chmod 700 "$tmphome/.android"
        cp "$BOOT_ADB_KEY" "$tmphome/.android/adbkey"
        cp "$BOOT_ADB_KEY.pub" "$tmphome/.android/adbkey.pub"
        chmod 600 "$tmphome/.android/adbkey" "$tmphome/.android/adbkey.pub"
        # Use isolated ADB server port (5038) so pairing uses ONLY boot-adb-key
        local rc=0
        HOME="$tmphome" ANDROID_ADB_SERVER_PORT=5038 "$adb_bin" pair "$target" "$code" || rc=$?
        HOME="$tmphome" ANDROID_ADB_SERVER_PORT=5038 "$adb_bin" kill-server >/dev/null 2>&1 || true
        rm -rf "$tmphome"
        exit "$rc"
      }

      resolve_serial() {
        if [ $# -ge 1 ] && [ -n "$1" ]; then
          printf '%s\n' "$1"
          return 0
        fi
        if [ -r "$ENV_FILE" ]; then
          # shellcheck disable=SC1090
          . "$ENV_FILE"
          if [ -n "''${FOLD_ADB_SERIAL:-}" ]; then
            printf '%s\n' "$FOLD_ADB_SERIAL"
            return 0
          fi
        fi
        echo "[fold-sync-setup-boot] missing adb serial (pass explicitly or set FOLD_ADB_SERIAL)" >&2
        exit 2
      }

      cmd_install() {
        ensure_build
        local serial adb_bin mac_ip sync_port shot_dir token_hex
        serial="$(resolve_serial "''${1:-}")"
        adb_bin="$(command -v adb)"
        if [ ! -r "$TOKEN_FILE" ]; then
          echo "[fold-sync-setup-boot] missing $TOKEN_FILE (start fold-sync once first)" >&2
          exit 1
        fi
        if [ -r "$ENV_FILE" ]; then
          # shellcheck disable=SC1090
          . "$ENV_FILE"
        fi
        mac_ip="$(find_local_tailscale_ip)"
        if [ -z "$mac_ip" ]; then
          echo "[fold-sync-setup-boot] local Tailscale IPv4 not found" >&2
          exit 1
        fi
        sync_port="''${FOLD_SYNC_PORT:-49876}"
        shot_dir="''${FOLD_SCREENSHOT_DIR:-/sdcard/DCIM/Screenshots}"
        token_hex="$(tr -d '\r\n ' < "$TOKEN_FILE")"
        local p12_pass device_serial
        p12_pass="$(tr -d '\r\n' < "$P12_PASS_FILE")"
        device_serial="$("$adb_bin" -s "$serial" shell getprop ro.serialno | tr -d '\r\n ')"

        "$adb_bin" -s "$serial" install -r -g "$BOOT_APK"
        "$adb_bin" -s "$serial" shell "
          pm grant com.hj.foldsync.boot android.permission.WRITE_SECURE_SETTINGS
          settings put global adb_allowed_connection_time 0
          dumpsys deviceidle whitelist +com.hj.foldsync.boot >/dev/null
          cmd appops set com.hj.foldsync.boot RUN_IN_BACKGROUND allow
          cmd appops set com.hj.foldsync.boot RUN_ANY_IN_BACKGROUND allow
        "
        # Stream dedicated key & config directly over Binder FD into app filesDir (0600, zero /data/local/tmp secret files)
        "$adb_bin" -s "$serial" shell "content write --uri content://com.hj.foldsync.boot.provision/p12" < "$BOOT_P12"
        printf 'mac_ip=%s\nsync_port=%s\nshot_dir=%s\ntoken_hex=%s\np12_pass=%s\ndevice_serial=%s\n' \
          "$mac_ip" "$sync_port" "$shot_dir" "$token_hex" "$p12_pass" "$device_serial" \
          | "$adb_bin" -s "$serial" shell "content write --uri content://com.hj.foldsync.boot.provision/config"

        # Verify self-ignition live (brief settle after install so MY_PACKAGE_REPLACED job finishes first)
        sleep 2
        "$adb_bin" -s "$serial" shell "logcat -c"
        "$adb_bin" -s "$serial" shell "am broadcast -a com.hj.foldsync.boot.IGNITE -n com.hj.foldsync.boot/.ManualIgniteReceiver --ez force true"
        sleep 5
        "$adb_bin" -s "$serial" shell "logcat -d -s FoldSyncBoot" || true
      }

      cmd_recover() {
        if [ $# -lt 1 ] || [ -z "$1" ]; then
          echo "Usage: fold-sync-setup-boot recover <ip:tls_port>" >&2
          exit 2
        fi
        local target="$1"
        local adb_bin
        adb_bin="$(command -v adb)"
        ensure_build
        "$adb_bin" connect "$target"
        if [ "$("$adb_bin" -s "$target" get-state 2>/dev/null || true)" != "device" ]; then
          echo "[fold-sync-setup-boot] failed to connect to $target" >&2
          exit 1
        fi
        # Push current local fold-watch, bridge jar, and pinned scrcpy-server cleanly
        local watch_bin bridge_jar wbase bbase wh bh fp
        watch_bin="$(find "$STATE_DIR" -maxdepth 1 -type f -perm -111 -name 'fold-watch-*' ! -name '*.meta' 2>/dev/null | sort -V | tail -n 1 || true)"
        bridge_jar="$(find "$STATE_DIR" -maxdepth 1 -type f -name 'fold-clip-bridge-*.jar' 2>/dev/null | sort -V | tail -n 1 || true)"
        if [ ! -x "$watch_bin" ] || [ ! -f "$bridge_jar" ]; then
          echo "[fold-sync-setup-boot] missing local fold-watch or bridge jar in $STATE_DIR" >&2
          exit 1
        fi
        wbase="$(basename "$watch_bin")"
        bbase="$(basename "$bridge_jar")"
        wh="''${wbase#fold-watch-}"
        bh="''${bbase#fold-clip-bridge-}"
        bh="''${bh%.jar}"
        "$adb_bin" -s "$target" push "${scrcpyServer}" "/data/local/tmp/fold-sync-scrcpy-${scrcpyServerVer}.jar.tmp" >/dev/null
        "$adb_bin" -s "$target" push "$bridge_jar" "/data/local/tmp/''${bbase}.tmp" >/dev/null
        "$adb_bin" -s "$target" push "$watch_bin" "/data/local/tmp/''${wbase}.tmp" >/dev/null
        fp="$("$adb_bin" -s "$target" shell getprop ro.build.fingerprint | tr -d '\r\n')"
        "$adb_bin" -s "$target" shell "
          chmod 444 '/data/local/tmp/fold-sync-scrcpy-${scrcpyServerVer}.jar.tmp' '/data/local/tmp/''${bbase}.tmp'
          chmod 755 '/data/local/tmp/''${wbase}.tmp'
          mv -f '/data/local/tmp/fold-sync-scrcpy-${scrcpyServerVer}.jar.tmp' '/data/local/tmp/fold-sync-scrcpy-${scrcpyServerVer}.jar'
          mv -f '/data/local/tmp/''${bbase}.tmp' '/data/local/tmp/''${bbase}'
          mv -f '/data/local/tmp/''${wbase}.tmp' '/data/local/tmp/''${wbase}'
          rm -f /data/local/tmp/fold-watch.meta.prev
        "
        printf "WATCH_BIN='/data/local/tmp/%s'\nBRIDGE_JAR='/data/local/tmp/%s'\nSCRCPY_JAR='/data/local/tmp/fold-sync-scrcpy-${scrcpyServerVer}.jar'\nVER_TAG='%s:%s:${scrcpyServerVer}'\nBUILD_FP='%s'\n" \
          "$wbase" "$bbase" "$wh" "$bh" "$fp" \
          | "$adb_bin" -s "$target" shell "cat > /data/local/tmp/fold-watch.meta && chmod 644 /data/local/tmp/fold-watch.meta"
        cmd_install "$target"
        "$adb_bin" disconnect "$target" >/dev/null 2>&1 || true
      }

      cmd_lock_5555() {
        local serial adb_bin
        serial="$(resolve_serial "''${1:-}")"
        adb_bin="$(command -v adb)"
        if [ -f "$ENV_FILE" ]; then
          if grep -q '^FOLD_ADB_BOOTSTRAP=' "$ENV_FILE"; then
            sed -i.bak 's/^FOLD_ADB_BOOTSTRAP=.*/FOLD_ADB_BOOTSTRAP=0/' "$ENV_FILE"
            rm -f "$ENV_FILE.bak"
          else
            printf '\nFOLD_ADB_BOOTSTRAP=0\n' >> "$ENV_FILE"
          fi
          chmod 600 "$ENV_FILE"
        fi
        # Trigger delayed self-ignition in FoldSyncBoot's own app cgroup BEFORE adb usb restarts adbd,
        # so fold-watch comes back up automatically ~4s after port 5555 closes.
        "$adb_bin" -s "$serial" shell \
          "am broadcast -a com.hj.foldsync.boot.IGNITE -n com.hj.foldsync.boot/.ManualIgniteReceiver --ez force true --ei delaySec 4" \
          >/dev/null 2>&1 || true
        "$adb_bin" -s "$serial" usb || true
        "$adb_bin" disconnect "$serial" >/dev/null 2>&1 || true
        echo "[fold-sync-setup-boot] port 5555 closed, FOLD_ADB_BOOTSTRAP=0 saved, and delayed self-ignition queued"
      }

      case "''${1:-}" in
        build) shift; ensure_build "$@" ;;
        pair) shift; cmd_pair "$@" ;;
        install) shift; cmd_install "$@" ;;
        recover) shift; cmd_recover "$@" ;;
        lock-5555) shift; cmd_lock_5555 "$@" ;;
        -h|--help|"") usage ;;
        *) usage >&2; exit 2 ;;
      esac
    '';
  };

  commonEnv = {
    HOME = homeDir;
    PATH = lib.concatStringsSep ":" [
      "${homeDir}/.local/bin"
      "/opt/homebrew/bin"
      "/etc/profiles/per-user/${config.home.username}/bin"
      "/run/current-system/sw/bin"
      "/usr/bin"
      "/bin"
    ];
  };
in
lib.mkIf pkgs.stdenv.hostPlatform.isDarwin {
  home.packages = [ setupBoot ];

  launchd.agents.fold-sync = {
    enable = true;
    config = {
      Label = "com.hj.fold-sync";
      ProgramArguments = [ "${launcher}/bin/fold-sync-launch" ];
      EnvironmentVariables = commonEnv;
      StandardOutPath = logFile;
      StandardErrorPath = logFile;
      KeepAlive = {
        SuccessfulExit = false;
      };
      ThrottleInterval = 5;
      RunAtLoad = true;
      ProcessType = "Background";
      LimitLoadToSessionType = [ "Aqua" ];
    };
  };
}
