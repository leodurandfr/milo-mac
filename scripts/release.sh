#!/usr/bin/env bash
# release.sh — build a notarized Milō Mac .dmg and (optionally) publish it as a GitHub
# Release that installed copies update themselves from.
#
#   1. archive the Release configuration (universal: arm64 + x86_64);
#   2. export it signed with Developer ID (hardened runtime + secure timestamp);
#   3. notarize the app and staple its ticket, so it opens offline from the .dmg too;
#   4. put it in the styled .dmg (scripts/dmg/template.dmg: background, volume icon,
#      Applications link, icon layout) and sign the .dmg;
#   5. notarize the .dmg and staple it;
#   6. sign the .dmg for Sparkle and write dist/appcast.xml (the in-app update feed);
#   7. with PUBLISH=1, tag vX.Y.Z and create the GitHub Release with the .dmg + appcast.xml.
#
# In-app updates: the app reads
#   https://github.com/leodurandfr/milo-mac/releases/latest/download/appcast.xml
# (SUFeedURL in Milo-Mac-Info.plist), so every release must carry its own appcast.xml —
# this script uploads it with the .dmg — and the repository must stay public. The appcast
# is signed per .dmg with an EdDSA key kept in the login keychain under the Sparkle
# account "milo-mac" (public half: SUPublicEDKey in Milo-Mac-Info.plist). Back it up with
#   <sparkle bin>/generate_keys --account milo-mac -x <file>
# and keep that file somewhere safe: losing the key means the installed copies can no
# longer verify, so no longer install, any new version.
#
# No secrets live here: notarization uses the notarytool keychain profile "milo-notary",
# created once with
#   xcrun notarytool store-credentials milo-notary --apple-id <apple-id> --team-id 7C2S8B9978
# (it asks for an app-specific password from account.apple.com).
#
# Env (all optional):
#   NOTARY_PROFILE  keychain profile name          (default: milo-notary)
#   SKIP_NOTARIZE=1 stop notarizing (local smoke test; the .dmg is then rejected by
#                   Gatekeeper, and PUBLISH is refused)
#   PUBLISH=1       tag, push the tag, create the GitHub Release and upload the files
#   NOTES_FILE=path release notes in Markdown: the GitHub Release's body, and the text
#                   Sparkle shows before installing (as plain text)
#
# The version is MARKETING_VERSION: bump it (all targets) and commit before running. The
# build number (CFBundleVersion, the one Sparkle compares) is the commit count of HEAD,
# stamped at archive time, so it always grows from one release to the next.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$REPO_ROOT/build"
DIST_DIR="$REPO_ROOT/dist"
PROJECT="$REPO_ROOT/Milo Mac.xcodeproj"
SCHEME="Milo Mac"
APP_BUNDLE="Milō.app"
DISPLAY_NAME="Milō Mac"
TEAM_ID="7C2S8B9978"
NOTARY_PROFILE="${NOTARY_PROFILE:-milo-notary}"
GITHUB_REPO="leodurandfr/milo-mac"
SPARKLE_ACCOUNT="milo-mac"
MIN_SYSTEM_VERSION="26.0"
DMG_TEMPLATE="$REPO_ROOT/scripts/dmg/template.dmg"
BUILD_NUMBER="$(git -C "$REPO_ROOT" rev-list --count HEAD)"
if [[ -n "${NOTES_FILE:-}" && ! -f "$NOTES_FILE" ]]; then
  echo "NOTES_FILE not found: $NOTES_FILE" >&2
  exit 1
fi

# xcodebuild must come from Xcode: xcode-select points at the Command Line Tools here.
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
# SwiftPM's package cache is a bare git repo; safe.bareRepository=explicit (set by some
# git configs) makes package resolution fail.
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=all

step() { printf '\n\033[1;34m▶ %s\033[0m\n' "$1"; }

notarize() { # notarize <file> <log>
  xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait --timeout 30m | tee "$2"
  if ! grep -q 'status: Accepted' "$2"; then
    local id
    id="$(awk '/^  id:/ {print $2; exit}' "$2")"
    echo "Notarization failed. Details:" >&2
    xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" >&2 || true
    exit 1
  fi
}

