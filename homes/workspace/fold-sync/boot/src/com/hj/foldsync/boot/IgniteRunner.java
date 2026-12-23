package com.hj.foldsync.boot;

import android.content.ComponentName;
import android.content.Context;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.provider.Settings;
import android.service.quicksettings.TileService;
import android.util.Log;
import java.io.DataInputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.NetworkInterface;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.Enumeration;
import java.util.HashSet;
import java.util.List;
import java.util.Properties;
import java.util.Set;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.Executor;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;

/**
 * Hardened self-ignition & authenticated health-check engine (C1/H1/H2/H4/M8/M9).
 *
 * Key invariants:
 *   - ON mode: Keeps USB debugging (adb_enabled=1) and wireless debugging (adb_wifi_enabled=1)
 *         enabled by default; detects untrusted Wi-Fi (adb_wifi_enabled bounces back to 0) and
 *         caches that Network handle so untrusted café Wi-Fi never spams permission dialogs.
 *   - OFF mode (FoldSync tile): Pauses all watchdog jobs and disables both adb_wifi_enabled=0
 *         and adb_enabled=0 (stopping adbd + fold-watch) while leaving Developer options intact.
 *   - H1+M9: Filters NSD by service name prefix "adb-<device_serial>-" BEFORE registering
 *         any callback (1 callback instead of 15+ on office Wi-Fi, never hits NSD's 10-slot
 *         limit), excludes 127.0.0.1 from localIps, and proves the connected peer holds real
 *         shell privilege via Settings.Global challenge-response BEFORE sending the HMAC token.
 *   - M8: Loopback health probe (127.0.0.1:49877) verifies HMAC-SHA256(token, "hlth" || nonce).
 *   - H4+C1: Checks ro.build.fingerprint (forces probe on OS update, no 7/5 fallback) and
 *         verifies post-ignition health with automatic A/B rollback to fold-watch.meta.prev.
 */
final class IgniteRunner {
    private static final String TAG = "FoldSyncBoot";
    private static final int HEALTH_PORT = 49877;
    private static final String CHAL_SETTING = "fold_sync_adb_chal";

    enum Result {
        OK,
        PAUSED,
        UNTRUSTED_WIFI,
        RETRY
    }

    private static final SecureRandom RNG = new SecureRandom();
    private static volatile long lastUntrustedNetHandle = -1L;

    static boolean isPaused(Context ctx) {
        return new File(ctx.getFilesDir(), "user_paused").exists();
    }

    private static void setPaused(Context ctx, boolean paused) {
        File marker = new File(ctx.getFilesDir(), "user_paused");
        if (paused) {
            try (FileOutputStream fos = new FileOutputStream(marker)) {
                fos.write('1');
                fos.getFD().sync();
            } catch (IOException e) {
                Log.w(TAG, "failed to write user_paused marker", e);
            }
        } else {
            marker.delete();
        }
    }

    static void requestTileRefresh(Context ctx) {
        try {
            TileService.requestListeningState(ctx, new ComponentName(ctx, FoldSyncTileService.class));
        } catch (Throwable ignored) {}
    }

    /**
     * Banking/security pause mode: pauses all watchdog jobs and turns OFF wireless debugging
     * and USB debugging (stopping adbd + fold-watch) while leaving Developer options intact.
     */
    static synchronized boolean pauseAndDisableDebugging(Context ctx) {
        setPaused(ctx, true);
        BootReceiver.cancelAllJobs(ctx);
        new File(ctx.getFilesDir(), "adb_wifi_owned").delete();

        boolean wifiOk = false;
        boolean usbOk = false;
        try {
            wifiOk = Settings.Global.putInt(ctx.getContentResolver(), "adb_wifi_enabled", 0);
        } catch (Throwable t) {
            Log.w(TAG, "failed to set adb_wifi_enabled=0", t);
        }
        try {
            usbOk = Settings.Global.putInt(ctx.getContentResolver(), Settings.Global.ADB_ENABLED, 0);
        } catch (Throwable t) {
            Log.w(TAG, "failed to set adb_enabled=0", t);
        }

        Log.i(TAG, "paused FoldSync & disabled debugging (wifi=" + wifiOk + " usb=" + usbOk + ")");
        requestTileRefresh(ctx);
        return usbOk;
    }

