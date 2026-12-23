package com.hj.foldsync.boot;

import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.security.KeyStore;
import java.security.Principal;
import java.security.PrivateKey;
import java.security.SecureRandom;
import java.security.cert.X509Certificate;
import javax.net.ssl.KeyManager;
import javax.net.ssl.SSLContext;
import javax.net.ssl.SSLEngine;
import javax.net.ssl.SSLSocket;
import javax.net.ssl.TrustManager;
import javax.net.ssl.X509ExtendedKeyManager;
import javax.net.ssl.X509TrustManager;

/**
 * Pure-Java Android Wireless ADB (STLS + TLS 1.3 mTLS) session client.
 *
 * Exposes a reusable Session so IgniteRunner can first prove the loopback peer holds real
 * shell/system privilege (Settings.Global challenge-response, defeating H1 NSD/loopback spoofing)
 * before sending the HMAC token over the exact same authenticated TLS 1.3 connection.
 */
final class AdbTlsClient {
    private static final int A_CNXN = 0x4e584e43;
    private static final int A_STLS = 0x534c5453;
    private static final int A_OPEN = 0x4e45504f;
    private static final int A_OKAY = 0x59414b4f;
    private static final int A_CLSE = 0x45534c43;
    private static final int A_WRTE = 0x45545257;

    private static final int A_VERSION = 0x01000001;
    private static final int MAX_DATA = 1024 * 1024;

    private static final class Msg {
        int cmd;
        int arg0;
        int arg1;
        byte[] data;
    }

    private static void writeMsg(OutputStream out, int cmd, int arg0, int arg1, byte[] data)
            throws IOException {
        if (data == null) data = new byte[0];
        int sum = 0;
        for (byte b : data) sum += (b & 0xff);
        ByteBuffer hdr = ByteBuffer.allocate(24).order(ByteOrder.LITTLE_ENDIAN);
        hdr.putInt(cmd)
                .putInt(arg0)
                .putInt(arg1)
                .putInt(data.length)
                .putInt(sum)
                .putInt(cmd ^ 0xffffffff);
        out.write(hdr.array());
        if (data.length > 0) out.write(data);
        out.flush();
    }

    private static Msg readMsg(DataInputStream dis) throws IOException {
        byte[] h = new byte[24];
        dis.readFully(h);
        ByteBuffer bb = ByteBuffer.wrap(h).order(ByteOrder.LITTLE_ENDIAN);
        Msg m = new Msg();
        m.cmd = bb.getInt();
        m.arg0 = bb.getInt();
        m.arg1 = bb.getInt();
        int len = bb.getInt();
        bb.getInt(); // checksum
        bb.getInt(); // magic
        if (len < 0 || len > 4 * 1024 * 1024) {
            throw new IOException("invalid adb payload length: " + len);
        }
        m.data = new byte[len];
        if (len > 0) dis.readFully(m.data);
        return m;
    }

    static final class Session implements AutoCloseable {
        private final SSLSocket ssl;
        private final OutputStream out;
        private final DataInputStream in;
        private int nextLocalId = 1;

        private Session(SSLSocket ssl) throws IOException {
            this.ssl = ssl;
            this.out = ssl.getOutputStream();
            this.in = new DataInputStream(ssl.getInputStream());
        }

        String exec(String command, byte[] stdinData) throws IOException {
            byte[] openPayload = ("exec:" + command + "\0").getBytes(StandardCharsets.UTF_8);
            final int localId = nextLocalId++;
            writeMsg(out, A_OPEN, localId, 0, openPayload);

            ByteArrayOutputStream collected = new ByteArrayOutputStream();
            boolean stdinSent = (stdinData == null || stdinData.length == 0);
            int remoteId = -1;

            while (true) {
                Msg r = readMsg(in);
                if (r.cmd == A_OKAY) {
                    if (remoteId < 0) {
                        remoteId = r.arg0;
                        if (!stdinSent) {
                            writeMsg(out, A_WRTE, localId, remoteId, stdinData);
                            stdinSent = true;
                        }
                    }
                } else if (r.cmd == A_WRTE) {
                    collected.write(r.data);
                    writeMsg(out, A_OKAY, r.arg1, r.arg0, null);
                } else if (r.cmd == A_CLSE) {
                    writeMsg(out, A_CLSE, r.arg1, r.arg0, null);
                    break;
                }
            }
            return collected.toString(StandardCharsets.UTF_8.name()).trim();
        }