if [[ "${PUBLISH:-0}" == "1" ]]; then
  if [[ -n "$(git -C "$REPO_ROOT" status --porcelain)" ]]; then
    echo "Working tree is dirty — commit before publishing a release." >&2
    exit 1
  fi
  if [[ -z "${NOTES_FILE:-}" ]]; then
    echo "PUBLISH=1 needs NOTES_FILE: an update is never shipped without its notes." >&2
    exit 1
  fi
fi

rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR" "$DIST_DIR"

# ---------------------------------------------------------------------------
step "1/7 Archive (Release, build $BUILD_NUMBER)"
ARCHIVE="$BUILD_DIR/Milo.xcarchive"
xcodebuild \
  -project "$PROJECT" \
  -scheme "$SCHEME" \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -archivePath "$ARCHIVE" \
  -quiet \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
  archive

# ---------------------------------------------------------------------------
step "2/7 Export signed with Developer ID"
EXPORT_OPTIONS="$BUILD_DIR/ExportOptions.plist"
cat > "$EXPORT_OPTIONS" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>developer-id</string>
  <key>destination</key><string>export</string>
  <key>signingStyle</key><string>manual</string>
  <key>signingCertificate</key><string>Developer ID Application</string>
  <key>teamID</key><string>$TEAM_ID</string>
</dict>
</plist>
PLIST
xcodebuild -exportArchive \
  -archivePath "$ARCHIVE" \
  -exportOptionsPlist "$EXPORT_OPTIONS" \
  -exportPath "$BUILD_DIR/export" \
  -allowProvisioningUpdates \
  -quiet

APP="$BUILD_DIR/export/$APP_BUNDLE"
[[ -d "$APP" ]] || { echo "Exported app not found: $APP" >&2; exit 1; }
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")"
TAG="v$VERSION"
echo "  version $VERSION ($BUILD)"
if [[ "${PUBLISH:-0}" == "1" ]] && git -C "$REPO_ROOT" rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
  echo "Tag $TAG already exists: bump MARKETING_VERSION first." >&2
  exit 1
fi

codesign --verify --deep --strict --verbose=2 "$APP"
codesign --display --verbose=2 "$APP" 2>&1 | grep -E '^(Authority=Developer ID Application|Timestamp|Runtime Version)'

# ---------------------------------------------------------------------------
step "3/7 Notarize + staple the app"
if [[ "${SKIP_NOTARIZE:-0}" == "1" ]]; then
  echo "  SKIP_NOTARIZE=1 → skipped."
else
  ditto -c -k --keepParent "$APP" "$BUILD_DIR/app.zip"
  notarize "$BUILD_DIR/app.zip" "$BUILD_DIR/notarytool-app.log"
  xcrun stapler staple "$APP"
  spctl --assess --verbose=2 "$APP"
fi

# ---------------------------------------------------------------------------
step "4/7 Build the .dmg from scripts/dmg/template.dmg"
DMG="$DIST_DIR/Milo-$VERSION.dmg"
RW="$BUILD_DIR/rw.dmg"
rm -f "$DMG" "$RW"
hdiutil convert "$DMG_TEMPLATE" -format UDRW -o "$RW" -quiet
hdiutil resize -size 80m "$RW" >/dev/null 2>&1
MOUNT="$(hdiutil attach "$RW" -nobrowse -noverify -noautoopen | awk -F'\t' '/\/Volumes\// {print $NF}')"
[[ -d "$MOUNT" ]] || { echo "Could not mount the template." >&2; exit 1; }
# The template's .DS_Store places the icon by name: the app must keep its name.
ditto "$APP" "$MOUNT/$APP_BUNDLE"
sync
hdiutil detach "$MOUNT" -quiet
hdiutil convert "$RW" -format UDZO -imagekey zlib-level=9 -o "$DMG" -quiet
# Sign with the exact certificate the export used (matching the identity by name trips
# over the accented "é" and over duplicate Developer ID certificates).
( cd "$BUILD_DIR" && codesign -d --extract-certificates="$BUILD_DIR/cert" "$APP" 2>/dev/null )
IDENTITY="$(shasum -a 1 "$BUILD_DIR/cert0" | awk '{print toupper($1)}')"
codesign --force --timestamp --sign "$IDENTITY" "$DMG"
echo "  → $DMG"