    /**
     * Resumes FoldSync: restores USB debugging (adb_enabled=1), enables wireless debugging
     * (adb_wifi_enabled=1) and keeps both ON by default, ignites fold-watch, and re-arms jobs.
     */
    static synchronized Result resumeAndIgnite(Context ctx) {
        setPaused(ctx, false);
        lastUntrustedNetHandle = -1L;

        boolean usbOk = false;
        try {
            usbOk = Settings.Global.putInt(ctx.getContentResolver(), Settings.Global.ADB_ENABLED, 1);
        } catch (Throwable t) {
            Log.w(TAG, "failed to restore adb_enabled=1", t);
        }
        Log.i(TAG, "resumed FoldSync debugging settings (usb=" + usbOk + ")");

        try {
            Thread.sleep(600L);
        } catch (InterruptedException ie) {
            Thread.currentThread().interrupt();
        }

        Result res = ignite(ctx, true);
        BootReceiver.ensureWatchdogJobs(ctx);
        if (res == Result.RETRY) {
            BootReceiver.scheduleImmediateJob(ctx);
        }
        requestTileRefresh(ctx);
        return res;
    }

    private static byte[] hexDecode32(String hex) {
        if (hex == null || hex.length() != 64) return null;
        byte[] out = new byte[32];
        for (int i = 0; i < 32; i++) {
            int hi = Character.digit(hex.charAt(i * 2), 16);
            int lo = Character.digit(hex.charAt(i * 2 + 1), 16);
            if (hi < 0 || lo < 0) return null;
            out[i] = (byte) ((hi << 4) | lo);
        }
        return out;
    }

    private static String randomHex16() {
        byte[] b = new byte[16];
        RNG.nextBytes(b);
        StringBuilder sb = new StringBuilder(32);
        for (byte v : b) sb.append(String.format("%02x", v & 0xff));
        return sb.toString();
    }

    private static byte[] hmacHealth(byte[] token, byte[] nonce) throws Exception {
        Mac mac = Mac.getInstance("HmacSHA256");
        mac.init(new SecretKeySpec(token, "HmacSHA256"));
        mac.update("hlth".getBytes(StandardCharsets.US_ASCII));
        mac.update(nonce);
        return mac.doFinal();
    }

    private static Properties loadBootConfig(Context ctx) {
        File cfgFile = new File(ctx.getFilesDir(), "boot.properties");
        if (!cfgFile.isFile()) return null;
        Properties cfg = new Properties();
        try (FileInputStream fis = new FileInputStream(cfgFile)) {
            cfg.load(fis);
            return cfg;
        } catch (Exception e) {
            return null;
        }
    }

    /** M8: Authenticated loopback health probe (cannot be spoofed by untrusted apps). */
    static boolean isFoldWatchAlive(Context ctx) {
        Properties cfg = loadBootConfig(ctx);
        if (cfg == null) return false;
        byte[] token = hexDecode32(cfg.getProperty("token_hex", "").trim());
        if (token == null) return false;
        try {
            return isFoldWatchAlive(token);
        } finally {
            Arrays.fill(token, (byte) 0);
        }
    }

    static boolean isFoldWatchAlive(byte[] token) {
        try (Socket s = new Socket()) {
            s.connect(new InetSocketAddress("127.0.0.1", HEALTH_PORT), 300);
            s.setSoTimeout(500);
            byte[] nonce = new byte[16];
            RNG.nextBytes(nonce);
            OutputStream out = s.getOutputStream();
            out.write(nonce);
            out.flush();
            byte[] got = new byte[32];
            new DataInputStream(s.getInputStream()).readFully(got);
            byte[] expected = hmacHealth(token, nonce);
            return MessageDigest.isEqual(got, expected);
        } catch (Exception e) {
            return false;
        }
    }

    private static long currentNetworkHandle(Context ctx) {
        try {
            ConnectivityManager cm = (ConnectivityManager) ctx.getSystemService(Context.CONNECTIVITY_SERVICE);
            Network net = cm != null ? cm.getActiveNetwork() : null;
            return net != null ? net.getNetworkHandle() : -1L;
        } catch (Exception e) {
            return -1L;
        }
    }

    private static Set<String> getNonLoopbackLocalIpv4() {
        Set<String> out = new HashSet<>();
        try {
            Enumeration<NetworkInterface> nis = NetworkInterface.getNetworkInterfaces();
            while (nis != null && nis.hasMoreElements()) {
                NetworkInterface ni = nis.nextElement();
                if (!ni.isUp() || ni.isLoopback()) continue;
                Enumeration<InetAddress> addrs = ni.getInetAddresses();
                while (addrs.hasMoreElements()) {
                    InetAddress a = addrs.nextElement();
                    if (a instanceof Inet4Address && !a.isLoopbackAddress()) {
                        out.add(a.getHostAddress());
                    }
                }
            }
        } catch (Exception e) {
            Log.w(TAG, "failed to enumerate local IPs", e);
        }
        return out;
    }

