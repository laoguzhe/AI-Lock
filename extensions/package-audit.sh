#!/bin/bash
# Opt-in packaging only: never installs or activates the system extension.
set -euo pipefail
cd "$(dirname "$0")/.."
APP="${1:-build/AILock.app}"
: "${AILOCK_HOST_PROFILE:?Set AILOCK_HOST_PROFILE to the approved host provisioning profile}"
: "${AILOCK_AUDIT_PROFILE:?Set AILOCK_AUDIT_PROFILE to the approved audit provisioning profile}"
TARGET=AuditPrototype; IDENTIFIER=com.laogu.ailock.auditprototype
: "${SIGN_ID:?Set SIGN_ID to the matching Developer ID signing identity}"
[[ -d "$APP/Contents" ]] || { echo 'Build the application first.' >&2; exit 1; }
[[ "$SIGN_ID" != '-' ]] || { echo 'System extensions require a real signing identity.' >&2; exit 1; }
PACKAGE_DIR="$(mktemp -d /tmp/ailock-audit-package.XXXXXX)"
trap 'rm -rf "$PACKAGE_DIR"' EXIT
chmod 700 "$PACKAGE_DIR"
security cms -D -i "$AILOCK_HOST_PROFILE" > "$PACKAGE_DIR/host.plist"
security cms -D -i "$AILOCK_AUDIT_PROFILE" > "$PACKAGE_DIR/audit.plist"
python3 - "$PACKAGE_DIR" <<'PY'
import datetime, pathlib, plistlib, sys
root = pathlib.Path(sys.argv[1]); teams = []
for name, identifier in [('host','com.laogu.ailock'),('audit','com.laogu.ailock.auditprototype')]:
    with (root/(name+'.plist')).open('rb') as f: profile = plistlib.load(f)
    expiry = profile.get('ExpirationDate')
    if not expiry or expiry <= datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None):
        raise SystemExit(name+': provisioning profile is expired or lacks expiration')
    ent = profile.get('Entitlements', {}); team = ent.get('com.apple.developer.team-identifier')
    if not team or team not in profile.get('TeamIdentifier', []): raise SystemExit(name+': invalid team')
    app_id = ent.get('com.apple.application-identifier', ent.get('application-identifier'))
    if app_id != team+'.'+identifier: raise SystemExit(name+': profile must match the exact bundle identifier')
    if name == 'host' and ent.get('com.apple.developer.system-extension.install') is not True:
        raise SystemExit('host: profile lacks system extension installation capability')
    if name == 'audit' and ent.get('com.apple.developer.endpoint-security.client') is not True:
        raise SystemExit('audit: profile lacks approved Endpoint Security capability')
    teams.append(team)
    selected = {key:value for key,value in ent.items() if key in ['com.apple.application-identifier','application-identifier','com.apple.developer.team-identifier','com.apple.developer.system-extension.install','com.apple.developer.endpoint-security.client']}
    with (root/(name+'.entitlements')).open('wb') as f: plistlib.dump(selected,f)
if len(set(teams)) != 1: raise SystemExit('Host and audit extension must belong to the same team')
(root/'team').write_text(teams[0])
PY
TEAM_ID="$(cat "$PACKAGE_DIR/team")"
xcodebuild -project AILock.xcodeproj -scheme "$TARGET" -configuration Release \
    -derivedDataPath "$PACKAGE_DIR/derived" CODE_SIGNING_ALLOWED=NO \
    DEVELOPMENT_TEAM="$TEAM_ID" ARCHS=arm64 ONLY_ACTIVE_ARCH=NO build > "$PACKAGE_DIR/build.log" 2>&1 || {
    tail -35 "$PACKAGE_DIR/build.log" >&2; exit 1;
}
EXTENSION="$PACKAGE_DIR/derived/Build/Products/Release/$TARGET.systemextension"
cp "$AILOCK_AUDIT_PROFILE" "$EXTENSION/Contents/embedded.provisionprofile"
# macOS only replaces an installed extension whose version differs, so follow the host version.
for key in CFBundleShortVersionString CFBundleVersion; do
    /usr/libexec/PlistBuddy -c "Set :$key $(/usr/libexec/PlistBuddy -c "Print :$key" "$APP/Contents/Info.plist")" "$EXTENSION/Contents/Info.plist"
done
/usr/libexec/PlistBuddy -c "Set :NSEndpointSecurityMachServiceName $TEAM_ID.com.laogu.ailock.auditprototype" "$EXTENSION/Contents/Info.plist"
codesign --force --options runtime --timestamp --entitlements "$PACKAGE_DIR/audit.entitlements" --sign "$SIGN_ID" "$EXTENSION"
codesign --verify --strict "$EXTENSION"
# Ensure the actual signing certificate is authorized by each profile.
codesign --display --extract-certificates="$PACKAGE_DIR/cert-" "$EXTENSION"
python3 - "$PACKAGE_DIR" <<'PY'
import pathlib, plistlib, sys
root=pathlib.Path(sys.argv[1]); certificate=(root/'cert-0').read_bytes()
for name in ['host','audit']:
    profile=plistlib.loads((root/(name+'.plist')).read_bytes())
    if certificate not in profile.get('DeveloperCertificates', []): raise SystemExit(name+': signing certificate is not authorized by profile')
PY
mkdir -p "$APP/Contents/Library/SystemExtensions"
# Copy only after validation succeeds; final signing failure remains an explicit build failure.
# sysextd only activates an embedded extension whose bundle name equals its bundle identifier.
/usr/bin/ditto "$EXTENSION" "$APP/Contents/Library/SystemExtensions/$IDENTIFIER.systemextension"
cp "$AILOCK_HOST_PROFILE" "$APP/Contents/embedded.provisionprofile"
codesign --force --options runtime --timestamp --entitlements "$PACKAGE_DIR/host.entitlements" --sign "$SIGN_ID" "$APP"
codesign --verify --deep --strict "$APP"
echo "Packaged and signed audit extension. No installation or activation performed."
