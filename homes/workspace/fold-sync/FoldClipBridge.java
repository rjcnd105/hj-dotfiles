import android.content.ClipData;
import android.content.ClipDescription;
import android.content.ClipboardManager;
import android.content.ContentValues;
import android.content.Context;
import android.content.res.AssetFileDescriptor;
import android.net.Uri;
import android.os.Binder;
import android.os.Bundle;
import android.os.IBinder;
import android.os.Looper;
import android.os.ParcelFileDescriptor;
import android.os.PersistableBundle;
import android.provider.MediaStore;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.EOFException;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.Locale;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicLong;

/**
 * On-demand Scale-to-Zero Android clipboard worker for fold-sync v3-nano.
 *
 * Spawned by native fold-watch (~1 MB PSS) ONLY when clipboard activity occurs,
 * and exits automatically after <idleSec> (default 30s) of inactivity so Android
 * memory returns to ~1 MB PSS.
 *
 * Subcommands:
 *   probe
 *       Verifies reflection hooks and prints dynamic IClipboard transaction code
 *       and parameter count for native fold-watch:
 *         PROBE_OK <tx_add_listener> <arg_count>
 *   worker <lastUriStateFile> <idleSec>
 *       Binary framed request/reply over stdin/stdout (0 temp files in /data/local/tmp):
 *         [type:1B][len:4B big-endian][payload:len B]
 */
public class FoldClipBridge {
    private static final String FROM_MAC_LABEL = "fold-sync-from-mac";
    private static final String EXTRA_IS_SENSITIVE = "android.content.extra.IS_SENSITIVE";
    private static final int MAX_TEXT_BYTES = 1 * 1024 * 1024;
    private static final int MAX_IMAGE_BYTES = 15 * 1024 * 1024;
    private static final long MEDIA_TTL_MS = 30L * 60L * 1000L;

    // Wire message types matching fold-watch.c
    private static final int MSG_FOLD_TEXT  = 0x10;
    private static final int MSG_FOLD_IMG   = 0x11;
    private static final int MSG_ERR        = 0x30;
    private static final int WMSG_READ_CLIP = 0x40;
    private static final int WMSG_SET_TEXT  = 0x41;
    private static final int WMSG_SET_IMG   = 0x42;
    private static final int WMSG_NOOP      = 0x43;

    private static final IBinder PROVIDER_TOKEN = new Binder();

    private static Context ctx;
    private static ClipboardManager clipboardManager;
    private static Object activityManager;
    private static Method getContentProviderExternalMethod;
    private static Method removeContentProviderExternalMethod;

    private static String lastSentTextHash = "";
    private static String lastFromMacTextHash = "";

    public static void main(String[] args) throws Exception {
        if (args.length < 1) {
            System.err.println("Usage: FoldClipBridge probe | worker <lastUriStateFile> <idleSec>");
            System.exit(2);
        }

        Looper.prepareMainLooper();
        initContext();

        String cmd = args[0];
        if ("probe".equals(cmd)) {
            runProbe();
            System.exit(0);
        } else if ("worker".equals(cmd)) {
            if (args.length < 3) {
                System.err.println("Usage: FoldClipBridge worker <lastUriStateFile> <idleSec>");
                System.exit(2);
            }
            runWorker(args[1], Integer.parseInt(args[2]));
            System.exit(0);
        } else {
            System.err.println("Unknown command: " + cmd);
            System.exit(2);
        }
    }

    private static void initContext() throws Exception {
        Class.forName("com.genymobile.scrcpy.Workarounds")
                .getDeclaredMethod("apply")
                .invoke(null);
        ctx = (Context) Class.forName("com.genymobile.scrcpy.FakeContext")
                .getDeclaredMethod("get")
                .invoke(null);
        clipboardManager = (ClipboardManager) ctx.getSystemService(Context.CLIPBOARD_SERVICE);
        if (clipboardManager == null) {
            throw new IllegalStateException("ClipboardManager unavailable");
        }
        Class<?> smCls = Class.forName("com.genymobile.scrcpy.wrappers.ServiceManager");
        activityManager = smCls.getMethod("getActivityManager").invoke(null);
        getContentProviderExternalMethod = activityManager.getClass()
                .getMethod("getContentProviderExternal", String.class, IBinder.class);
        removeContentProviderExternalMethod = activityManager.getClass()
                .getDeclaredMethod("removeContentProviderExternal", String.class, IBinder.class);
        removeContentProviderExternalMethod.setAccessible(true);
    }

