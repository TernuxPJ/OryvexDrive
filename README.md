<p align="center">
  <img src="docs/banner.png" alt="OryvexDrive — Unlimited Telegram Cloud Drive for Windows by Oryvex" width="100%" />
</p>

<p align="center">
  <img src="assets/icon.png" alt="OryvexDrive Icon" width="76" />
</p>

<h1 align="center">OryvexDrive</h1>

<p align="center">
  <strong>Unlimited Telegram Cloud Drive for Windows — Native Flutter Desktop App by Oryvex</strong>
</p>

<p align="center">
  <a href="https://github.com/oryvexofficial/OryvexDrive/releases/latest">
    <img src="https://img.shields.io/github/v/release/oryvexofficial/OryvexDrive?style=flat-square&color=2AABEE&label=Release" alt="Latest Release" />
  </a>
  <img src="https://img.shields.io/badge/Platform-Windows%2010%2F11%20x64-0C111C?style=flat-square&logo=windows&logoColor=2AABEE" alt="Windows 10/11" />
  <img src="https://img.shields.io/badge/Built%20with-Flutter%20%2B%20TDLib-0C111C?style=flat-square&logo=flutter&logoColor=00D4FF" alt="Flutter + TDLib" />
  <a href="LICENSE">
    <img src="https://img.shields.io/badge/License-MIT-22C55E?style=flat-square" alt="MIT License" />
  </a>
  <img src="https://img.shields.io/badge/Author-Oryvex-00D4FF?style=flat-square" alt="Author Oryvex" />
</p>

## Overview

**OryvexDrive** turns your private Telegram channels into a native Windows drive letter (`T:`, `Z:`, etc.) directly accessible inside Windows File Explorer. Engineered 100% in **Flutter (Dart)** and native **TDLib (`tdjson.dll` via `dart:ffi`)** with zero Electron or Node.js overhead, OryvexDrive mounts a local authenticated WebDAV bridge with 1 PB of virtual capacity, automatic 1.9 GB chunked file splitting, optional client-side AES-256-CTR encryption, and multi-PC 3-way index synchronization.

## Download

Get the latest Windows x64 release directly from GitHub Releases:

