package com.santosh.androidfilesync.helper;

import android.content.ContentProvider;
import android.content.ContentValues;
import android.database.Cursor;
import android.database.MatrixCursor;
import android.media.MediaScannerConnection;
import android.net.Uri;
import android.os.Binder;
import android.os.Bundle;
import android.os.Environment;
import android.os.Handler;
import android.os.Looper;
import android.os.ParcelFileDescriptor;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileNotFoundException;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.util.List;

/**
 * File access for adb on firmware that denies adb's shell user its storage mount.
 *
 * <p>Paths travel percent-encoded (android.net.Uri.encode) so they never need
 * shell quoting and can't break the `content` tool's "key=value, " output.
 *
 * <ul>
 *   <li>{@code content query --uri content://AUTH/list/<path>}: rows of
 *       n (encoded name), d (1 = directory), s (size), m (mtime ms)</li>
 *   <li>{@code content read|write --uri content://AUTH/file/<path>}: file bytes</li>
 *   <li>{@code content call --uri content://AUTH --method <m> --arg <args>}:
 *       ping, stat, mkdir, delete, rename, copy, size. Two paths are separated
 *       by a space. The result always has ok=true|false and, on failure, error.</li>
 * </ul>
 */
public final class StorageProvider extends ContentProvider {
    /** Bump with android:versionCode so the Mac app reinstalls older helpers. */
    static final int VERSION = 1;

    private static final int ROOT_UID = 0;
    private static final int SHELL_UID = 2000;

    @Override
    public boolean onCreate() {
        return true;
    }

    /** All-files access would otherwise be open to every installed app. */
    private static void enforceCaller() {
        int uid = Binder.getCallingUid();
        if (uid != SHELL_UID && uid != ROOT_UID) {
            throw new SecurityException("Only adb may use this provider");
        }
    }

    private static File checked(String path) {
        if (path == null || !path.startsWith("/")) {
            throw new IllegalArgumentException("Path must be absolute");
        }
        for (String part : path.split("/")) {
            if (part.equals("..")) throw new IllegalArgumentException("Path must not contain ..");
        }
        return new File(path);
    }

    private static File fileFrom(Uri uri, String kind) {
        List<String> segments = uri.getPathSegments();
        if (segments.size() != 2 || !segments.get(0).equals(kind)) {
            throw new IllegalArgumentException("Unsupported uri");
        }
        return checked(segments.get(1)); // getPathSegments() already decodes.
    }

    @Override
    public Cursor query(Uri uri, String[] projection, String selection,
                        String[] selectionArgs, String sortOrder) {
        enforceCaller();
        File dir = fileFrom(uri, "list");
        File[] children = dir.listFiles();
        if (children == null) {
            throw new IllegalStateException(dir.exists()
                    ? (dir.isDirectory() ? "Permission denied" : "Not a directory")
                    : "No such file or directory");
        }
        MatrixCursor cursor = new MatrixCursor(new String[] {"n", "d", "s", "m"}, children.length);
        for (File child : children) {
            boolean directory = child.isDirectory();
            cursor.addRow(new Object[] {
                    Uri.encode(child.getName()), directory ? 1 : 0,
                    directory ? 0L : child.length(), child.lastModified()});
        }
        return cursor;
    }