    private static void runProbe() throws Exception {
        // 1. Verify MediaStore ContentProviderProxy methods
        Object icp = acquireProvider("media");
        if (icp == null) {
            throw new IllegalStateException("Media provider unavailable");
        }
        try {
            if (findMethod(icp.getClass(), "insert", 4) == null
                    || findMethod(icp.getClass(), "openAssetFile", 4) == null
                    || findMethod(icp.getClass(), "update", 4) == null
                    || findMethod(icp.getClass(), "delete", 3) == null) {
                throw new IllegalStateException("Required ContentProviderProxy methods missing");
            }
        } finally {
            releaseProvider("media");
        }

        // 2. Dynamically inspect IClipboard.TRANSACTION_addPrimaryClipChangedListener & arity
        Class<?> stub = Class.forName("android.content.IClipboard$Stub");
        Field txField = stub.getDeclaredField("TRANSACTION_addPrimaryClipChangedListener");
        txField.setAccessible(true);
        int txCode = txField.getInt(null);

        int argCount = -1;
        for (Method m : Class.forName("android.content.IClipboard").getDeclaredMethods()) {
            if ("addPrimaryClipChangedListener".equals(m.getName())) {
                argCount = m.getParameterCount();
                break;
            }
        }
        if (argCount < 4) {
            throw new IllegalStateException("Unexpected addPrimaryClipChangedListener arity: " + argCount);
        }

        System.out.println("PROBE_OK " + txCode + " " + argCount);
        System.out.flush();
    }

    private static void runWorker(String lastUriStateFile, int idleSec) throws Exception {
        // Opportunistic TTL cleanup whenever worker wakes up.
        cleanupExpiredMedia(lastUriStateFile);

        final AtomicLong lastActivity = new AtomicLong(System.currentTimeMillis());
        ScheduledExecutorService idleWatch = Executors.newSingleThreadScheduledExecutor(r -> {
            Thread t = new Thread(r, "fold-worker-idle");
            t.setDaemon(true);
            return t;
        });
        if (idleSec > 0) {
            long idleMs = idleSec * 1000L;
            idleWatch.scheduleAtFixedRate(() -> {
                if (System.currentTimeMillis() - lastActivity.get() >= idleMs) {
                    System.exit(0);
                }
            }, 5, 5, TimeUnit.SECONDS);
        }

        DataInputStream din = new DataInputStream(new BufferedInputStream(System.in, 65536));
        DataOutputStream dout = new DataOutputStream(new BufferedOutputStream(System.out, 65536));

        // Signal READY to fold-watch
        writeFrame(dout, WMSG_NOOP, null, 0, 0);

        while (true) {
            int type;
            int len;
            try {
                type = din.readUnsignedByte();
                len = din.readInt();
            } catch (EOFException eof) {
                break;
            }
            lastActivity.set(System.currentTimeMillis());

            if (len < 0 || len > MAX_IMAGE_BYTES + 256) {
                writeErr(dout, "bad_len");
                break;
            }

            if (type == WMSG_READ_CLIP) {
                if (len > 0) skipFully(din, len);
                handleReadClip(dout);
            } else if (type == WMSG_SET_TEXT) {
                byte[] payload = new byte[len];
                din.readFully(payload);
                handleSetText(payload, dout);
            } else if (type == WMSG_SET_IMG) {
                handleSetImgStreaming(din, len, lastUriStateFile, dout);
            } else {
                if (len > 0) skipFully(din, len);
                writeFrame(dout, WMSG_NOOP, null, 0, 0);
            }
            lastActivity.set(System.currentTimeMillis());
        }
    }