- **Windows Installer (Recommended, bundles WinFsp + rclone + TDLib):**
  [OryvexDrive-Setup.exe](https://github.com/oryvexofficial/OryvexDrive/releases/latest/download/OryvexDrive-Setup.exe)
- **Portable Archive (Zero installation):**
  [OryvexDrive-Portable.zip](https://github.com/oryvexofficial/OryvexDrive/releases/latest/download/OryvexDrive-Portable.zip)
- **Checksums:**
  Verify downloads against [SHA256SUMS.txt](https://github.com/oryvexofficial/OryvexDrive/releases/latest/download/SHA256SUMS.txt) on the [Releases page](https://github.com/oryvexofficial/OryvexDrive/releases/latest).

## Key Features

- **Native TDLib MTProto Client (`dart:ffi`)**: Sign in effortlessly with a **QR Code** (default) or **Phone Number + Verification Code + 2FA Cloud Password**, with automatic session reconnect on startup.
- **Direct Upload & Optional Disk Cache**: Streams files directly to Telegram with zero local `C:` disk usage by default, or switch to **Disk Cache Mode** with a configurable GB cap and custom cache directory for instant Explorer copies and in-place Office editing.
- **Unlimited File Size Support**: Files larger than 1.9 GB are automatically split across sequential Telegram messages and seamlessly reassembled on ranged reads.
- **Optional Zero-Knowledge AES-256 Encryption**: Encrypt newly uploaded files locally using **AES-256-CTR** (preserving random-access video seeking and thumbnail generation) with a master key protected by **Scrypt + AES-256-GCM** and cached via Windows DPAPI.
- **Two-Way Folders = Private Channels**: Every root folder created outside `\Telegram` maps two-way to its own private Telegram channel. Deleting a folder locally removes it from the drive while keeping the channel and files safe on Telegram.
- **Chat File Importer & Scheduler**: Import media and documents from Saved Messages, groups, and channels into `\Telegram\<Chat>\<Photos|Videos|Music|Documents|Programs|Archives|Other>` without re-uploading, on an interval or daily schedule.
- **Multi-PC 3-Way Index Merge**: Sign in on multiple PCs with the same Telegram account; index snapshots merge cleanly using 3-way reconciliation and 30-day deletion tombstones.
- **Fast Explorer Browsing**: Persistent disk LRU read-preview cache (Off to 10 GB) paired with a low-priority background Windows `IShellItemImageFactory` thumbnail/icon preloader.
- **Desktop Native UX**: Deep obsidian dark UI with Telegram cyan accents, offline bundled fonts, System Tray minimize without unmounting, Launch at Windows Startup, and automatic GitHub Releases update notifications.

## Architecture

```text
+------------------------+
| Windows File Explorer  |
+-----------+------------+
            |
            v
+------------------------+     WinFsp + rclone.exe (Primary)
|  Mounted Drive (T:\)   | <-- or Windows `net use` (Fallback)
+-----------+------------+
            |  HTTP/WebDAV (127.0.0.1:<random> + 256-bit Bearer Token)
            v
+------------------------+     +-------------------------------+
| Native Dart WebDAV     | <-> | IndexStore (index.json)       |
| Server (dart:io)       |     | 3-Way Merge + 30d Tombstones  |
+-----------+------------+     +-------------------------------+
            |  AES-256-CTR (Optional) + LRU Preview Cache
            v
+------------------------+
| TDLib MTProto Client   | <-- tdjson.dll via dart:ffi + Isolate
+-----------+------------+
            |
            v
+------------------------+
| Private Telegram       |
| Storage Channels       |
+------------------------+
```

## Telegram API Key Setup

Public builds of OryvexDrive ship with **zero embedded secrets**. On first launch, enter your own free Telegram API credentials:

1. Open [my.telegram.org](https://my.telegram.org) and sign in with your Telegram phone number.
2. Select **API development tools** and create a new application (any app title and short name).
3. Copy your numeric **`api_id`** and 32-character hexadecimal **`api_hash`**.
4. Paste both values into OryvexDrive's setup screen. Your `api_hash` and session secrets are encrypted locally using **Windows DPAPI** and never leave your machine.

## Build from Source

### Prerequisites
- Windows 10/11 (x64)
- [Flutter SDK](https://docs.flutter.dev/get-started/install/windows/desktop) (3.24+ stable) with Visual Studio Desktop C++ workload
- [Inno Setup 6](https://jrsoftware.org/isinfo.php) (optional, for building `OryvexDrive-Setup.exe`)

### Steps

```cmd
git clone https://github.com/oryvexofficial/OryvexDrive.git
cd OryvexDrive
flutter pub get
flutter analyze
flutter test
flutter build windows --release --dart-define=APP_VERSION=1.0.0
```

Place `rclone.exe`, `winfsp.msi`, and Windows x64 `tdjson.dll` (plus its OpenSSL/zlib runtime DLLs) into `vendor/` and copy them into `build\windows\x64\runner\Release\`. GitHub Actions automatically fetches and bundles all three dependencies on every release build.

## Security & Privacy

- **Windows DPAPI Protection**: `api_hash`, active session metadata, and the unlocked local encryption key are encrypted at rest with Win32 `CryptProtectData`.
- **Direct Client-to-Telegram Connection**: Zero telemetry, zero analytics, and zero intermediary servers — your PC talks exclusively to official Telegram servers via TDLib.
- **Loopback-Only WebDAV**: The local WebDAV server binds strictly to `127.0.0.1` on an ephemeral port and enforces a per-mount random 256-bit Bearer token.

## License

MIT License — `Copyright (c) 2026 Oryvex`. See [LICENSE](LICENSE) for full details.
