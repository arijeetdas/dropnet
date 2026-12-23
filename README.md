# 🚀 DropNet

<p align="center">
  <img src="assets/icon/app_icon.png" width="140" height="140" style="border-radius: 32px; box-shadow: 0 12px 30px rgba(0,0,0,0.25);" alt="DropNet App Icon" />
</p>

<h3 align="center">DropNet</h3>

<p align="center">
  <strong>Blazing fast, zero-trust local peer-to-peer file and text streaming powered by a native Rust networking core and a responsive Material 3 Expressive interface.</strong>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Flutter-Cross%20Platform-02569B?style=for-the-badge&logo=flutter&logoColor=white" alt="Flutter" />
  <img src="https://img.shields.io/badge/Rust-Native%20Core-000000?style=for-the-badge&logo=rust&logoColor=white" alt="Rust" />
  <img src="https://img.shields.io/badge/Architecture-Decoupled%20Engine-009688?style=for-the-badge" alt="Decoupled Architecture" />
  <img src="https://img.shields.io/badge/UI/UX-Material%203%20Expressive-f39c12?style=for-the-badge" alt="Material 3" />
  <img src="https://img.shields.io/badge/Offline--First-100%25%20LAN-6366F1?style=for-the-badge" alt="Offline-First" />
  <img src="https://img.shields.io/badge/License-MIT-green?style=for-the-badge" alt="License" />
</p>

---

## 📖 Project Overview

**DropNet** is a high-performance, offline-first cross-platform local file sharing utility built for **Android, iOS/iPadOS, Windows, macOS, and Linux**. Instead of relying on cloud servers or internet access, DropNet establishes direct, encrypted peer-to-peer connections over your local Wi-Fi or Ethernet network at maximum hardware throughput.

### Key Capabilities
*   **Native Rust Networking Core:** All peer discovery, TLS socket management, and high-throughput file streaming run inside a native Rust engine (`dropnet_core`) loaded via Dart Native Assets FFI.
*   **Hardware-Level Encrypted Transfers:** Point-to-point TCP streams secured with **TLS 1.3**, tuned socket buffers, pipelined disk I/O, and streaming SHA-256 verification.
*   **Dual-Channel Peer Discovery:** Combines Multicast DNS (mDNS) with a resilient UDP presence daemon (broadcast, unicast refresh, and subnet probing) plus automatic local IP recovery and self-discovery filtering.
*   **Zero-Install Web Portal & Temporary Link Share:** Embedded micro-web servers allowing any browser-enabled device to upload/download files via PIN-gated dashboards or temporary local share links with one-click **Download All**.
*   **100% Offline App Promise:** The DropNet app itself never connects to the internet. On Windows, update checks and downloads are isolated in a separate standalone **Updater** utility.
*   **Material 3 Expressive UX:** Dynamic Monet / system-accent theming, floating adaptive toast notifications, unified mobile & desktop transfer screens, and local SQLite transfer history.

---

## ⚙️ Core Architecture & Distributed System Design

DropNet cleanly decouples all networking, discovery, and business logic from the Flutter UI layer through a strict engine contract (`NetworkEngineContract`).

### 1. Native Rust Engine (`rust/dropnet_core`) & FFI Bridge
High-throughput disk I/O, socket buffering, TLS handshakes, and SHA-256 hashing run natively in Rust on multi-threaded Tokio async runtimes, completely isolated from the Flutter UI thread:
*   **Dart Native Assets FFI (`hook/build.dart`):** Automatically compiles `dropnet_core` for every target architecture (`arm64-v8a`, `armeabi-v7a`, `x86_64`, Windows `x64`, Linux `x86_64`, macOS universal, iOS/Simulator) with zero manual native setup.
*   **Command / Event Bus:** Flutter dispatches typed JSON commands (`SendFiles`, `ApproveTransfer`, `RefreshDiscovery`, `ManualConnect`, etc.) into Rust and consumes asynchronous `EngineEvent` streams to drive reactive Riverpod state.

### 2. Hybrid Network Discovery (mDNS & UDP Presence)
*   **UDP Presence Daemon:** Runs on port `45454`, broadcasting signed presence payloads alongside unicast refreshes to known peers and automatic local interface/IP change detection (recovering seamlessly after screen lock/unlock or network switches).
*   **mDNS Integration:** Complements UDP discovery on platforms supporting ZeroConf / Bonjour (`224.0.0.251:5353`).
*   **Self-Discovery Rejection & Staleness Sweeping:** Filters out local device IDs, local TLS fingerprints, loopback addresses, and active local OS interface IPs so a device never discovers itself, while pruning stale peers cleanly.