    private static final class ExposedBaos extends ByteArrayOutputStream {
        ExposedBaos(int initCap) { super(initCap); }
        byte[] internalBuf() { return buf; }
    }

    private static final class ImageSlice {
        final byte[] buf;
        final int len;
        ImageSlice(byte[] buf, int len) { this.buf = buf; this.len = len; }
    }

    private static void handleReadClip(DataOutputStream dout) throws Exception {
        try {
            ClipData clip = clipboardManager.getPrimaryClip();
            if (clip == null || clip.getItemCount() == 0) {
                writeFrame(dout, WMSG_NOOP, null, 0, 0);
                return;
            }
            ClipDescription desc = clip.getDescription();
            if (desc != null) {
                if (FROM_MAC_LABEL.equals(String.valueOf(desc.getLabel()))) {
                    writeFrame(dout, WMSG_NOOP, null, 0, 0);
                    return;
                }
                if (isSensitive(desc)) {
                    writeFrame(dout, WMSG_NOOP, null, 0, 0);
                    return;
                }
            }

            boolean hasImageMime = false;
            boolean hasCandidateUriMime = false;
            boolean hasBlockedBinaryMime = false;
            if (desc != null) {
                int count = desc.getMimeTypeCount();
                if (count == 0) hasCandidateUriMime = true;
                for (int i = 0; i < count; i++) {
                    String m = desc.getMimeType(i);
                    if (m == null) continue;
                    String lower = m.toLowerCase(Locale.ROOT);
                    if (lower.startsWith("image/")) {
                        hasImageMime = true;
                    } else if (lower.equals("text/uri-list") || lower.equals("*/*")
                            || lower.equals("application/octet-stream")) {
                        hasCandidateUriMime = true;
                    } else if (lower.startsWith("video/") || lower.startsWith("audio/")
                            || lower.equals("application/pdf")) {
                        hasBlockedBinaryMime = true;
                    }
                }
            }

            ClipData.Item item = clip.getItemAt(0);
            Uri uri = item.getUri();

            if (uri != null || hasImageMime) {
                if (!hasImageMime && (hasBlockedBinaryMime || !hasCandidateUriMime)) {
                    writeFrame(dout, WMSG_NOOP, null, 0, 0);
                    return;
                }
                ImageSlice imgData = readImageBytes(uri, hasImageMime);
                if (imgData != null && imgData.len >= 12) {
                    // Frame payload: [src=0 (clip)][raw image bytes] (zero double-copy)
                    dout.writeByte(MSG_FOLD_IMG);
                    dout.writeInt(1 + imgData.len);
                    dout.writeByte(0);
                    dout.write(imgData.buf, 0, imgData.len);
                    dout.flush();
                    return;
                }
                if (hasImageMime) {
                    writeErr(dout, "img_unreadable:" + safeAuthority(uri));
                    return;
                }
            }

            CharSequence cs = item.getText();
            if (cs == null || cs.length() == 0) {
                writeFrame(dout, WMSG_NOOP, null, 0, 0);
                return;
            }
            byte[] utf8 = cs.toString().getBytes(StandardCharsets.UTF_8);
            if (utf8.length == 0 || utf8.length > MAX_TEXT_BYTES) {
                writeFrame(dout, WMSG_NOOP, null, 0, 0);
                return;
            }
            String hash = sha256Hex(utf8);
            if (hash.equals(lastFromMacTextHash) || hash.equals(lastSentTextHash)) {
                writeFrame(dout, WMSG_NOOP, null, 0, 0);
                return;
            }
            lastSentTextHash = hash;
            writeFrame(dout, MSG_FOLD_TEXT, utf8, 0, utf8.length);
        } catch (Throwable t) {
            writeErr(dout, "clip:" + shortErr(t));
        }
    }