        @Override
        public void close() {
            try { ssl.close(); } catch (IOException ignored) {}
        }
    }

    static Session connectLocal(File p12File, char[] pass, int port) throws Exception {
        KeyStore ks = KeyStore.getInstance("PKCS12");
        try (FileInputStream fis = new FileInputStream(p12File)) {
            ks.load(fis, pass);
        }
        String alias = ks.aliases().nextElement();
        final PrivateKey privKey = (PrivateKey) ks.getKey(alias, pass);
        final X509Certificate cert = (X509Certificate) ks.getCertificate(alias);
        if (privKey == null || cert == null) {
            throw new IOException("missing key or cert in client.p12");
        }

        KeyManager[] km = new KeyManager[] {
            new X509ExtendedKeyManager() {
                @Override public String[] getClientAliases(String k, Principal[] i) { return new String[] { "adb" }; }
                @Override public String chooseClientAlias(String[] k, Principal[] i, Socket s) { return "adb"; }
                @Override public String chooseEngineClientAlias(String[] k, Principal[] i, SSLEngine e) { return "adb"; }
                @Override public String[] getServerAliases(String k, Principal[] i) { return null; }
                @Override public String chooseServerAlias(String k, Principal[] i, Socket s) { return null; }
                @Override public X509Certificate[] getCertificateChain(String a) { return new X509Certificate[] { cert }; }
                @Override public PrivateKey getPrivateKey(String a) { return privKey; }
            }
        };
        // Note: adbd generates an ephemeral TLS server key in memory on every start; peer
        // authenticity is proven immediately after connect via a Settings.Global shell challenge.
        TrustManager[] tm = new TrustManager[] {
            new X509TrustManager() {
                @Override public void checkClientTrusted(X509Certificate[] c, String a) {}
                @Override public void checkServerTrusted(X509Certificate[] c, String a) {}
                @Override public X509Certificate[] getAcceptedIssuers() { return new X509Certificate[0]; }
            }
        };
        SSLContext sc = SSLContext.getInstance("TLSv1.3");
        sc.init(km, tm, new SecureRandom());

        Socket raw = new Socket();
        try {
            raw.connect(new InetSocketAddress("127.0.0.1", port), 5000);
            raw.setSoTimeout(12000);
            OutputStream out = raw.getOutputStream();
            DataInputStream in = new DataInputStream(raw.getInputStream());

            byte[] banner = "host::features=cmd,shell_v2\0".getBytes(StandardCharsets.UTF_8);
            writeMsg(out, A_CNXN, A_VERSION, MAX_DATA, banner);
            Msg m = readMsg(in);
            if (m.cmd != A_STLS) {
                throw new IOException(String.format("expected A_STLS, got 0x%08x", m.cmd));
            }

            writeMsg(out, A_STLS, 0x01000000, 0, null);
            SSLSocket ssl = (SSLSocket) sc.getSocketFactory().createSocket(raw, "127.0.0.1", port, true);
            ssl.setEnabledProtocols(new String[] { "TLSv1.3" });
            ssl.startHandshake();

            Session session = new Session(ssl);
            m = readMsg(session.in);
            if (m.cmd != A_CNXN) {
                session.close();
                throw new IOException(String.format("expected A_CNXN after TLS, got 0x%08x", m.cmd));
            }
            return session;
        } catch (Exception e) {
            try { raw.close(); } catch (IOException ignored) {}
            throw e;
        }
    }
}
