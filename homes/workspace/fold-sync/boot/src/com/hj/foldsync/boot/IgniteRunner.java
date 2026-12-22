package com.hj.foldsync.boot;

import android.content.Context;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.provider.Settings;
import android.util.Log;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.NetworkInterface;
import java.nio.charset.StandardCharsets;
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

/**
 * Self-ignition engine for fold-sync v3-nano.
 *
 * On new device boot (when connected to a trusted Wi-Fi network):
 *   1. Enables wireless debugging (Settings.Global.adb_wifi_enabled = 1) via WRITE_SECURE_SETTINGS.
 *   2. Discovers THIS device's _adb-tls-connect._tcp port via NsdManager (filtered strictly by
 *      local device IPv4 addresses so neighboring phones on shared Wi-Fi are ignored).
 *   3. Connects via TLS 1.3 mTLS to 127.0.0.1:<tlsPort> with the dedicated paired RSA key.
 *   4. Launches /data/local/tmp/fold-watch --daemon as shell (uid 2000), streaming the 32B HMAC
 *      token over exec: stdin (never touching /data/local/tmp or command-line argv).
 *   5. Immediately disables adb_wifi_enabled = 0 and exits so app memory returns to 0 KB.
 */
final class IgniteRunner {
    private static final String TAG = "FoldSyncBoot";

    private static synchronized boolean isAlreadyIgnitedForBoot(Context ctx, int bootCount) {
        File st = new File(ctx.getFilesDir(), "state.properties");
        if (!st.isFile()) return false;
        Properties p = new Properties();
        try (FileInputStream fis = new FileInputStream(st)) {
            p.load(fis);
            return Integer.parseInt(p.getProperty("boot_count", "-1")) == bootCount;
        } catch (Exception e) {
            return false;
        }
    }

    private static synchronized void markIgnitedForBoot(Context ctx, int bootCount) {
        File st = new File(ctx.getFilesDir(), "state.properties");
        Properties p = new Properties();
        p.setProperty("boot_count", String.valueOf(bootCount));
        try (FileOutputStream fos = new FileOutputStream(st)) {
            p.store(fos, null);
        } catch (Exception e) {
            Log.w(TAG, "failed to store boot_count", e);
        }
    }

    private static Set<String> getLocalIpv4Addresses() {
        Set<String> out = new HashSet<>();
        out.add("127.0.0.1");
        try {
            Enumeration<NetworkInterface> nis = NetworkInterface.getNetworkInterfaces();
            while (nis != null && nis.hasMoreElements()) {
                NetworkInterface ni = nis.nextElement();
                if (!ni.isUp()) continue;
                Enumeration<InetAddress> addrs = ni.getInetAddresses();
                while (addrs.hasMoreElements()) {
                    InetAddress a = addrs.nextElement();
                    if (a instanceof Inet4Address) {
                        out.add(a.getHostAddress());
                    }
                }
            }
        } catch (Exception e) {
            Log.w(TAG, "failed to enumerate local IPs", e);
        }
        return out;
    }