    private static int discoverLocalAdbTlsPort(Context ctx, Set<String> localIps,
                                               String deviceSerial, int timeoutSec) {
        NsdManager nsd = (NsdManager) ctx.getSystemService(Context.NSD_SERVICE);
        if (nsd == null) return -1;

        final String expectedPrefix = (deviceSerial != null && !deviceSerial.isEmpty())
                ? ("adb-" + deviceSerial + "-")
                : null;

        CountDownLatch latch = new CountDownLatch(1);
        AtomicInteger foundPort = new AtomicInteger(-1);
        Executor directExec = Runnable::run;
        List<NsdManager.ServiceInfoCallback> activeCallbacks =
                Collections.synchronizedList(new ArrayList<>());

        NsdManager.DiscoveryListener dl = new NsdManager.DiscoveryListener() {
            @Override public void onDiscoveryStarted(String regType) {}

            @Override
            public void onServiceFound(NsdServiceInfo info) {
                if (foundPort.get() > 0) return;
                String svcName = info.getServiceName();
                // H1 + M9: Filter by exact device serial BEFORE registering callback so crowded
                // office Wi-Fi (15+ Android devices) only ever registers 1 NSD callback.
                if (expectedPrefix != null && (svcName == null || !svcName.startsWith(expectedPrefix))) {
                    return;
                }
                NsdManager.ServiceInfoCallback cb = new NsdManager.ServiceInfoCallback() {
                    @Override public void onServiceInfoCallbackRegistrationFailed(int err) {
                        Log.w(TAG, "NSD callback reg failed: " + err);
                    }
                    @Override public void onServiceLost() {}
                    @Override public void onServiceInfoCallbackUnregistered() {}

                    @Override
                    public void onServiceUpdated(NsdServiceInfo si) {
                        if (foundPort.get() > 0) return;
                        int port = si.getPort();
                        if (port <= 0) return;
                        for (InetAddress addr : si.getHostAddresses()) {
                            String ip = addr.getHostAddress();
                            if (ip != null && localIps.contains(ip)) {
                                if (foundPort.compareAndSet(-1, port)) {
                                    Log.i(TAG, "matched local adbd TLS port=" + port + " (" + ip + ")");
                                    latch.countDown();
                                }
                                return;
                            }
                        }
                    }
                };
                activeCallbacks.add(cb);
                try {
                    nsd.registerServiceInfoCallback(info, directExec, cb);
                } catch (Exception e) {
                    Log.w(TAG, "registerServiceInfoCallback failed: " + e.getMessage());
                }
            }

            @Override public void onServiceLost(NsdServiceInfo info) {}
            @Override public void onDiscoveryStopped(String serviceType) {}
            @Override public void onStartDiscoveryFailed(String t, int err) { latch.countDown(); }
            @Override public void onStopDiscoveryFailed(String t, int err) {}
        };

        try {
            nsd.discoverServices("_adb-tls-connect._tcp.", NsdManager.PROTOCOL_DNS_SD, dl);
            latch.await(timeoutSec, TimeUnit.SECONDS);
        } catch (InterruptedException ie) {
            Thread.currentThread().interrupt();
        } finally {
            try { nsd.stopServiceDiscovery(dl); } catch (Exception ignored) {}
            synchronized (activeCallbacks) {
                for (NsdManager.ServiceInfoCallback cb : activeCallbacks) {
                    try { nsd.unregisterServiceInfoCallback(cb); } catch (Exception ignored) {}
                }
            }
        }
        return foundPort.get();
    }

    private static String shellQuote(String s) {
        return "'" + s.replace("'", "'\\''") + "'";
    }