    private static void handleSetText(byte[] utf8, DataOutputStream dout) throws Exception {
        try {
            if (utf8.length == 0 || utf8.length > MAX_TEXT_BYTES) {
                writeFrame(dout, WMSG_NOOP, null, 0, 0);
                return;
            }
            String text = new String(utf8, StandardCharsets.UTF_8);
            lastFromMacTextHash = sha256Hex(utf8);
            ClipData clip = new ClipData(
                    new ClipDescription(FROM_MAC_LABEL, new String[]{"text/plain"}),
                    new ClipData.Item(text)
            );
            clipboardManager.setPrimaryClip(clip);
            writeFrame(dout, WMSG_NOOP, null, 0, 0);
        } catch (Throwable t) {
            writeErr(dout, "set_text:" + shortErr(t));
        }
    }

    // Streams Mac image bytes directly from stdin pipe into MediaStore (IS_PENDING=1 -> 0)
    // using a 16 KB buffer — zero full-image heap buffering and zero /data/local/tmp files.
    private static void handleSetImgStreaming(DataInputStream din, int totalLen,
                                              String lastUriStateFile, DataOutputStream dout) throws Exception {
        if (totalLen < 14) {
            if (totalLen > 0) skipFully(din, totalLen);
            writeErr(dout, "set_img_short");
            return;
        }
        int mimeLen = din.readUnsignedByte();
        int remaining = totalLen - 1;
        if (mimeLen <= 0 || mimeLen > 64 || mimeLen >= remaining) {
            skipFully(din, remaining);
            writeErr(dout, "set_img_mime");
            return;
        }
        byte[] mimeBytes = new byte[mimeLen];
        din.readFully(mimeBytes);
        remaining -= mimeLen;
        String mime = new String(mimeBytes, StandardCharsets.UTF_8);
        if (!mime.startsWith("image/") || remaining < 12 || remaining > MAX_IMAGE_BYTES) {
            skipFully(din, remaining);
            writeErr(dout, "set_img_size");
            return;
        }

        // Read first 12 bytes to verify magic before touching MediaStore.
        byte[] header = new byte[12];
        din.readFully(header);
        remaining -= 12;
        if (!looksLikeImage(header, 12)) {
            skipFully(din, remaining);
            writeErr(dout, "set_img_magic");
            return;
        }

        Object icp = acquireProvider("media");
        if (icp == null) {
            skipFully(din, remaining);
            writeErr(dout, "media_null");
            return;
        }

        Uri newUri = null;
        Method deleteMethod = findMethod(icp.getClass(), "delete", 3);
        try {
            Method insertMethod = findMethod(icp.getClass(), "insert", 4);
            Method openAssetMethod = findMethod(icp.getClass(), "openAssetFile", 4);
            Method updateMethod = findMethod(icp.getClass(), "update", 4);

            String ext = "image/jpeg".equals(mime) ? "jpg" : "png";
            ContentValues cv = new ContentValues();
            cv.put(MediaStore.Images.Media.DISPLAY_NAME, "mac_clip_" + System.currentTimeMillis() + "." + ext);
            cv.put(MediaStore.Images.Media.MIME_TYPE, mime);
            cv.put(MediaStore.Images.Media.RELATIVE_PATH, "Pictures/MacClipboard");
            cv.put(MediaStore.Images.Media.IS_PENDING, 1);

            newUri = (Uri) insertMethod.invoke(
                    icp, ctx.getAttributionSource(), MediaStore.Images.Media.EXTERNAL_CONTENT_URI, cv, Bundle.EMPTY);
            if (newUri == null) {
                skipFully(din, remaining);
                writeErr(dout, "media_insert_null");
                return;
            }

            Object afdObj = openAssetMethod.invoke(icp, ctx.getAttributionSource(), newUri, "w", null);
            if (!(afdObj instanceof AssetFileDescriptor)) {
                skipFully(din, remaining);
                throw new IllegalStateException("openAssetFile_null");
            }
            try (AssetFileDescriptor wfd = (AssetFileDescriptor) afdObj;
                 OutputStream os = wfd.createOutputStream()) {
                os.write(header);
                byte[] buf = new byte[16384];
                while (remaining > 0) {
                    int toRead = Math.min(buf.length, remaining);
                    int n = din.read(buf, 0, toRead);
                    if (n < 0) throw new EOFException();
                    os.write(buf, 0, n);
                    remaining -= n;
                }
                os.flush();
            }

            ContentValues doneCv = new ContentValues();
            doneCv.put(MediaStore.Images.Media.IS_PENDING, 0);
            updateMethod.invoke(icp, ctx.getAttributionSource(), newUri, doneCv, Bundle.EMPTY);

            deletePreviousRecordedUri(icp, deleteMethod, lastUriStateFile);

            ClipData clip = new ClipData(
                    new ClipDescription(FROM_MAC_LABEL, new String[]{mime}),
                    new ClipData.Item(newUri)
            );
            clipboardManager.setPrimaryClip(clip);
            writeLastUriState(lastUriStateFile, newUri.toString(), System.currentTimeMillis());
            writeFrame(dout, WMSG_NOOP, null, 0, 0);
        } catch (Throwable t) {
            if (remaining > 0) {
                try { skipFully(din, remaining); } catch (Throwable ignored) {}
            }
            if (newUri != null && deleteMethod != null) {
                try { deleteMethod.invoke(icp, ctx.getAttributionSource(), newUri, Bundle.EMPTY); } catch (Throwable ignored) {}
            }
            writeErr(dout, "set_img:" + shortErr(t));
        } finally {
            releaseProvider("media");
        }
    }