### 3. Pipelined Encrypted Transfer Engine
Once peers agree to a transfer, DropNet establishes a pinned **TLS 1.3** stream over TCP (default port `45455`, configurable in Advanced Settings):
*   **High-Throughput Pipeline:** Uses **4 MB TCP socket buffers**, **2 MB chunks**, a **32 MB sliding window**, and pipelined disk reads/writes (`BufWriter`) with incremental whole-file SHA-256 verification so transfers saturate Wi-Fi 6 / gigabit links without capping out in software.
*   **Synchronized Progress & Active Timers:** Receiver-paced `progress_ack` frames keep sender and receiver progress bars synchronized, and session timers measure only active transfer duration (excluding approval wait time).
*   **Parallel Multi-Device & Multi-File Sessions:** Supports sending files concurrently across multiple streams and devices, with automatic retries restricted strictly to network errors (never after user cancellation or rejection).
*   **Protocol Interoperability:** Supports modern TLS 1.3 streaming with backwards-compatible fallback for older peers.

### 4. Zero-Trust LAN Security
*   **Persistent Identity & Dynamic Web SANs:** `LocalTlsCertificateService` maintains a persistent 2048-bit RSA transfer identity certificate (preserving trust and pairings across restarts) alongside a dynamically updated web server certificate bound to the active LAN IP.
*   **Certificate Fingerprint Pinning:** Peers advertise their X.509 SHA-256 fingerprint during discovery; every incoming and outgoing TLS handshake verifies the peer's certificate fingerprint before any data is exchanged.
*   **Pairing Codes & Private Modes:** Supports 6-digit interactive pairing verification, trusted favorite devices, semi-private mode, full private network profiles, manual IP connect, and granular Quick Save postures (*High Security*, *Trusted Auto-Save*, *Open Auto-Save*).

### 5. Transfer Session State Machine

```
       ┌───────────────┐
       │     Idle      │
       └───────┬───────┘
               │ Transfer Requested
               ▼
       ┌───────────────┐
       │  Connecting   │  (Timer not started yet)
       └───────┬───────┘
               │ TLS Fingerprint Verified & Peer Approved
               ▼
       ┌───────────────┐
       │    Pairing    │  <──── (Optional 6-Digit Challenge)
       └───────┬───────┘
               │ Approved
               ▼
       ┌───────────────┐
       │ Transferring  │  <──── (Active timer starts; pipelined chunks + acks)
       └───────┬───────┘
               ├─────────────────────────────┐
               ▼ (SHA-256 Verified)          ▼ (Cancel / Reject / Error)
       ┌───────────────┐             ┌───────────────┐
       │   Completed   │             │ Failed/Cancel │
       └───────────────┘             └───────────────┘
               │                             │
               └──────────────┬──────────────┘
                              ▼
                  ┌───────────────────────┐
                  │  Socket & File Cleanup │
                  └───────────────────────┘
```

---

## 🛠 Tech Stack

| Technology | Role | Rationale |
| :--- | :--- | :--- |
| **Flutter & Dart** | Cross-Platform UI & App Layer | Single expressive Material 3 UI rendering at 60/120fps across Android, iOS, Windows, macOS, and Linux. |
| **Rust (`dropnet_core`)** | Networking, Discovery & Transfer Engine | Memory-safe, multi-threaded async networking (Tokio, Rustls, SHA-256) delivering native hardware transfer speeds via Dart Native Assets FFI. |
| **Riverpod & GoRouter** | State Management & Routing | Compile-safe reactive state binding and declarative multi-platform navigation. |
| **SQLite (`sqflite` / `sqflite_common_ffi`)** | Local Transfer History | Persistent sent and received transfer logs across restarts on mobile and desktop. |
| **Shelf** | Embedded Web Portal & Link Share | Lightweight local HTTP/HTTPS server enabling browser-only devices to send and receive files without installing DropNet. |
| **Rust (`windows_tools`)** | Windows Lifecycle Suite | Standalone native Windows GUI **Setup**, **Updater**, and **Uninstaller** binaries with zero external runtime dependencies. |

---

## 🌟 UX & Platform Features