    @Override
    public ParcelFileDescriptor openFile(Uri uri, String mode) throws FileNotFoundException {
        enforceCaller();
        final File file = fileFrom(uri, "file");
        if (mode.indexOf('w') < 0) {
            return ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY);
        }
        File parent = file.getParentFile();
        if (parent != null && !parent.isDirectory() && !parent.mkdirs()) {
            throw new FileNotFoundException("Cannot create folder " + parent);
        }
        // `content write` asks for "w", which does not truncate on every release.
        int flags = ParcelFileDescriptor.MODE_WRITE_ONLY | ParcelFileDescriptor.MODE_CREATE
                | ParcelFileDescriptor.MODE_TRUNCATE;
        try {
            return ParcelFileDescriptor.open(file, flags, new Handler(Looper.getMainLooper()),
                    new ParcelFileDescriptor.OnCloseListener() {
                        @Override
                        public void onClose(IOException e) {
                            scan(file);
                        }
                    });
        } catch (IOException e) {
            throw new FileNotFoundException(e.getMessage());
        }
    }

    @Override
    public Bundle call(String method, String arg, Bundle extras) {
        enforceCaller();
        Bundle result = new Bundle();
        try {
            switch (method) {
                case "ping":
                    ping(result);
                    break;
                case "stat":
                    stat(checked(Uri.decode(arg)), result);
                    break;
                case "mkdir":
                    mkdir(checked(Uri.decode(arg)));
                    break;
                case "delete":
                    delete(checked(Uri.decode(arg)));
                    break;
                case "rename": {
                    File[] pair = pair(arg);
                    rename(pair[0], pair[1]);
                    break;
                }
                case "copy": {
                    File[] pair = pair(arg);
                    if (pair[1].exists()) throw new IOException("File exists");
                    copy(pair[0], pair[1]);
                    scan(pair[1]);
                    break;
                }
                case "size":
                    result.putLong("size", size(checked(Uri.decode(arg))));
                    break;
                default:
                    throw new IllegalArgumentException("Unknown method " + method);
            }
            result.putBoolean("ok", true);
        } catch (Exception e) {
            result.putBoolean("ok", false);
            String message = e.getMessage();
            result.putString("error", Uri.encode(message == null ? e.getClass().getSimpleName() : message));
        }
        return result;
    }

    private void ping(Bundle result) {
        File root = Environment.getExternalStorageDirectory();
        result.putInt("version", VERSION);
        result.putString("root", Uri.encode(root.getAbsolutePath()));
        result.putBoolean("readable", root.list() != null);
        boolean writable = false;
        try {
            File probe = File.createTempFile(".afs-helper-", ".tmp", root);
            writable = probe.delete();
        } catch (IOException ignored) {
            // Reported as writable=false.
        }
        result.putBoolean("writable", writable);
    }

    private static void stat(File file, Bundle result) {
        boolean exists = file.exists();
        result.putBoolean("exists", exists);
        if (!exists) return;
        boolean directory = file.isDirectory();
        result.putBoolean("dir", directory);
        result.putLong("s", directory ? 0L : file.length());
        result.putLong("m", file.lastModified());
    }

    private void mkdir(File dir) throws IOException {
        if (dir.isDirectory()) return;
        if (dir.exists()) throw new IOException("File exists");
        if (!dir.mkdirs()) throw new IOException("Permission denied");
        scan(dir);
    }

    private void delete(File file) throws IOException {
        if (!file.exists()) return;
        deleteRecursively(file);
        scan(file);
    }

    private static void deleteRecursively(File file) throws IOException {
        File[] children = file.isDirectory() ? file.listFiles() : null;
        if (children != null) {
            for (File child : children) deleteRecursively(child);
        }
        if (!file.delete() && file.exists()) throw new IOException("Permission denied: " + file);
    }

    private void rename(File from, File to) throws IOException {
        if (!from.exists()) throw new IOException("No such file or directory");
        if (to.exists()) throw new IOException("File exists");
        File parent = to.getParentFile();
        if (parent != null && !parent.isDirectory() && !parent.mkdirs()) {
            throw new IOException("Permission denied");
        }
        if (!from.renameTo(to)) {
            // Different volumes: copy, then remove the original.
            copy(from, to);
            deleteRecursively(from);
        }
        scan(from);
        scan(to);
    }

    private static void copy(File from, File to) throws IOException {
        if (from.isDirectory()) {
            if (!to.isDirectory() && !to.mkdirs()) throw new IOException("Permission denied");
            File[] children = from.listFiles();
            if (children == null) throw new IOException("Permission denied");
            for (File child : children) copy(child, new File(to, child.getName()));
            return;
        }
        InputStream in = new FileInputStream(from);
        try {
            OutputStream out = new FileOutputStream(to);
            try {
                byte[] buffer = new byte[1 << 16];
                int read;
                while ((read = in.read(buffer)) != -1) out.write(buffer, 0, read);
            } finally {
                out.close();
            }
        } finally {
            in.close();
        }
        to.setLastModified(from.lastModified());
    }

    private static long size(File file) {
        if (!file.isDirectory()) return file.length();
        long total = 0;
        File[] children = file.listFiles();
        if (children != null) {
            for (File child : children) total += size(child);
        }
        return total;
    }

    private static File[] pair(String arg) {
        int space = arg == null ? -1 : arg.indexOf(' ');
        if (space < 0) throw new IllegalArgumentException("Expected two paths");
        return new File[] {
                checked(Uri.decode(arg.substring(0, space))),
                checked(Uri.decode(arg.substring(space + 1)))};
    }

    /** Keep MediaStore (galleries, MTP) in step with changes made through adb. */
    private void scan(File file) {
        if (getContext() == null) return;
        MediaScannerConnection.scanFile(getContext(), new String[] {file.getAbsolutePath()}, null, null);
    }

    @Override
    public String getType(Uri uri) {
        return null;
    }

    @Override
    public Uri insert(Uri uri, ContentValues values) {
        throw new UnsupportedOperationException();
    }

    @Override
    public int delete(Uri uri, String selection, String[] selectionArgs) {
        throw new UnsupportedOperationException();
    }

    @Override
    public int update(Uri uri, ContentValues values, String selection, String[] selectionArgs) {
        throw new UnsupportedOperationException();
    }
}
