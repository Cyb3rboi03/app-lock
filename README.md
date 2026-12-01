# App Lock

Security suite for **macOS**, **Windows 10 / 11**, and **Android** that provides a **mobile-style App Lock** experience alongside optional **AES-256-GCM disk encryption** — lock apps, files, or folders and require **Facial Recognition** or your **App Lock Password / PIN** whenever opened.

## Protection Modes

- **Instant App Lock (Mobile Style — `AppGuardMonitor`)**: Locks any app on your Mac (including built-in Apple apps like Safari or Messages) in 0 seconds without moving files. Whenever the locked app opens or activates, AppLock immediately hides/pauses it, runs **silent background Face Recognition**, and falls back to the Lock Screen (`Face Recognition` or `Password / PIN`) if needed.
- **AES-256 Encrypted + Stub Launcher (`VaultCrypto`, `StubManager`)**: Packages third-party `.app` bundles with `ditto`, encrypts them in 4 MiB chunks with AES-256-GCM (`APPLOCK1`), and leaves a signed launcher stub in `/Applications` that triggers the same Lock Screen when clicked.
- **AES-256 Encrypted Vault Only**: Encrypts and hides third-party `.app` bundles inside `~/Library/Application Support/AppLock/Vault/` until unlocked from AppLock.
- **Files & Folders Encryption (`VaultManager+Files`)**: Drag-and-drop or pick any file or folder to encrypt it with AES-256-GCM (`APPLOCK1`). Supports leaving a clickable `.applock` shortcut in place (double-clicking triggers silent background Face Unlock) or hiding completely inside the vault, and automatically re-encrypts any edits made while unlocked when re-locking.
- **Mobile Remote Monitor & Android APK (`MobileMonitorServer`, `CloudflareTunnelManager`, `AndroidMonitorApp`)**:
  - Built-in authenticated REST + installable Mobile Web App (`http://<Mac-IP>:8745`) plus optional `cloudflared` HTTPS remote tunnel (`https://...trycloudflare.com`).
  - Native Android companion APK (`build/AppLockMonitor.apk`) with QR/deep-link pairing (`applockmonitor://pair`), live status, intruder `theft` photo viewer, remote **Lock All Now**, and background intruder push notifications.

- **Streaming Chunked AES-256-GCM Vault (`VaultCrypto`)**: Packages `.app` bundles with macOS `ditto` (preserving code signatures, symlinks, and permissions) and encrypts in authenticated 4 MiB chunks (`APPLOCK1` format) with per-file HKDF subkeys and full SHA-256 verification.
- **Hardware-Bound Key Slots (`VaultManager`, `MacHardwareIdentity`, `MacOSKeychainStore`)**:
  - **Device Slot**: Master Key wrapped with `HKDF(IOPlatformUUID || KeychainSecret)` (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`), ensuring encrypted `.applock` files cannot be decrypted on another Mac.
  - **Recovery Slot**: Master Key wrapped with `PBKDF2-HMAC-SHA256` (310,000 iterations) from your Master Recovery Passphrase.
- **Automatic Camera Detection (`CameraManager`, `CameraRequirementPolicy`)**:
  - Automatically detects whether the computer has a built-in or external camera.
  - **Camera Detected**: Owner Face Recognition enrollment & verification is **mandatory** (alongside optional fallback Password / PIN).
  - **No Camera Facility**: Face enrollment & webcam checks become **optional** so desktop computers without a camera work cleanly using your **App Lock Password / PIN** (and prompt for Face Enrollment automatically if a webcam is connected later).
- **Face Recognition & Anti-Spoof Liveness (`FaceRecognitionEngine`, `FaceAlignment`, `FaceGeometry`, `LivenessTracker`)**:
  - Eye-aligned canonical face crop + luminance normalization (`CoreImage`).
  - Built-in Apple `Vision` biometric fusion (`VNGenerateImageFeaturePrintRequest` + 26-D scale/rotation-invariant landmark geometry) AND automatic support for dropping in any `MobileFaceNet.mlmodel` / `FaceNet.mlmodel` / `.mlpackage` / `.mlmodelc` in **Security & Face > Import CoreML Face Model**.
  - Real-time Eye Aspect Ratio (EAR) blink & 3D head-turn liveness detection to block static photo spoofing.
- **Stub Launcher & Auto Re-Lock (`StubManager`, `AppLockStub`, `AppProcessMonitor`)**:
  - Replaces the encrypted app at `/Applications` or `~/Applications` with a signed stub `.app` carrying the original icon and name. Double-clicking it triggers Face Unlock, decrypts to a `0700` runtime directory, launches the app, and automatically wipes/re-locks when the app quits or the Mac sleeps/locks.
  - Note: Built-in Apple system apps (e.g., Safari, Messages, System Settings) are protected by macOS System Integrity Protection (SIP) on the Sealed System Volume and cannot be modified.

## Build & Run

```bash
# Build signed release AppLock.app bundle
bash Scripts/build_app.sh release

# Build signed Android companion APK
bash AndroidMonitorApp/build_apk.sh

# Install APK to a USB-connected Android device
adb install -r "build/AppLockMonitor.apk"

# Windows 10 / 11 standalone build & install
# Extract or open AppLock-Windows/ and run Install-AppLock.bat
```

## Run Automated Tests

```bash
swift test
```