# ---------------------------------------------------------------------------
step "5/7 Notarize + staple the .dmg"
if [[ "${SKIP_NOTARIZE:-0}" == "1" ]]; then
  echo "  SKIP_NOTARIZE=1 → skipped (the .dmg will be rejected by Gatekeeper)."
else
  notarize "$DMG" "$BUILD_DIR/notarytool-dmg.log"
  xcrun stapler staple "$DMG"
  xcrun stapler validate "$DMG"
  spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
fi
shasum -a 256 "$DMG" | tee "$DMG.sha256"

# ---------------------------------------------------------------------------
step "6/7 Sparkle signature + appcast"
# Sparkle's command-line tools ship in the package's binary artifact, which the archive
# above has just resolved into DerivedData.
SPARKLE_BIN="${SPARKLE_BIN:-$(dirname "$(ls -t ~/Library/Developer/Xcode/DerivedData/Milo_Mac-*/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update 2>/dev/null | head -1)")}"
[[ -x "$SPARKLE_BIN/sign_update" ]] || { echo "Sparkle's sign_update not found (set SPARKLE_BIN)." >&2; exit 1; }
# Signs the final, stapled .dmg: stapling after this would invalidate the signature.
SIGNATURE_ATTRS="$("$SPARKLE_BIN/sign_update" --account "$SPARKLE_ACCOUNT" "$DMG")"
[[ "$SIGNATURE_ATTRS" == *'sparkle:edSignature='* ]] || { echo "sign_update failed: $SIGNATURE_ATTRS" >&2; exit 1; }
DMG_URL="https://github.com/$GITHUB_REPO/releases/download/$TAG/$(basename "$DMG")"
APPCAST="$DIST_DIR/appcast.xml"
DESCRIPTION=""
if [[ -n "${NOTES_FILE:-}" ]]; then
  NOTES_ESCAPED="$(sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' "$NOTES_FILE")"
  DESCRIPTION="      <description sparkle:format=\"plain-text\">$NOTES_ESCAPED</description>"
fi
cat > "$APPCAST" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>$DISPLAY_NAME</title>
    <item>
      <title>$DISPLAY_NAME $VERSION</title>
      <pubDate>$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')</pubDate>
      <sparkle:version>$BUILD</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$MIN_SYSTEM_VERSION</sparkle:minimumSystemVersion>
      <sparkle:fullReleaseNotesLink>https://github.com/$GITHUB_REPO/releases/tag/$TAG</sparkle:fullReleaseNotesLink>
$DESCRIPTION
      <enclosure url="$DMG_URL" type="application/octet-stream" $SIGNATURE_ATTRS />
    </item>
  </channel>
</rss>
XML
xmllint --noout "$APPCAST"
echo "  → $APPCAST (build $BUILD)"

# ---------------------------------------------------------------------------
step "7/7 GitHub Release"
if [[ "${PUBLISH:-0}" != "1" ]]; then
  echo "  PUBLISH=1 not set → skipped."
elif [[ "${SKIP_NOTARIZE:-0}" == "1" ]]; then
  echo "Refusing to publish a .dmg that isn't notarized." >&2
  exit 1
else
  if [[ "$(gh repo view "$GITHUB_REPO" --json visibility --jq .visibility)" != "PUBLIC" ]]; then
    echo "  warning: $GITHUB_REPO is not public: installed apps can't download this update." >&2
  fi
  git -C "$REPO_ROOT" push origin HEAD
  git -C "$REPO_ROOT" tag -a "$TAG" -m "$DISPLAY_NAME $TAG"
  git -C "$REPO_ROOT" push origin "$TAG"
  # appcast.xml goes up with the .dmg: releases/latest/download/appcast.xml must never
  # point at a release without one.
  gh release create "$TAG" "$DMG" "$APPCAST" \
    --repo "$GITHUB_REPO" \
    --title "$DISPLAY_NAME $TAG" \
    --notes-file "$NOTES_FILE"
  gh release view "$TAG" --repo "$GITHUB_REPO" --json url --jq .url
fi

step "Done: $DMG"