    private static String buildLaunchCommand(String macIp, String portStr, String shotDir, boolean usePrev) {
        String metaFile = usePrev ? "/data/local/tmp/fold-watch.meta.prev" : "/data/local/tmp/fold-watch.meta";
        return "set -e; "
            + "META=" + metaFile + "; "
            + "if [ -r \"$META\" ]; then . \"$META\"; fi; "
            + "[ -x \"${WATCH_BIN:-}\" ] || WATCH_BIN=$(ls -1t /data/local/tmp/fold-watch-* 2>/dev/null | grep -v '\\.meta' | grep -v '\\.pid$' | head -n 1); "
            + "[ -f \"${BRIDGE_JAR:-}\" ] || BRIDGE_JAR=$(ls -1t /data/local/tmp/fold-clip-bridge-*.jar 2>/dev/null | head -n 1); "
            + "[ -f \"${SCRCPY_JAR:-}\" ] || SCRCPY_JAR=$(ls -1t /data/local/tmp/fold-sync-scrcpy-*.jar 2>/dev/null | head -n 1); "
            + "if [ ! -x \"$WATCH_BIN\" ] || [ ! -f \"$BRIDGE_JAR\" ] || [ ! -f \"$SCRCPY_JAR\" ]; then echo MISSING_BINS; exit 3; fi; "
            // H4: Force probe whenever Android ro.build.fingerprint changed; NO hardcoded 7/5 fallback!
            + "CUR_FP=$(getprop ro.build.fingerprint); "
            + "if [ -z \"${TX_ADD:-}\" ] || [ -z \"${TX_ARGS:-}\" ] || [ \"${BUILD_FP:-}\" != \"$CUR_FP\" ]; then "
            + "  P=$(CLASSPATH=\"$SCRCPY_JAR:$BRIDGE_JAR\" app_process -Xms2m -Xmx32m / FoldClipBridge probe | grep 'PROBE_OK ' | head -n 1); "
            + "  TX_ADD=$(echo \"$P\" | awk '{print $2}'); TX_ARGS=$(echo \"$P\" | awk '{print $3}'); "
            + "fi; "
            + "if [ -z \"${TX_ADD:-}\" ] || [ -z \"${TX_ARGS:-}\" ]; then echo PROBE_FAILED; exit 4; fi; "
            + "if [ -z \"${VER_TAG:-}\" ]; then "
            + "  WH=$(basename \"$WATCH_BIN\" | sed 's/^fold-watch-//'); "
            + "  BH=$(basename \"$BRIDGE_JAR\" | sed 's/^fold-clip-bridge-//; s/\\.jar$//'); "
            + "  SV=$(basename \"$SCRCPY_JAR\" | sed 's/^fold-sync-scrcpy-//; s/\\.jar$//'); "
            + "  VER_TAG=\"${WH}:${BH}:${SV}\"; "
            + "fi; "
            + "exec \"$WATCH_BIN\" "
            + shellQuote(macIp) + " " + shellQuote(portStr) + " " + shellQuote(shotDir)
            + " \"$SCRCPY_JAR\" \"$BRIDGE_JAR\" /data/local/tmp/fold_sync_last_uri"
            + " \"$TX_ADD\" \"$TX_ARGS\" \"$VER_TAG\" --daemon";
    }

    /** H1: Prove peer is real adbd(shell) via Settings.Global before transmitting HMAC token. */
    private static boolean verifyShellPeer(Context ctx, AdbTlsClient.Session session) {
        String chal = randomHex16();
        try {
            session.exec("settings put global " + CHAL_SETTING + " " + chal, null);
            String observed = Settings.Global.getString(ctx.getContentResolver(), CHAL_SETTING);
            try { Settings.Global.putString(ctx.getContentResolver(), CHAL_SETTING, ""); } catch (Throwable ignored) {}
            if (chal.equals(observed)) {
                return true;
            }
            Log.e(TAG, "SECURITY: peer failed Settings.Global shell challenge (possible spoof!)");
            return false;
        } catch (Throwable t) {
            Log.e(TAG, "shell challenge error: " + t.getMessage());
            return false;
        }
    }

