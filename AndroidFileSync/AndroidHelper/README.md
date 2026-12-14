# AndroidFileSync Helper

A tiny Android app (no UI, one Java class) that AndroidFileSync installs on
devices whose firmware blocks the adb shell from shared storage. The built APK
is bundled with the Mac app as `AndroidFileSync/Resources/afs-helper.apk`.

## Why it exists

Some firmware, such as the Retroid Pocket 3 (Android 11), forces sdcardfs and
mounts `/storage/emulated` as `0770 root:media_rw`. The adb shell user (uid 2000)
is not in `media_rw`, so `ls`, `adb push` and `adb pull` are all denied, and every
other view of the storage (`/sdcard`, `/mnt/runtime/*`) behaves the same. An app
that holds the storage permissions can still read and write there, so the helper
does the file work on the shell's behalf.

AndroidFileSync only uses it when the normal shell access check fails and the
usual AppOps repairs don't help. Devices that work today never see it.

## What it does

`StorageProvider` is an exported `ContentProvider`
(authority `com.santosh.androidfilesync.helper.storage`). Every entry point
checks `Binder.getCallingUid()` and refuses any caller other than root (0) or the
adb shell (2000), so other apps on the device can't use it. Paths are
percent-encoded, must be absolute, and may not contain `..`.

The Mac app talks to it with the stock `content` command over adb:

| Operation | Command |
| --- | --- |
| List a folder | `content query --uri content://<authority>/list/<path>` (rows: name, is-dir, size, mtime) |
| Download a file | `adb exec-out content read --uri content://<authority>/file/<path>` |
| Upload a file | `adb exec-in content write --uri content://<authority>/file/<path>` (creates parent folders, then runs a media scan) |
| Everything else | `content call --uri content://<authority> --method <m> --arg '<path> [<path>]'` |

`call` methods: `ping` (helper version, storage root, whether it can read and
write), `stat`, `mkdir`, `delete` (recursive), `rename` (won't overwrite; falls
back to copy + delete across filesystems), `copy` and `size`. Each one returns
`ok`, plus `error` on failure.

AndroidFileSync installs it with `adb install -r -g`, grants
`READ/WRITE_EXTERNAL_STORAGE` and the `MANAGE_EXTERNAL_STORAGE` app-op, then
checks `ping` before switching to it. It needs no network permission. You can
uninstall it from the device's app settings at any time; AndroidFileSync will
reinstall it the next time it needs it.

## Building

The APK is committed, so you only need to rebuild after changing the source:

```bash
./build.sh
```

It needs the Android SDK (`ANDROID_HOME`, or `~/Library/Android/sdk`) with
platform 30 and build-tools, plus a JDK 11 or later (it falls back to Android
Studio's bundled JBR). No Gradle: the script runs `javac` → `d8` → `aapt2 link`
→ `zipalign` → `apksigner` and writes `../AndroidFileSync/Resources/afs-helper.apk`.

On the first run it generates a local signing key in `keystore/`, which is
gitignored. A different key only matters on a device that already has a helper
signed with another key: AndroidFileSync sees the signature mismatch, uninstalls
the old helper and installs the new one.

If you change the provider's protocol, bump `VERSION` in `StorageProvider.java`
and `AndroidStorageHelper.version` in the Mac app together. The app then
reinstalls any older helper it finds.