    private static ImageSlice readImageBytes(Uri uri, boolean hasImageMime) {
        if (uri != null && "content".equals(uri.getScheme())) {
            ImageSlice fromIcp = readFromContentProvider(uri);
            if (fromIcp != null) return fromIcp;
        }
        if (uri != null && "file".equals(uri.getScheme()) && uri.getPath() != null) {
            ImageSlice fromFile = readBoundedImageFile(new File(uri.getPath()));
            if (fromFile != null) return fromFile;
        }
        if (hasImageMime) {
            return readFromSamsungClipboard();
        }
        return null;
    }

    private static ImageSlice readFromContentProvider(Uri uri) {
        String authority = stripUserPrefix(uri.getAuthority());
        if (authority == null || authority.isEmpty()) return null;
        Object icp = acquireProvider(authority);
        if (icp == null) return null;
        try {
            Method openAsset = findMethod(icp.getClass(), "openAssetFile", 4);
            if (openAsset != null) {
                try {
                    Object afdObj = openAsset.invoke(icp, ctx.getAttributionSource(), uri, "r", null);
                    if (afdObj instanceof AssetFileDescriptor) {
                        try (AssetFileDescriptor afd = (AssetFileDescriptor) afdObj;
                             InputStream is = afd.createInputStream()) {
                            ImageSlice data = readBoundedImageStream(is);
                            if (data != null) return data;
                        }
                    }
                } catch (Throwable ignored) {}
            }
            Method openTyped = findMethod(icp.getClass(), "openTypedAssetFile", 5);
            if (openTyped != null) {
                for (String mime : new String[]{"image/*", "image/jpeg", "image/png", "*/*"}) {
                    try {
                        Object afdObj = openTyped.invoke(icp, ctx.getAttributionSource(), uri, mime, Bundle.EMPTY, null);
                        if (afdObj instanceof AssetFileDescriptor) {
                            try (AssetFileDescriptor afd = (AssetFileDescriptor) afdObj;
                                 InputStream is = afd.createInputStream()) {
                                ImageSlice data = readBoundedImageStream(is);
                                if (data != null) return data;
                            }
                        }
                    } catch (Throwable ignored) {}
                }
            }
            Method openFile = findMethod(icp.getClass(), "openFile", 4);
            if (openFile != null) {
                try {
                    Object pfdObj = openFile.invoke(icp, ctx.getAttributionSource(), uri, "r", null);
                    if (pfdObj instanceof ParcelFileDescriptor) {
                        try (ParcelFileDescriptor pfd = (ParcelFileDescriptor) pfdObj;
                             FileInputStream fis = new FileInputStream(pfd.getFileDescriptor())) {
                            ImageSlice data = readBoundedImageStream(fis);
                            if (data != null) return data;
                        }
                    }
                } catch (Throwable ignored) {}
            }
        } finally {
            releaseProvider(authority);
        }
        return null;
    }

