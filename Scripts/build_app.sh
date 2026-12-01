#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_CONFIG="${1:-release}"
DIST_DIR="$ROOT_DIR/build"
APP_BUNDLE="$DIST_DIR/AppLock.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

# If full Xcode isn't installed and MacOSX27.2.sdk lacks SwiftUIMacros, automatically select MacOSX26.5.sdk.
if [[ -z "${SDKROOT:-}" ]]; then
  if ! xcodebuild -version >/dev/null 2>&1 && [[ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" ]]; then
    export SDKROOT="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
  fi
fi

EXTRA_SWIFTPM_FLAGS=()
if [[ -n "${SWIFTPM_SANDBOX_DISABLE:-}" ]]; then
  EXTRA_SWIFTPM_FLAGS+=(--disable-sandbox)
fi
if [[ -n "${SWIFTPM_CACHE_DIR:-}" ]]; then
  mkdir -p "$SWIFTPM_CACHE_DIR/cache" "$SWIFTPM_CACHE_DIR/cfg" "$SWIFTPM_CACHE_DIR/sec" "$SWIFTPM_CACHE_DIR/clang" "$SWIFTPM_CACHE_DIR/swift"
  export CLANG_MODULE_CACHE_PATH="$SWIFTPM_CACHE_DIR/clang"
  export SWIFT_MODULE_CACHE_PATH="$SWIFTPM_CACHE_DIR/swift"
  EXTRA_SWIFTPM_FLAGS+=(
    --cache-path "$SWIFTPM_CACHE_DIR/cache"
    --config-path "$SWIFTPM_CACHE_DIR/cfg"
    --security-path "$SWIFTPM_CACHE_DIR/sec"
    -Xcc "-fmodules-cache-path=$SWIFTPM_CACHE_DIR/clang"
    -Xswiftc -module-cache-path -Xswiftc "$SWIFTPM_CACHE_DIR/clang"
  )
fi

echo "Building AppLock & AppLockStub ($BUILD_CONFIG)..."
cd "$ROOT_DIR"
swift build -c "$BUILD_CONFIG" "${EXTRA_SWIFTPM_FLAGS[@]}" --product AppLock
swift build -c "$BUILD_CONFIG" "${EXTRA_SWIFTPM_FLAGS[@]}" --product AppLockStub

BIN_DIR="$(swift build -c "$BUILD_CONFIG" "${EXTRA_SWIFTPM_FLAGS[@]}" --show-bin-path)"
MAIN_BIN="$BIN_DIR/AppLock"
STUB_BIN="$BIN_DIR/AppLockStub"

if [[ ! -x "$MAIN_BIN" || ! -x "$STUB_BIN" ]]; then
  echo "Error: compiled binaries not found in $BIN_DIR" >&2
  exit 1
fi

rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$MAIN_BIN" "$MACOS_DIR/AppLock"
cp "$STUB_BIN" "$RESOURCES_DIR/AppLockStub"
chmod 755 "$MACOS_DIR/AppLock" "$RESOURCES_DIR/AppLockStub"

if [[ -f "$DIST_DIR/AppLockMonitor.apk" ]]; then
  cp "$DIST_DIR/AppLockMonitor.apk" "$RESOURCES_DIR/AppLockMonitor.apk"
fi
if [[ -f "$DIST_DIR/AppLock-Windows.zip" ]]; then
  cp "$DIST_DIR/AppLock-Windows.zip" "$RESOURCES_DIR/AppLock-Windows.zip"
fi

# Generate custom AppLock vector icon (.icns) directly via AppKit + Apple ICNS container
swift - "$RESOURCES_DIR/AppIcon.icns" << 'SWIFT'
import AppKit

let outFile = URL(fileURLWithPath: CommandLine.arguments[1])
let specs: [(code: String, px: Int)] = [
    ("icp4", 16), ("icp5", 32), ("icp6", 64),
    ("ic07", 128), ("ic08", 256), ("ic09", 512), ("ic10", 1024),
    ("ic11", 32), ("ic12", 64), ("ic13", 256), ("ic14", 512)
]

var body = Data()
for (code, px) in specs {
    let size = CGFloat(px)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: px,
        height: px,
        bitsPerComponent: 8,
        bytesPerRow: px * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { continue }

    let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsCtx

    let rect = NSRect(x: 0, y: 0, width: size, height: size)
    let bgRect = rect.insetBy(dx: size * 0.06, dy: size * 0.06)
    let path = NSBezierPath(roundedRect: bgRect, xRadius: size * 0.22, yRadius: size * 0.22)
    let gradient = NSGradient(
        colors: [
            NSColor(calibratedRed: 0.08, green: 0.14, blue: 0.28, alpha: 1.0),
            NSColor(calibratedRed: 0.14, green: 0.42, blue: 0.85, alpha: 1.0)
        ]
    )!
    gradient.draw(in: path, angle: -45)

    if let symbol = NSImage(systemSymbolName: "faceid", accessibilityDescription: nil) {
        let cfg = NSImage.SymbolConfiguration(pointSize: size * 0.5, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
        let configured = symbol.withSymbolConfiguration(cfg) ?? symbol
        let symRect = NSRect(x: size * 0.22, y: size * 0.22, width: size * 0.56, height: size * 0.56)
        configured.draw(in: symRect, from: .zero, operation: .sourceOver, fraction: 1.0)
    }

    NSGraphicsContext.restoreGraphicsState()
    if let cgImg = ctx.makeImage(),
       let png = NSBitmapImageRep(cgImage: cgImg).representation(using: .png, properties: [:]) {
        var chunkLen = UInt32(8 + png.count).bigEndian
        body.append(contentsOf: code.utf8.prefix(4))
        withUnsafeBytes(of: &chunkLen) { body.append(contentsOf: $0) }
        body.append(png)
    }
}

var icns = Data("icns".utf8)
var totalLen = UInt32(8 + body.count).bigEndian
withUnsafeBytes(of: &totalLen) { icns.append(contentsOf: $0) }
icns.append(body)
try icns.write(to: outFile, options: [.atomic])
SWIFT

cat > "$CONTENTS_DIR/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>AppLock</string>
    <key>CFBundleExecutable</key>
    <string>AppLock</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.applock.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>AppLock</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSCameraUsageDescription</key>
    <string>AppLock uses your Mac camera for face recognition, liveness checks, and capturing intruder photos on failed unlock attempts.</string>
    <key>NSDesktopFolderUsageDescription</key>
    <string>AppLock saves intruder alert photos to the theft folder on your Desktop when an unauthorized access attempt occurs.</string>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeRole</key>
            <string>Editor</string>
            <key>CFBundleURLName</key>
            <string>com.applock.url</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>applock</string>
            </array>
        </dict>
    </array>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>AppLock Locked File Shortcut</string>
            <key>CFBundleTypeRole</key>
            <string>Editor</string>
            <key>LSHandlerRank</key>
            <string>Owner</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>com.applock.shortcut</string>
            </array>
        </dict>
    </array>
    <key>UTExportedTypeDeclarations</key>
    <array>
        <dict>
            <key>UTTypeIdentifier</key>
            <string>com.applock.shortcut</string>
            <key>UTTypeDescription</key>
            <string>AppLock Locked File Shortcut</string>
            <key>UTTypeConformsTo</key>
            <array>
                <string>public.data</string>
                <string>public.json</string>
            </array>
            <key>UTTypeTagSpecification</key>
            <dict>
                <key>public.filename-extension</key>
                <array>
                    <string>applock</string>
                </array>
            </dict>
        </dict>
    </array>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$APP_BUNDLE"

echo "Built $APP_BUNDLE successfully."
echo "Launch with: open \"$APP_BUNDLE\""
echo "Or install to /Applications: cp -R \"$APP_BUNDLE\" /Applications/"