    private static int discoverLocalAdbTlsPort(Context ctx, Set<String> localIps, int timeoutSec) {
        NsdManager nsd = (NsdManager) ctx.getSystemService(Context.NSD_SERVICE);
        if (nsd == null) return -1;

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
                NsdManager.ServiceInfoCallback cb = new NsdManager.ServiceInfoCallback() {
                    @Override public void onServiceInfoCallbackRegistrationFailed(int err) {}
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

    /**
     * Runs self-ignition. Returns true if fold-watch is running (or already ignited for this boot),
     * false if retry is needed (e.g. untrusted Wi-Fi or transient error).
     */
    static synchronized boolean ignite(Context ctx, boolean force) {
        int bootCount = Settings.Global.getInt(ctx.getContentResolver(), Settings.Global.BOOT_COUNT, 0);
        if (!force && isAlreadyIgnitedForBoot(ctx, bootCount)) {
            Log.i(TAG, "already ignited for boot_count=" + bootCount + ", skipping");
            return true;
        }

        File p12File = new File(ctx.getFilesDir(), "client.p12");
        File cfgFile = new File(ctx.getFilesDir(), "boot.properties");
        if (!p12File.isFile() || !cfgFile.isFile()) {
            Log.w(TAG, "not provisioned yet (missing client.p12 or boot.properties)");
            return true; // don't spin JobScheduler before provisioning
        }

        Properties cfg = new Properties();
        try (FileInputStream fis = new FileInputStream(cfgFile)) {
            cfg.load(fis);
        } catch (Exception e) {
            Log.e(TAG, "failed to load boot.properties", e);
            return false;
        }

        String macIp = cfg.getProperty("mac_ip", "").trim();
        String portStr = cfg.getProperty("sync_port", "49876").trim();
        String shotDir = cfg.getProperty("shot_dir", "/sdcard/DCIM/Screenshots").trim();
        String tokenHex = cfg.getProperty("token_hex", "").trim();
        String p12Pass = cfg.getProperty("p12_pass", "").trim();
        if (macIp.isEmpty() || tokenHex.length() != 64 || p12Pass.isEmpty()) {
            Log.e(TAG, "invalid boot.properties (missing mac_ip, 64-hex token, or p12_pass)");
            return true;
        }

        boolean toggledOn = false;
        try {
            // Enable wireless debugging temporarily (works silently on trusted Wi-Fi networks).
            boolean ok = Settings.Global.putInt(ctx.getContentResolver(), "adb_wifi_enabled", 1);
            if (!ok) {
                Log.e(TAG, "failed to set adb_wifi_enabled=1 (missing WRITE_SECURE_SETTINGS?)");
                return false;
            }
            toggledOn = true;

            // Give adbd a moment to bind and advertise mDNS.
            Thread.sleep(1000);

            Set<String> localIps = getLocalIpv4Addresses();
            int tlsPort = discoverLocalAdbTlsPort(ctx, localIps, 8);
            if (tlsPort <= 0) {
                Log.w(TAG, "no local _adb-tls-connect._tcp found (untrusted Wi-Fi or Wi-Fi off)");
                return false;
            }

            // Launch latest fold-watch (reading /data/local/tmp/fold-watch.meta maintained by OTA,
            // falling back to glob discovery + dynamic probe if needed).
            String cmd =
                "set -e; "
                + "META=/data/local/tmp/fold-watch.meta; "
                + "if [ -r \"$META\" ]; then . \"$META\"; fi; "
                + "[ -x \"${WATCH_BIN:-}\" ] || WATCH_BIN=$(ls -1t /data/local/tmp/fold-watch-* 2>/dev/null | grep -v '\\.meta$' | grep -v '\\.pid$' | head -n 1); "
                + "[ -f \"${BRIDGE_JAR:-}\" ] || BRIDGE_JAR=$(ls -1t /data/local/tmp/fold-clip-bridge-*.jar 2>/dev/null | head -n 1); "
                + "[ -f \"${SCRCPY_JAR:-}\" ] || SCRCPY_JAR=$(ls -1t /data/local/tmp/fold-sync-scrcpy-*.jar 2>/dev/null | head -n 1); "
                + "if [ ! -x \"$WATCH_BIN\" ] || [ ! -f \"$BRIDGE_JAR\" ] || [ ! -f \"$SCRCPY_JAR\" ]; then echo MISSING_BINS; exit 3; fi; "
                + "if [ -z \"${TX_ADD:-}\" ] || [ -z \"${TX_ARGS:-}\" ]; then "
                + "  P=$(CLASSPATH=\"$SCRCPY_JAR:$BRIDGE_JAR\" app_process -Xms2m -Xmx32m / FoldClipBridge probe | grep 'PROBE_OK ' | head -n 1); "
                + "  TX_ADD=$(echo \"$P\" | awk '{print $2}'); TX_ARGS=$(echo \"$P\" | awk '{print $3}'); "
                + "fi; "
                + "[ -n \"${TX_ADD:-}\" ] || TX_ADD=7; [ -n \"${TX_ARGS:-}\" ] || TX_ARGS=5; "
                + "if [ -z \"${VER_TAG:-}\" ]; then "
                + "  WH=$(basename \"$WATCH_BIN\" | sed 's/^fold-watch-//'); "
                + "  BH=$(basename \"$BRIDGE_JAR\" | sed 's/^fold-clip-bridge-//; s/\\.jar$//'); "
                + "  VER_TAG=\"${WH}:${BH}\"; "
                + "fi; "
                + "exec \"$WATCH_BIN\" "
                + shellQuote(macIp) + " " + shellQuote(portStr) + " " + shellQuote(shotDir)
                + " \"$SCRCPY_JAR\" \"$BRIDGE_JAR\" /data/local/tmp/fold_sync_last_uri"
                + " \"$TX_ADD\" \"$TX_ARGS\" \"$VER_TAG\" --daemon";

            byte[] stdinBytes = (tokenHex + "\n").getBytes(StandardCharsets.UTF_8);
            char[] passChars = p12Pass.toCharArray();
            String out;
            try {
                out = AdbTlsClient.execLocal(p12File, passChars, tlsPort, cmd, stdinBytes);
            } finally {
                Arrays.fill(stdinBytes, (byte) 0);
                Arrays.fill(passChars, '\0');
            }

            if (out.contains("STARTED ")) {
                Log.i(TAG, "ignited fold-watch successfully (" + out + ")");
                markIgnitedForBoot(ctx, bootCount);
                return true;
            } else {
                Log.e(TAG, "ignition command did not report STARTED: " + out);
                return false;
            }
        } catch (Throwable t) {
            Log.e(TAG, "ignition failed: " + t.getMessage(), t);
            return false;
        } finally {
            if (toggledOn) {
                try {
                    Settings.Global.putInt(ctx.getContentResolver(), "adb_wifi_enabled", 0);
                    Log.i(TAG, "closed adb_wifi_enabled=0");
                } catch (Throwable ignored) {}
            }
        }
    }
}