    private static ImageSlice readFromSamsungClipboard() {
        try {
            Object scm = ctx.getSystemService("semclipboard");
            if (scm == null) return null;
            Object latest = scm.getClass().getMethod("getLatestClip", int.class).invoke(scm, -1);
            if (latest == null) return null;
            String clsName = latest.getClass().getSimpleName();
            if (!clsName.contains("Image") && !clsName.contains("Uri")) return null;
            for (String mname : new String[]{"getImageFileDescriptor", "getParcelFileDescriptor"}) {
                try {
                    Object pfdObj = latest.getClass().getMethod(mname).invoke(latest);
                    if (pfdObj instanceof ParcelFileDescriptor) {
                        try (ParcelFileDescriptor pfd = (ParcelFileDescriptor) pfdObj;
                             FileInputStream fis = new FileInputStream(pfd.getFileDescriptor())) {
                            ImageSlice data = readBoundedImageStream(fis);
                            if (data != null) return data;
                        }
                    }
                } catch (Throwable ignored) {}
            }
        } catch (Throwable ignored) {}
        return null;
    }

    private static boolean isSensitive(ClipDescription desc) {
        try {
            PersistableBundle extras = desc.getExtras();
            return extras != null && extras.getBoolean(EXTRA_IS_SENSITIVE, false);
        } catch (Throwable ignored) {
            return false;
        }
    }

    private static void cleanupExpiredMedia(String lastUriStateFile) {
        File stateFile = new File(lastUriStateFile);
        if (!stateFile.isFile()) return;
        try {
            String content = readSmallTextFile(stateFile);
            if (content == null || content.isEmpty()) return;
            String[] parts = content.trim().split("\\|");
            if (parts.length < 2) return;
            String uriStr = parts[0];
            long ts = Long.parseLong(parts[1]);
            if (System.currentTimeMillis() - ts < MEDIA_TTL_MS) return;
            Object icp = acquireProvider("media");
            if (icp == null) return;
            try {
                Method deleteMethod = findMethod(icp.getClass(), "delete", 3);
                if (deleteMethod != null && uriStr.startsWith("content://media/")) {
                    deleteMethod.invoke(icp, ctx.getAttributionSource(), Uri.parse(uriStr), Bundle.EMPTY);
                }
                stateFile.delete();
            } finally {
                releaseProvider("media");
            }
        } catch (Throwable ignored) {}
    }

    private static void deletePreviousRecordedUri(Object icp, Method deleteMethod, String lastUriStateFile) {
        if (deleteMethod == null) return;
        File stateFile = new File(lastUriStateFile);
        if (!stateFile.isFile()) return;
        try {
            String content = readSmallTextFile(stateFile);
            if (content == null) return;
            String uriStr = content.trim().split("\\|")[0];
            if (uriStr.startsWith("content://media/")) {
                deleteMethod.invoke(icp, ctx.getAttributionSource(), Uri.parse(uriStr), Bundle.EMPTY);
            }
        } catch (Throwable ignored) {}
    }

    private static void writeLastUriState(String path, String uriStr, long ts) {
        try (FileOutputStream fos = new FileOutputStream(new File(path))) {
            fos.write((uriStr + "|" + ts + "\n").getBytes(StandardCharsets.UTF_8));
        } catch (Throwable ignored) {}
    }

    private static Object acquireProvider(String authority) {
        try {
            return getContentProviderExternalMethod.invoke(activityManager, authority, PROVIDER_TOKEN);
        } catch (Throwable t) {
            return null;
        }
    }

    private static void releaseProvider(String authority) {
        try {
            removeContentProviderExternalMethod.invoke(activityManager, authority, PROVIDER_TOKEN);
        } catch (Throwable ignored) {}
    }

    private static Method findMethod(Class<?> cls, String name, int paramCount) {
        for (Method m : cls.getMethods()) {
            if (m.getName().equals(name) && m.getParameterCount() == paramCount) return m;
        }
        return null;
    }

