# AndroidFileSync

Transfer files between Android and Mac with **Quick Share**, USB, or wireless ADB. AndroidFileSync is free and open source.

Use Quick Share for local transfers without a cable, Developer Options, or a cloud account. Connect over USB or wireless ADB to browse your phone's storage, drag files and folders to and from Finder, and manage Android apps.

![SwiftUI](https://img.shields.io/badge/SwiftUI-macOS%2013%2B-blue)
![Version](https://img.shields.io/badge/version-2.4.0-green)

**[🌐 Project Website](https://santosh7017.github.io/AndroidFileSync/) • [📥 Download Latest Version](#installation) • [Quick Share Setup](#quick-share) • [🖼️ View Previews](#preview) • [⌨️ Keyboard Shortcuts](#keyboard-shortcuts) • [❓ Troubleshooting](#troubleshooting) • [⚖️ License & Legal](#license-legal)**

**New in v2.4.0** — Quick Share is available in the stable release. This update also restores bidirectional Finder drag and drop and adds a wireless ADB pairing recovery guide. [Release notes](https://github.com/Santosh7017/AndroidFileSync/releases/tag/v2.4.0)

---

## Preview

<p align="center">
  <img src="docs/quick-share.png" width="800" alt="AndroidFileSync Quick Share screen with Receive Files, Nearby Receivers, and QR Send">
  <br><em><b>Quick Share</b> — Receive files on your Mac or send them to a nearby Android device.</em><br><br>

  <img src="docs/file-browser.png" width="800" alt="AndroidFileSync browsing a USB-connected phone with Quick Share in the sidebar">
  <br><em><b>File Browser</b> — Browse Android storage and switch to Quick Share from the sidebar.</em><br><br>
  
  <img src="docs/2026-05-19_00-22-37.png" width="800" alt="AndroidFileSync App Manager Screenshot">
  <br><em><b>App Manager</b> — Install APKs, uninstall user apps, or disable bloatware in bulk.</em><br><br>
  
  <img src="docs/2026-05-19_00-24-41.png" width="800" alt="AndroidFileSync wireless ADB connection dialog">
  <br><em><b>Wireless ADB</b> — Pair with your Android device using local network auto-discovery.</em><br><br>
  
  <img src="docs/MultiDevice Connectivity.png" width="800" alt="AndroidFileSync Multi Device Connectivity Screenshot">
  <br><em><b>Multi-Device Connectivity</b> — Connect and manage multiple Android devices simultaneously.</em><br><br>
  
  <img src="docs/Pair with QR code.png" width="800" alt="AndroidFileSync QR Code Pairing Screenshot">
  <br><em><b>ADB QR Pairing</b> — Scan the code from Android's Wireless Debugging settings to pair your device.</em><br><br>
  
  
  <img src="docs/2026-05-19_00-23-59.png" width="800" alt="AndroidFileSync Trash view Screenshot">
  <br><em><b>Trash View</b> — Move files to trash and restore them later, just like macOS.</em><br><br>
</p>

---

## Features

### 📁 File Management

- **Finder-like Navigation** — Browse internal storage and external SD cards in a clean sidebar view.
- **Drag & Drop** — Drag files and folders from Finder into the file browser to upload them, or drag items from the file browser into Finder to download them.
- **Parallel Transfers & Smart Bandwidth** — High-speed simultaneous uploads and downloads with automatic bandwidth management.
- **Spacebar Preview (Quick Look)** — Highlight any file and press spacebar to instantly preview images, videos, and PDFs.
- **Trash & Restore** — Move files/folders to a temporary Trash and restore them later if needed.
- **Collision Prevention** — Warns you about duplicate files during uploads, and automatically generates unique names when renaming or pasting to prevent overwrites.
- **Batch Operations** — Rename, change extensions, or delete/restore files in bulk with optimized batch processing.
- **Clipboard Actions** — Familiar copy, cut, and paste shortcuts to move files across device directories.
- **Smart Sidebar** — Quick access to Camera, Downloads, Pictures, Music, and SD Card (hides folders that don't exist on your device).

### 📱 App Manager & Sideloading

- **App Browser** — Search and view all installed apps categorised under User, System, and Disabled tabs with real app icons.
- **Easy Sideloading** — Drag `.apk`, `.xapk`, `.apks`, or split `.zip` files onto the App Manager to install them (with automatic `/obb` folder mapping).
- **Uninstall & Backup** — Uninstall user-installed apps with confirmation, or backup any APK directly to your Mac.
- **Bloatware Disabler** — Safely disable/re-enable built-in system apps without needing root access.
- **Force Stop & Clear Data** — Manage app execution by force-stopping or wiping app data/cache.

### 📶 Connectivity

- **Quick Share** — Send and receive files over your local Wi-Fi network without ADB or an Android companion app.
- **USB Plug & Play** — Plug in your USB cable and start transferring instantly.
- **Wireless ADB** — Connect wirelessly over your home network (requires Android 11+).
- **Wireless ADB QR Pairing** — Scan the Mac app's pairing code from your phone's Wireless Debugging screen.
- **Auto-Discovery** — Automatically discovers and lists your Android device on the local network using mDNS.
- **Multi-Device Support** — Seamlessly switch between multiple connected Android devices via a dropdown menu.

---

## What You Need

- A Mac running **macOS 13.0 (Ventura)** or later.
- **Quick Share** — An Android device with Quick Share on the same Wi-Fi network as your Mac.
- **USB file browsing** — An Android device with USB debugging enabled and a data-capable USB cable.
- **Wireless ADB** — Android 11 or later with Wireless Debugging available and both devices on the same Wi-Fi network.

---

## Installation

### Install via Homebrew (Recommended)

The easiest way to install AndroidFileSync is using [Homebrew](https://brew.sh/):

```bash
# 1. Tap the repository
brew tap santosh7017/androidfilesync

# 2. Trust the tap (Required for Homebrew 6.0+)
brew trust santosh7017/androidfilesync

# 3. Install the app cask
brew install --cask androidfilesync
```

To update/upgrade to the latest version via Homebrew later, run:

```bash
brew update
brew upgrade --cask androidfilesync
```

> **Note:** You don't need to run any `xattr` commands when installing with Homebrew. Just install and open!

### Install Manually (DMG)

1. Go to the [**latest stable release**](https://github.com/Santosh7017/AndroidFileSync/releases/latest) and download the `.dmg` file.
2. Open the DMG and drag **AndroidFileSync** into your **Applications** folder.
3. Open **Terminal** (search for it in Spotlight) and paste this command:

   ```bash
   xattr -cr /Applications/AndroidFileSync.app
   ```

4. Launch the app — you're ready to go!

> **Why step 3?** macOS blocks apps that aren't from the App Store by default. This command tells your Mac it's safe to open. The app is fully open source — you can inspect every line of code yourself.

### Build from Source (For Developers)

```bash
git clone https://github.com/Santosh7017/AndroidFileSync.git
cd AndroidFileSync
open AndroidFileSync/AndroidFileSync.xcodeproj
```

Press `⌘R` in Xcode to build and run. To create a distributable DMG, run the script:

```bash
./AndroidFileSync/build-dmg.sh
```

---

## Quick Share

Open **Wireless → Quick Share** in the Mac app's sidebar and allow Local Network access if macOS prompts you. Keep your Mac and phone on the same Wi-Fi network. Quick Share is available as soon as you open the app, including when no phone is connected through ADB.

### Receive files on your Mac

1. Turn on **Receive Files** on the Mac.
2. Select one or more files on your phone, open **Share → Quick Share**, and choose the receiver name shown in the Mac app.
3. Check the four-digit PIN and accept the transfer on your Mac. Files go to Downloads by default. You can change the save location, receiver name, and notifications in **Preferences**.

### Send files to Android

1. In **Send to Android**, drag files into the drop area or click **Choose Files…**.
2. Open Quick Share on your phone and make it visible to nearby devices, then select it under **Nearby Receivers** on the Mac and accept the transfer on your phone.
3. For a phone that supports Quick Share QR scanning, you can instead click **Show Quick Share QR** on the Mac and scan the code on your phone. Keep the phone's Quick Share receive screen open and its visibility set to **Everyone for 10 minutes** while scanning.

Quick Share supports individual files and batches of files. For folders, use the file browser over USB or wireless ADB.

---

## <a id="setting-up-your-android-phone-one-time"></a>Setting Up Your Android Phone for ADB (One-Time)

Enable Developer Options to browse your phone's storage or manage apps over ADB. Turn on USB Debugging for a wired connection or Wireless Debugging for a Wi-Fi connection. For direct transfers through Android's share menu, follow the [Quick Share setup](#quick-share).

### Step 1: Unlock Developer Options

1. Open **Settings** on your Android phone.
2. Scroll down and tap **About Phone**.
3. Find **Build Number** and tap it **7 times** quickly.
4. You'll see a message: _"You are now a developer!"_

> **Samsung phones:** Go to **Settings → About Phone → Software Information → Build Number**

### Step 2: Turn On USB Debugging for a Wired Connection

1. Go back to **Settings**.
2. Search and tap **Developer Options**.
3. Find **USB Debugging** and turn it **ON**.
4. Tap **OK** when it asks you to confirm.

---

## How to Connect

### 🔌 Option A: USB Connection (Wired)

The simplest way to connect. Just plug in a cable.

1. Connect your phone to your Mac with a USB cable.
2. On your phone, you'll see a prompt: **"Allow USB debugging?"**
3. Check **"Always allow from this computer"**
4. Tap **Allow**.
5. Launch AndroidFileSync on your Mac — your phone will appear automatically.

> **Tip:** If you don't see the "Allow USB debugging?" prompt, try unplugging and replugging the cable, or use a different USB port on your Mac.

### 📶 Option B: Wireless ADB

Your phone and Mac must be on the **same Wi-Fi network**. Requires **Android 11** or later.

#### Extra Setup: Turn On Wireless Debugging

1. On your phone: go to **Settings → Developer Options**.
2. Find **Wireless Debugging** and turn it **ON**.
3. Tap on **Wireless Debugging** to open its settings.

#### QR Code Pairing (Easiest)

1. In the AndroidFileSync app: click the **WiFi** button → select the **QR Code** tab.
2. On your phone: go to **Wireless Debugging** → tap **Pair device with QR code**.
3. Point your phone's camera at the QR code on your Mac screen — pairing happens automatically.

> **No codes to type.** The QR code contains the pairing credentials — just scan and you're connected.

#### Auto-Discovery Pairing

1. Inside the Wireless Debugging settings, tap **Pair device with pairing code**.
2. In the Mac app: click the **WiFi** button — the **Auto-Discovery** tab will automatically detect your phone and pre-fill the connection details.
3. Type the **6-digit code** shown on your phone and click **Pair & Connect**.

> **Got multiple phones?** Devices will appear in the list letting you pick which device to connect to.

#### Advanced Pairing (Manual)

If Auto-Discovery doesn't find your phone (for example, on a corporate network or VPN):

1. Inside the Wireless Debugging settings, tap **Pair device with pairing code** — note the IP address, port, and code shown.
2. In the Mac app: click the **WiFi** button → **Advanced** tab → type in the IP, port, and code manually.

---

## <a id="how-to-use"></a>How to Use the File Browser

1. **Connect** your phone via USB or WiFi (using the steps above).
2. **Launch** AndroidFileSync — it will automatically detect your device.
3. **Browse** your phone's files just like you would in Finder.
4. **Drag & drop** files or folders from Finder into the app to upload them. Drag items from the file browser into Finder to download them.
5. **Double-click or press spacebar** to preview any file (images, videos, PDFs, documents).
6. **Right-click** any file for more options (Download, Rename, Delete, Copy, Cut).

> A connection badge appears at the top: **blue** for USB, **green** for WiFi.

---

## <a id="keyboard-shortcuts"></a><a id="-keyboard-shortcuts"></a>⌨️ Keyboard Shortcuts

AndroidFileSync supports familiar Finder-like keyboard shortcuts for fast, mouse-free file management:

| Action                        | Shortcut                            |
| :---------------------------- | :---------------------------------- |
| **Quick Look Preview**        | `Spacebar`                          |
| **Copy File(s)**              | `⌘ C`                               |
| **Cut File(s)**               | `⌘ X`                               |
| **Paste File(s)**             | `⌘ V`                               |
| **Move to Trash**             | `⌘ ⌫` (Command + Delete)            |
| **Delete Permanently**        | `⌘ ⌥ ⌫` (Command + Option + Delete) |
| **Rename File/Folder**        | `⌘ ⇧ R` (Command + Shift + R)       |
| **New Folder**                | `⌘ ⇧ N` (Command + Shift + N)       |
| **Refresh File List**         | `⌘ R` (Command + R)                 |
| **Navigate to Parent Folder** | `⌘ ↑` (Command + Up Arrow)          |
| **Go Back in History**        | `⌘ [`                               |
| **Go Forward in History**     | `⌘ ]`                               |
| **Get File/Folder Info**      | `⌘ I`                               |
| **Deselect All**              | `⌘ ⇧ A` (Command + Shift + A)       |

---

## 📊 How It Compares

| Feature                    | **AndroidFileSync** (v2.4.0)    | **OpenMTP**                           | **MacDroid**                                   | **Blip**                           |
| :------------------------- | :------------------------------------- | :------------------------------------ | :--------------------------------------------- | :--------------------------------- |
| **Cost & License**         | 🆓 **100% Free & Open Source**         | Free & Open Source                    | Paid Subscription ($19.99/yr for write access) | Free (Closed Source)               |
| **macOS Integration**      | 🍎 **Native SwiftUI** (Lightweight)    | Electron (Heavy, non-native)          | Native drive mount (Uses system extensions)    | Electron                           |
| **USB Transfers**          | ✅ **Yes (ADB)**                       | Yes (MTP - prone to connection drops) | Yes (ADB/MTP)                                  | ❌ No (Wireless only)              |
| **Wi-Fi Transfers**        | ✅ **Yes** (Quick Share and wireless ADB) | ❌ No                              | Yes (Pro version only)                         | Yes                                |
| **Phone App Required**     | ❌ **No phone app needed**             | ❌ No                                 | ❌ No                                          | ⚠️ Yes (Must install app on phone) |
| **App Sideload / Manager** | 🚀 **Yes** (Uninstall/Backup/Sideload) | ❌ No                                 | ❌ No                                          | ❌ No                              |
| **Spacebar Previews**      | 👁️ **Yes** (Instant Quick Look)        | ❌ No                                 | ⚠️ Yes (via Finder, but mounts slowly)         | ❌ No                              |

---

## <a id="troubleshooting"></a><a id="-troubleshooting"></a>❓ Troubleshooting

| Problem                             | What to Do                                                                                   |
| ----------------------------------- | -------------------------------------------------------------------------------------------- |
| "Scanning for Device..." won't stop | Make sure USB Debugging is enabled and you tapped "Allow" on your phone.                     |
| Phone not showing up                | Try a different USB cable — some cables only charge and can't transfer data.                 |
| Wireless ADB pairing fails          | Put both devices on the same Wi-Fi and open **Troubleshoot this connection** after a failed attempt. The guide links to Local Network settings and provides copyable ADB reset commands. |
| Pairing code not working            | Go back to Wireless Debugging on your phone and tap "Pair device" again to get a fresh code. |
| Mac missing from Quick Share         | Check that **Receive Files** is on, both devices are on the same Wi-Fi, and AndroidFileSync has Local Network access where required. Look for the receiver name shown in the app. |
| Android phone missing from Quick Share | Open Quick Share receiving on your phone and make it visible to nearby devices. Retry discovery from the Mac or use **Show Quick Share QR** on a compatible phone. |
| Transfers are slow                  | Use a USB 3.0 cable and plug into a USB 3.0 port on your Mac.                                |
| Trash won't empty                   | Disconnect and reconnect your device, then try again.                                        |
| App won't launch                    | Make sure you're on macOS 13.0 or newer, and that you ran the `xattr` command from step 3.   |

If QR pairing detects the phone but reports **Unable to start pairing client** or **No route to host**, check **System Settings → Privacy & Security → Local Network**. If access is enabled but macOS still blocks the connection, check the build's signing identity: unsigned and ad hoc signed apps cannot reliably retain their Local Network permission across updates. Install an Apple-signed build in **Applications**, quit other copies, then open **Pair device with QR code** and scan a fresh QR. Also check whether a VPN, guest Wi-Fi, or router isolation blocks connections between your Mac and phone. AndroidFileSync attempts the actual ADB TCP handshake first; UDP mDNS diagnostics never prevent pairing. Fresh logs include the app's signing identity, version, UDP path reason, and ADB socket error when available.

For Quick Share diagnostics, open **Report Issue → Enable Logging**, retry the transfer, then choose **View Logs in Finder**. Quick Share logs are stored locally and redact device names, network addresses, file paths, and credentials. You can review the logs before sharing them in a report.

---

## Tech Stack

- **SwiftUI** — Native macOS interface
- **ADB** — Android Debug Bridge (bundled with the app)
- **Swift Concurrency** — Async/await for parallel transfers
- **Network.framework** — local device discovery and networking for wireless connections
- **QuickShareCore** — local Swift package for Quick Share discovery and file transfers
- **CoreImage** — Image processing and thumbnail generation
- **Quick Look** — Native file preview via macOS default apps

---

## <a id="license-legal"></a><a id="license--legal"></a><a id="-license--legal"></a><a id="-license-legal"></a>⚖️ License & Legal

- **License**: Released under the GPL-3.0 License. See the [LICENSE](LICENSE) file for more information.
- **Quick Share credit** — Thanks to grishka for building NearDrop, which served as a protocol reference and a source for parts of the implementation. [NearDrop](https://github.com/grishka/NearDrop) · [Third-party notices](AndroidFileSync/Packages/QuickShareCore/THIRD_PARTY_NOTICES.md)
- **Security Policy**: For reporting security vulnerabilities, please refer to the [Security Policy](SECURITY.md).
- **Privacy Policy**: Read the [Privacy Policy](https://santosh7017.github.io/AndroidFileSync/privacy.html) to learn how data is handled.
- **Terms of Service**: Read the [Terms of Service](https://santosh7017.github.io/AndroidFileSync/terms.html).
- **Support & Contact**: If you have questions, feedback, or need help, please open an [issue on GitHub](https://github.com/Santosh7017/AndroidFileSync/issues) or reach out via email to [santoshmorya400@gmail.com](mailto:santoshmorya400@gmail.com).