*   **Fluid Sonar Pulse Radar:** Custom concentric LAN radar visualizer with active readiness indicators and platform-aware device icons (Android, iOS, Windows, macOS, Linux, ChromeOS).
*   **Device Identity Panel:** Glassmorphic identity card displaying OS platform, numeric tag, customizable device name, manufacturer details, and active local IP address with offline-network warnings.
*   **Unified Incoming Request & Transfer Progress UI:** Shared Material 3 Expressive views across mobile and desktop for app-to-app, web-to-app, and parallel transfer sessions.
*   **Direct History Opening:** Local SQLite-backed Sent & Received history where tapping an entry opens the actual file directly (via native `FileProvider` on Android without requiring media permissions, and system handlers on desktop) with a toast notification if the file was moved or deleted.
*   **Floating Monet-Adaptive Toasts:** Global floating toast system (`DropNetToast`) that automatically adapts to the app's dynamic Monet / theme color scheme.
*   **Web Portal & Temporary Share Links:** QR-code local web dashboard and temporary file-sharing portal featuring one-click **Download All** and instant host-disconnect notices.
*   **Android Enhancements:** Built-in Kotlin + Gradle build pipeline, APK Receive Preview, runtime dynamic app icon switching, app shortcuts, CPU ABI diagnostics, and separate debug package identity (`DropNet Beta` / `com.dropnet.beta`) for side-by-side testing with release builds.
*   **Multi-Distro Linux Packaging:** Native `.deb`, `.AppImage`, `.rpm`, `.pkg.tar.zst`, and `.flatpak` packages with validated FreeDesktop `.desktop` entry, resized hicolor icons (`64`–`512px`), and AppStream metainfo.
*   **Windows Setup, Offline-Preserving Updater & Clean Uninstaller:**
    *   **DropNet Setup (`DropNet-Setup.exe`)**: Standalone web installer with custom install path, Start Menu & Desktop shortcuts, Windows Apps & Features registration, and smart already-installed / update-available detection.
    *   **Updater (`Updater.exe`)**: Separate process with the DropNet icon that handles update checks, SHA-256-verified downloads, in-place updates, and conditional relaunch—keeping `dropnet.exe` strictly offline.
    *   **Uninstaller (`Uninstaller.exe`)**: Cleanly removes application files, preferences, welcome state, device identity, transfer history, shortcuts, and registry entries while preserving received files in Downloads.

---

## 📂 Project Architecture

```
dropnet/
├── hook/
│   └── build.dart           # Dart Native Assets hook compiling rust/dropnet_core
├── rust/                    # Native Rust networking, discovery, TLS & transfer core
│   └── src/                 # FFI bridge, discovery daemon, TCP/TLS transfer engine, models
├── windows_tools/           # Native Windows GUI lifecycle suite (Rust)
│   ├── common/              # Shared manifest, SHA-256, registry, shortcuts, process & UI helpers
│   ├── installer/           # DropNet-Setup.exe (standalone web installer)
│   ├── updater/             # Updater.exe (dedicated online updater)
│   └── uninstaller/         # Uninstaller.exe (clean uninstaller)
├── linux/
│   └── packaging/           # FreeDesktop .desktop entry & AppStream .metainfo.xml
├── tools/
│   └── build_linux_release.sh # Builds & validates .deb, .AppImage, .rpm, .pkg.tar.zst, .flatpak
└── lib/
    ├── core/
    │   ├── engine/          # Decoupled engine contract & coordinators (transfer, peer trust, config)
    │   ├── rust/            # FFI bindings and RustNetworkEngine implementation
    │   ├── networking/      # Web portal, temporary link share, private profiles, fallback services
    │   ├── platform/        # Android MediaStore/SAF/APK inspector, share intent, shortcuts
    │   ├── security/        # Self-signed RSA/X.509 certificate & SAN management
    │   ├── state/           # Riverpod AppState and AppController
    │   ├── storage/         # Local SQLite history database (sqflite / sqflite_common_ffi)
    │   └── utils/           # Cache cleanup, dialogs, file utils, update links
    ├── features/
    │   ├── analytics/       # Transfer analytics and speed metrics
    │   ├── history/         # SQLite-backed sent & received history
    │   ├── home/            # Adaptive navigation shell
    │   ├── onboarding/      # Welcome screen and runtime permissions flow
    │   ├── receive/         # Sonar radar, local IP display, unified incoming request views
    │   ├── send/            # Nearby devices list and multi-file sending
    │   ├── settings/        # Theme/Monet settings, Quick Save modes, advanced network options
    │   ├── transfers/       # Unified sending, receiving, and parallel session progress UI
    │   └── web_mode/        # Embedded web portal & temporary link share console
    ├── models/              # Immutable domain models (devices, transfers, trusted peers, profiles)
    └── widgets/             # Shared Material 3 Expressive components & DropNetToast
```