    static synchronized Result ignite(Context ctx, boolean force) {
        new File(ctx.getFilesDir(), "adb_wifi_owned").delete();

        if (!force && isPaused(ctx)) {
            Log.i(TAG, "FoldSync is paused by user, skipping ignite");
            return Result.PAUSED;
        }

        File p12File = new File(ctx.getFilesDir(), "client.p12");
        Properties cfg = loadBootConfig(ctx);
        if (!p12File.isFile() || cfg == null) {
            Log.w(TAG, "not provisioned yet (missing client.p12 or boot.properties)");
            return Result.OK;
        }

        String macIp = cfg.getProperty("mac_ip", "").trim();
        String portStr = cfg.getProperty("sync_port", "49876").trim();
        String shotDir = cfg.getProperty("shot_dir", "/sdcard/DCIM/Screenshots").trim();
        String tokenHex = cfg.getProperty("token_hex", "").trim();
        String p12Pass = cfg.getProperty("p12_pass", "").trim();
        String deviceSerial = cfg.getProperty("device_serial", "").trim();
        byte[] tokenBytes = hexDecode32(tokenHex);
        if (macIp.isEmpty() || tokenBytes == null || p12Pass.isEmpty()) {
            Log.e(TAG, "invalid boot.properties");
            return Result.OK;
        }

        try {
            if (!force && isFoldWatchAlive(tokenBytes)) {
                Log.i(TAG, "fold-watch is alive (authenticated loopback), skipping");
                return Result.OK;
            }

            // H2: Skip immediately if we already detected this exact Wi-Fi connection is untrusted.
            long netHandle = currentNetworkHandle(ctx);
            if (!force && netHandle > 0 && netHandle == lastUntrustedNetHandle) {
                Log.i(TAG, "current Wi-Fi network already marked untrusted, skipping");
                return Result.UNTRUSTED_WIFI;
            }

            // Keep wireless debugging ON by default while FoldSync is active (user preference).
            int prevEnabled = Settings.Global.getInt(ctx.getContentResolver(), "adb_wifi_enabled", 0);

            try {
                if (prevEnabled != 1) {
                    boolean putOk = Settings.Global.putInt(ctx.getContentResolver(), "adb_wifi_enabled", 1);
                    if (!putOk) {
                        Log.e(TAG, "failed to set adb_wifi_enabled=1");
                        return Result.RETRY;
                    }
                    Thread.sleep(1200);

                    // H2: If Android reset adb_wifi_enabled back to 0, this Wi-Fi is untrusted!
                    int cur = Settings.Global.getInt(ctx.getContentResolver(), "adb_wifi_enabled", 0);
                    if (cur != 1) {
                        Log.w(TAG, "adb_wifi_enabled bounced back to 0 -> untrusted Wi-Fi");
                        if (netHandle > 0) lastUntrustedNetHandle = netHandle;
                        return Result.UNTRUSTED_WIFI;
                    }
                }

                Set<String> localIps = getNonLoopbackLocalIpv4();
                int tlsPort = discoverLocalAdbTlsPort(ctx, localIps, deviceSerial, 8);
                if (tlsPort <= 0) {
                    Log.w(TAG, "no local _adb-tls-connect._tcp found (serial=" + deviceSerial + ")");
                    return Result.RETRY;
                }

                char[] passChars = p12Pass.toCharArray();
                byte[] stdinBytes = (tokenHex + "\n").getBytes(StandardCharsets.UTF_8);
                boolean started = false;
                try (AdbTlsClient.Session session = AdbTlsClient.connectLocal(p12File, passChars, tlsPort)) {
                    if (!verifyShellPeer(ctx, session)) {
                        return Result.RETRY;
                    }
                    String out = session.exec(buildLaunchCommand(macIp, portStr, shotDir, false), stdinBytes);
                    if (out.contains("STARTED ")) {
                        Log.i(TAG, "ignited fold-watch successfully (" + out + ")");
                        started = true;
                    } else {
                        Log.e(TAG, "primary launch failed: " + out + "; checking A/B .prev fallback");
                        // C1: Automatic A/B rollback if new OTA binary failed initialization!
                        String prevOut = session.exec(
                                "[ -r /data/local/tmp/fold-watch.meta.prev ] && cp -f /data/local/tmp/fold-watch.meta.prev /data/local/tmp/fold-watch.meta && echo HAS_PREV || echo NO_PREV",
                                null);
                        if (prevOut.contains("HAS_PREV")) {
                            String rOut = session.exec(buildLaunchCommand(macIp, portStr, shotDir, true), stdinBytes);
                            if (rOut.contains("STARTED ")) {
                                Log.w(TAG, "rolled back and ignited previous fold-watch (" + rOut + ")");
                                started = true;
                            }
                        }
                    }
                } finally {
                    Arrays.fill(passChars, '\0');
                    Arrays.fill(stdinBytes, (byte) 0);
                }

                if (!started) return Result.RETRY;

                // C1: Confirm fold-watch is actually alive after ignition (keeping adb_wifi_enabled=1).
                Thread.sleep(500);
                if (isFoldWatchAlive(tokenBytes)) {
                    lastUntrustedNetHandle = -1L;
                    return Result.OK;
                }
                Log.w(TAG, "fold-watch not responding on health socket right after ignition");
                return Result.RETRY;
            } catch (Throwable t) {
                Log.e(TAG, "ignition failed: " + t.getMessage(), t);
                return Result.RETRY;
            }
        } finally {
            Arrays.fill(tokenBytes, (byte) 0);
        }
    }
}
