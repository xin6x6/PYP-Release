#!/bin/sh
set -eu

set_bundle_version() {
    if [ -n "${PYP_RELEASE_VERSION:-}" ]; then
        /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $PYP_RELEASE_VERSION" "$1"
        /usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${PYP_RELEASE_BUILD:?Missing release build number}" "$1"
    fi
}

cd "$(dirname "$0")/.."
swift build -c release --product PYP
bin_dir=$(swift build -c release --show-bin-path)
app=${1:-dist/PYP.app}
case "$app" in
    /*) ;;
    *) app="$PWD/$app" ;;
esac
build_files=$(mktemp -d)
trap 'rm -rf "$build_files"' 0
iconset="$build_files/AppIcon.iconset"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$iconset"
for size in 16 32 128 256 512; do
    double_size=$((size * 2))
    sips -z "$size" "$size" Resources/AppIcon.png --out "$iconset/icon_${size}x${size}.png" >/dev/null
    sips -z "$double_size" "$double_size" Resources/AppIcon.png --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
cp "$bin_dir/PYP" "$app/Contents/MacOS/PYP"
rsync -a --delete "$bin_dir/PYP_PYP.bundle/" "$app/Contents/Resources/PYP_PYP.bundle/"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDisplayName</key><string>PYP</string>
    <key>CFBundleName</key><string>PYP</string>
    <key>CFBundleIdentifier</key><string>app.petyourpet.pyp</string>
    <key>CFBundleExecutable</key><string>PYP</string>
    <key>CFBundleIconFile</key><string>AppIcon.icns</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1.24</string>
    <key>CFBundleVersion</key><string>25</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
set_bundle_version "$app/Contents/Info.plist"
# Accessibility permission is tied to the code signature. An ad-hoc signature changes with every build,
# so macOS would forget the grant. Sign with a stable identity: PYP_SIGN_IDENTITY, else the first
# Developer ID Application or Apple Development certificate in the keychain, else ad-hoc as a last resort.
identity=${PYP_SIGN_IDENTITY:-}
if [ -z "$identity" ]; then
    identities=$(security find-identity -v -p codesigning 2>/dev/null || true)
    for kind in "Developer ID Application" "Apple Development"; do
        identity=$(printf '%s\n' "$identities" | awk -v kind="\"$kind:" 'index($0, kind) { print $2; exit }')
        [ -n "$identity" ] && break
    done
fi
provider_id=app.petyourpet.pyp.killswitch
extension="$app/Contents/Library/SystemExtensions/$provider_id.systemextension"
app_profile=${PYP_KILL_SWITCH_APP_PROFILE:-}
provider_profile=${PYP_KILL_SWITCH_EXTENSION_PROFILE:-}
if [ -n "$app_profile" ] || [ -n "$provider_profile" ]; then
    if [ ! -f "$app_profile" ] || [ ! -f "$provider_profile" ] || [ -z "$identity" ] || [ "$identity" = "-" ]; then
        echo "Kill Switch requires a Developer ID signing identity and both provisioning profiles." >&2
        exit 1
    fi
    profiles="$build_files/profiles"
    mkdir "$profiles"
    security cms -D -i "$app_profile" > "$profiles/app.plist"
    security cms -D -i "$provider_profile" > "$profiles/provider.plist"
    team=$(/usr/libexec/PlistBuddy -c 'Print :TeamIdentifier:0' "$profiles/app.plist")
    for kind in app provider; do
        expected="$team.app.petyourpet.pyp"
        [ "$kind" != provider ] || expected="$team.$provider_id"
        actual=$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.application-identifier' "$profiles/$kind.plist")
        capability=$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.developer.networking.networkextension' "$profiles/$kind.plist")
        if [ "$actual" != "$expected" ] || ! printf '%s\n' "$capability" | grep -q 'app-proxy-provider-systemextension'; then
            echo "The $kind provisioning profile must authorize $expected and app-proxy-provider-systemextension." >&2
            exit 1
        fi
    done
    if [ "$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.developer.system-extension.install' "$profiles/app.plist")" != true ]; then
        echo "The app provisioning profile must authorize system extension installation." >&2
        exit 1
    fi
    swift build -c release --product PYPKillSwitchExtension
    mkdir -p "$extension/Contents/MacOS"
    cp "$bin_dir/PYPKillSwitchExtension" "$extension/Contents/MacOS/$provider_id"
    cp scripts/kill-switch/Info.plist "$extension/Contents/Info.plist"
    set_bundle_version "$extension/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :NetworkExtension:NEMachServiceName $team.app.petyourpet.pyp.killswitch.proxy" "$extension/Contents/Info.plist"
    cp "$provider_profile" "$extension/Contents/embedded.provisionprofile"
    cp "$app_profile" "$app/Contents/embedded.provisionprofile"
    for kind in Host Provider; do
        cp "scripts/kill-switch/$kind.entitlements" "$profiles/$kind.entitlements"
        bundle_id=app.petyourpet.pyp
        [ "$kind" != Provider ] || bundle_id=$provider_id
        /usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $team.$bundle_id" "$profiles/$kind.entitlements"
        /usr/libexec/PlistBuddy -c "Add :com.apple.developer.team-identifier string $team" "$profiles/$kind.entitlements"
        /usr/libexec/PlistBuddy -c "Add :com.apple.security.application-groups array" "$profiles/$kind.entitlements"
        /usr/libexec/PlistBuddy -c "Add :com.apple.security.application-groups:0 string $team.app.petyourpet.pyp.killswitch" "$profiles/$kind.entitlements"
    done
    codesign --force --timestamp --options runtime --entitlements "$profiles/Provider.entitlements" --sign "$identity" "$extension"
    codesign --force --timestamp --options runtime --entitlements "$profiles/Host.entitlements" --sign "$identity" "$app"
elif [ -n "$identity" ] && [ "$identity" != "-" ]; then
    rm -rf "$extension"
    rm -f "$app/Contents/embedded.provisionprofile"
    codesign --force --timestamp=none --sign "$identity" "$app"
else
    rm -rf "$extension"
    rm -f "$app/Contents/embedded.provisionprofile"
    echo "warning: no code signing identity found; using an ad-hoc signature." >&2
    echo "warning: macOS will ask for Accessibility permission again after every rebuild." >&2
    codesign --force --sign - "$app"
fi
codesign -dr - "$app" 2>&1 | sed -n 's/^designated => /designated requirement: /p'
printf '\n%s\n' "$app"