### 🔍 Key Implementation Files
*   [rust/src/engine.rs](rust/src/engine.rs) — Core Rust command dispatcher and event loop.
*   [rust/src/transfer.rs](rust/src/transfer.rs) — Pipelined TLS 1.3 file transfer engine with sliding window and streaming SHA-256.
*   [rust/src/discovery.rs](rust/src/discovery.rs) — UDP presence daemon, IP-change recovery, and self-discovery filtering.
*   [lib/core/rust/rust_network_engine.dart](lib/core/rust/rust_network_engine.dart) — Dart-to-Rust FFI engine adapter.
*   [lib/core/engine/network_engine_contract.dart](lib/core/engine/network_engine_contract.dart) — Decoupled networking contract isolating UI from transport internals.
*   [lib/core/security/local_tls_certificate_service.dart](lib/core/security/local_tls_certificate_service.dart) — Self-signed identity & dynamic LAN SAN certificate generation.
*   [lib/core/networking/web_server_service.dart](lib/core/networking/web_server_service.dart) — Embedded browser web portal and PIN/session security.
*   [lib/core/storage/history_database_service.dart](lib/core/storage/history_database_service.dart) — Local SQLite sent/received transfer history storage.
*   [lib/core/state/app_state.dart](lib/core/state/app_state.dart) — Unified Riverpod state controller.
*   [android/app/src/main/kotlin/com/dropnet/MainActivity.kt](android/app/src/main/kotlin/com/dropnet/MainActivity.kt) — Native Kotlin channels for `FileProvider`, MediaStore, SAF, Share Intent, and APK inspection.

---

## 📦 Getting Started & Build Instructions

### Prerequisites
- [Flutter SDK](https://docs.flutter.dev/get-started/install) (stable channel)
- [Rust Toolchain (`rustup`)](https://rustup.rs/) with targets for the platforms you plan to build
- Git
- Platform build tools (Android SDK/NDK for Android, Visual Studio C++ Build Tools for Windows, Xcode for macOS/iOS, GTK3/CMake/Ninja for Linux)

### 1. Clone & Fetch Dependencies
```bash
git clone https://github.com/arijeetdas/dropnet.git
cd dropnet
flutter pub get
```

### 2. Run Tests & Static Analysis
```bash
# Run Rust core tests
cargo test --manifest-path rust/Cargo.toml

# Run Windows lifecycle suite tests (on Windows)
cargo test --manifest-path windows_tools/Cargo.toml

# Run Dart static analysis and Flutter tests
flutter analyze --no-fatal-infos
flutter test
```

### 3. Run Locally
```bash
flutter run
```

### 4. Platform Release Builds
```bash
# Android (Universal & Split-per-ABI APKs)
flutter build apk --release
flutter build apk --split-per-abi --release

# Windows (App + Setup/Updater/Uninstaller)
cargo build --release --manifest-path windows_tools/Cargo.toml
flutter build windows --release

# Linux (.deb, .AppImage, .rpm, .pkg.tar.zst, .flatpak)
bash tools/build_linux_release.sh

# macOS / iOS
flutter build macos --release
flutter build ios --release --no-codesign
```

---

## 🤝 How to Contribute & Raise Issues

Contributions, bug reports, and testing feedback help improve DropNet across all platforms and shape upcoming updates.

### Reporting a Bug or Suggesting a Feature
1. Navigate to the **Issues** tab of the repository.
2. Click **New Issue** and choose a clear, descriptive title.
3. Include reproduction steps (for bugs) or a brief design summary (for feature requests).

### Submission Workflow
1. **Fork** the repository.
2. Create a feature branch (`git checkout -b feature/your-feature`).
3. Commit your changes (`git commit -m "feat: describe your change"`).
4. Push your branch (`git push origin feature/your-feature`).
5. Open a **Pull Request** targeting `main`, ensuring `cargo test`, `flutter analyze`, and `flutter test` pass.

---

## 🛡 License

Distributed under the **MIT License**. See [LICENSE](LICENSE) for more information.

---

## 👤 Developer & Contact

**Arijeet Das**  
*Computer Science & Engineering Undergrad*

*   **GitHub:** [@arijeetdas](https://github.arijeet.in/)
*   **LinkedIn:** [Arijeet Das](https://linkedin.arijeet.in/)
*   **DropNet Website:** [DropNet](https://dropnet.arijeet.in)
*   **Portfolio Website:** [Arijeet Das](https://arijeetdas.in)
*   **Email:** contact@arijeet.in | arijeetdas900@gmail.com