    private static ImageSlice readBoundedImageFile(File f) {
        if (!f.isFile() || !f.canRead()) return null;
        try (FileInputStream fis = new FileInputStream(f)) {
            return readBoundedImageStream(fis);
        } catch (Throwable t) {
            return null;
        }
    }

    private static ImageSlice readBoundedImageStream(InputStream is) throws Exception {
        if (is == null) return null;
        byte[] buf = new byte[16384];
        byte[] header = new byte[12];
        int headerRead = 0;
        ExposedBaos bos = new ExposedBaos(65536);
        int total = 0;
        int n;
        while ((n = is.read(buf)) > 0) {
            if (headerRead < 12) {
                int copy = Math.min(12 - headerRead, n);
                System.arraycopy(buf, 0, header, headerRead, copy);
                headerRead += copy;
                if (headerRead == 12 && !looksLikeImage(header, 12)) return null;
            }
            total += n;
            if (total > MAX_IMAGE_BYTES) return null;
            bos.write(buf, 0, n);
        }
        if (total < 12 || !looksLikeImage(header, headerRead)) return null;
        return new ImageSlice(bos.internalBuf(), bos.size());
    }

    private static String readSmallTextFile(File f) {
        try (FileInputStream fis = new FileInputStream(f)) {
            byte[] buf = new byte[1024];
            int n = fis.read(buf);
            return (n > 0) ? new String(buf, 0, n, StandardCharsets.UTF_8) : null;
        } catch (Throwable t) {
            return null;
        }
    }

    private static boolean looksLikeImage(byte[] b, int len) {
        if (len < 12) return false;
        if ((b[0] & 0xFF) == 0x89 && b[1] == 'P' && b[2] == 'N' && b[3] == 'G') return true;
        if ((b[0] & 0xFF) == 0xFF && (b[1] & 0xFF) == 0xD8 && (b[2] & 0xFF) == 0xFF) return true;
        if (b[0] == 'G' && b[1] == 'I' && b[2] == 'F' && b[3] == '8') return true;
        if (b[0] == 'R' && b[1] == 'I' && b[2] == 'F' && b[3] == 'F'
                && b[8] == 'W' && b[9] == 'E' && b[10] == 'B' && b[11] == 'P') return true;
        return false;
    }

    private static void skipFully(DataInputStream din, int count) throws Exception {
        int rem = count;
        byte[] trash = new byte[4096];
        while (rem > 0) {
            int n = din.read(trash, 0, Math.min(trash.length, rem));
            if (n < 0) throw new EOFException();
            rem -= n;
        }
    }

    private static void writeFrame(DataOutputStream dout, int type, byte[] data, int off, int len) throws Exception {
        dout.writeByte(type);
        dout.writeInt(len);
        if (len > 0 && data != null) dout.write(data, off, len);
        dout.flush();
    }

    private static void writeErr(DataOutputStream dout, String msg) throws Exception {
        byte[] b = msg.getBytes(StandardCharsets.UTF_8);
        writeFrame(dout, MSG_ERR, b, 0, b.length);
    }

    private static String stripUserPrefix(String authority) {
        if (authority == null) return null;
        int at = authority.indexOf('@');
        return (at >= 0) ? authority.substring(at + 1) : authority;
    }

    private static String safeAuthority(Uri uri) {
        if (uri == null) return "none";
        String auth = stripUserPrefix(uri.getAuthority());
        return (auth == null || auth.isEmpty()) ? "unknown" : auth;
    }

    private static String shortErr(Throwable t) {
        Throwable c = (t.getCause() != null) ? t.getCause() : t;
        return c.getClass().getSimpleName();
    }

    private static String sha256Hex(byte[] data) throws Exception {
        MessageDigest md = MessageDigest.getInstance("SHA-256");
        byte[] digest = md.digest(data);
        StringBuilder sb = new StringBuilder(digest.length * 2);
        for (byte x : digest) sb.append(String.format("%02x", x & 0xFF));
        return sb.toString();
    }
}
