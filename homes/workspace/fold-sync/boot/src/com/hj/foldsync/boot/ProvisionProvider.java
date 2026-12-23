package com.hj.foldsync.boot;

import android.content.ContentProvider;
import android.content.ContentValues;
import android.database.Cursor;
import android.net.Uri;
import android.os.Binder;
import android.os.ParcelFileDescriptor;
import android.os.Process;
import java.io.File;
import java.io.FileNotFoundException;

/**
 * Write-only provisioning provider restricted strictly to shell (uid 2000) or root (uid 0).
 * Streams dedicated client.p12 and boot.properties directly over Binder FD into private
 * app filesDir (0600) without ever writing secrets to /data/local/tmp or CLI args.
 */
public class ProvisionProvider extends ContentProvider {
    @Override
    public boolean onCreate() {
        return true;
    }

    @Override
    public ParcelFileDescriptor openFile(Uri uri, String mode) throws FileNotFoundException {
        int caller = Binder.getCallingUid();
        if (caller != Process.SHELL_UID && caller != Process.ROOT_UID) {
            throw new SecurityException("shell/root only");
        }
        if (mode == null || !mode.contains("w")) {
            throw new SecurityException("write-only provider");
        }
        String path = uri != null ? uri.getLastPathSegment() : null;
        String fileName;
        if ("p12".equals(path)) {
            fileName = "client.p12";
        } else if ("config".equals(path)) {
            fileName = "boot.properties";
        } else {
            throw new FileNotFoundException("unsupported provisioning target: " + path);
        }
        File target = new File(getContext().getFilesDir(), fileName);
        int pfdMode = ParcelFileDescriptor.MODE_CREATE
                | ParcelFileDescriptor.MODE_TRUNCATE
                | ParcelFileDescriptor.MODE_WRITE_ONLY;
        ParcelFileDescriptor pfd = ParcelFileDescriptor.open(target, pfdMode);
        target.setReadable(false, false);
        target.setReadable(true, true);
        target.setWritable(false, false);
        target.setWritable(true, true);
        return pfd;
    }

    @Override public Cursor query(Uri u, String[] p, String s, String[] sa, String so) { return null; }
    @Override public String getType(Uri u) { return "application/octet-stream"; }
    @Override public Uri insert(Uri u, ContentValues v) { return null; }
    @Override public int delete(Uri u, String s, String[] sa) { return 0; }
    @Override public int update(Uri u, ContentValues v, String s, String[] sa) { return 0; }
}
