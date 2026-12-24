#!/bin/zsh
# Makes the drag-to-install DMG that scaleninja.com/drivesync offers. In
# order, stopping at the first failure:
#
#   1. Without an app path: archives a Release build signed with the team's
#      Developer ID Application certificate, notarises it and staples it. The
#      archive, with its dSYMs, stays in build/dmg/.
#   2. Checks the app: version and build match the project, valid signature by
#      the project's team (DEVELOPMENT_TEAM in the pbxproj) with Developer ID,
#      the bundled dsync signed for the sandbox, notarised and stapled, accepted
#      by Gatekeeper.
#   3. Renders the background at 1x and 2x (one HiDPI TIFF) with AppKit.
#   4. dmgbuild writes the window layout (.DS_Store) itself. Finder's scripting
#      (create-dmg's route) doesn't save a background picture on macOS 27.
#      dmgbuild is pip-installed into build/dmgbuild-venv on the first run.
#   5. Signs the DMG with the certificate that signed the app, notarises and
#      staples it, and checks Gatekeeper accepts it.
#   6. Mounts the result and checks the app inside is still valid and stapled.
#
# Usage: Tools/make-dmg.sh [options] [PATH/TO/DriveSync.app]
#   PATH/TO/DriveSync.app  package this app, already notarised and stapled,
#                          instead of building one
#   --out FILE             the DMG (default: ./DriveSync-<version>-<build>.dmg)
#   --icon FILE            the logo at the top (default: the app's own icon)
#   --company-logo FILE|URL  the footer logo, SVG or PNG
#                          (default: https://scaleninja.com/logo.svg)
#   --team-id ID           expected signing team (default: from the pbxproj)
#   --identity SHA1        signing certificate (default: the one that signed the
#                          app; for a build, the team's Developer ID Application
#                          certificate that expires last)
#   --notary-profile NAME  notarytool keychain profile (default: scaleninja-notary,
#                          or $DRIVESYNC_NOTARY_PROFILE)
#   --no-notarize          sign, but don't notarise or staple anything
#   --preview              only write <out>.preview.png: the background with the
#                          icons drawn where Finder puts them; no DMG
#   --dev                  accept an app that isn't Developer ID signed or
#                          notarised, and build one ad-hoc signed (layout
#                          testing; implies --no-notarize)
set -euo pipefail

ROOT=${0:A:h:h}
NAME=DriveSync
PROJECT="$ROOT/$NAME.xcodeproj"
PBXPROJ="$PROJECT/project.pbxproj"

DMGBUILD_VERSION=1.6.5
DMGBUILD_VENV="$ROOT/build/dmgbuild-venv"

# The background and Finder window, in points. Icon positions are icon centres.
WIN_W=680 WIN_H=400
# The stored window height includes the title bar and the space Finder
# reserves below it.
WINDOW_EXTRA_H=60
ICON_SIZE=100
APP_X=170 APP_Y=212
APPS_X=510 APPS_Y=212

OUT=""
ICON=""
COMPANY_LOGO=https://scaleninja.com/logo.svg
TEAM_ID=""
IDENTITY=""
NOTARY_PROFILE=${DRIVESYNC_NOTARY_PROFILE:-scaleninja-notary}
NOTARIZE=1
PREVIEW=0
DEV=0
APP=""

SELF=${0:A}   # inside a zsh function $0 is the function's name
usage() { sed -n '2,/^set -euo/p' "$SELF" | sed '$d' | sed 's/^# \{0,1\}//'; }
value() {
  [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || { echo "error: $1 needs a value (see --help)" >&2; exit 2; }
}
while (( $# )); do
  case "$1" in
    --out) value "$@"; OUT=${2:a}; shift ;;
    --icon) value "$@"; ICON=${2:a}; shift ;;
    --company-logo) value "$@"; COMPANY_LOGO=$2; shift ;;
    --team-id) value "$@"; TEAM_ID=$2; shift ;;
    --identity) value "$@"; IDENTITY=$2; shift ;;
    --notary-profile) value "$@"; NOTARY_PROFILE=$2; shift ;;
    --no-notarize) NOTARIZE=0 ;;
    --preview) PREVIEW=1; DEV=1; NOTARIZE=0 ;;   # needs an icon and a version, not a certificate
    --dev) DEV=1; NOTARIZE=0 ;;
    -h|--help) usage; exit 0 ;;
    --*) echo "error: unknown argument $1 (see --help)" >&2; exit 2 ;;
    *) [[ -z "$APP" ]] || { echo "error: only one app, got $APP and $1" >&2; exit 2; }; APP=${1:a:A} ;;
  esac
  shift
done
APP=${APP%/}
BUILD_APP=0
[[ -n "$APP" ]] || BUILD_APP=1

die() { echo "✗ $1" >&2; exit 1; }
ok() { echo "  ✓ $1"; }
plist() { /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null || true; }

(( BUILD_APP )) || [[ -d "$APP/Contents" && "$APP" == *.app ]] || die "$APP isn't an app bundle"
[[ -z "$ICON" || -s "$ICON" ]] || die "the icon $ICON is missing"

# xcodebuild needs a full Xcode, also when xcode-select points at the Command Line Tools.
if [[ -z "${DEVELOPER_DIR:-}" ]] && ! xcodebuild -version >/dev/null 2>&1; then
  [[ -d /Applications/Xcode.app ]] || die "xcodebuild needs Xcode: install it, or set DEVELOPER_DIR"
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

TMP=$(mktemp -d -t drivesync-dmg)
DEV_NODE=""
cleanup() {
  [[ -n "$DEV_NODE" ]] && hdiutil detach "$DEV_NODE" -force >/dev/null 2>&1 || true
  rm -rf "$TMP"
}
trap cleanup EXIT

# The app target's version and build number, so a stale app isn't packaged.
# The build number matters as much as the version: two builds of one version
# differ only there.
pbx_app_setting() {
  awk -v key="$1" -v product="$NAME;" '/isa = XCBuildConfiguration/ { v = ""; app = 0 }
    $1 == key && $2 == "=" { v = $3 } $1 == "PRODUCT_NAME" && $3 == product { app = 1 }
    /name = / && app && v { sub(";", "", v); print v; app = 0 }' "$PBXPROJ" | sort -u
}
VERSION=$(pbx_app_setting MARKETING_VERSION)
[[ -n "$VERSION" && "$VERSION" != *$'\n'* ]] \
  || die "the pbxproj doesn't give the $NAME target exactly one MARKETING_VERSION (${VERSION//$'\n'/, })"
BUILD=$(pbx_app_setting CURRENT_PROJECT_VERSION)
[[ -n "$BUILD" && "$BUILD" != *$'\n'* ]] \
  || die "the pbxproj doesn't give the $NAME target exactly one CURRENT_PROJECT_VERSION (${BUILD//$'\n'/, })"
OUT=${OUT:-$PWD/$NAME-$VERSION-$BUILD.dmg}
[[ "$OUT" == *.dmg ]] || die "--out must end in .dmg"

if [[ -z "$TEAM_ID" ]]; then
  TEAM_ID=$({ grep -oE 'DEVELOPMENT_TEAM = [A-Z0-9]+;' "$PBXPROJ" || true; } | sed -E 's/.*= ([A-Z0-9]+);/\1/' | sort -u)
  [[ -n "$TEAM_ID" && "$TEAM_ID" != *$'\n'* ]] || die "the pbxproj doesn't name exactly one DEVELOPMENT_TEAM (${TEAM_ID//$'\n'/, }); pass --team-id"
fi

# --- 1. What the rest needs, before anything slow ----------------------------
echo "▸ Preparing $NAME $VERSION ($BUILD)"
if (( ! PREVIEW )); then
  [[ ! -e "$OUT" ]] || die "$OUT already exists; move it away or pass --out"
  if [[ "$("$DMGBUILD_VENV/bin/python3" -c 'import importlib.metadata as m; print(m.version("dmgbuild"))' 2>/dev/null)" != "$DMGBUILD_VERSION" ]]; then
    echo "  · installing dmgbuild $DMGBUILD_VERSION into ${DMGBUILD_VENV#$ROOT/}"
    rm -rf "$DMGBUILD_VENV"
    { /usr/bin/python3 -m venv "$DMGBUILD_VENV" \
        && "$DMGBUILD_VENV/bin/python3" -m pip install -q --disable-pip-version-check "dmgbuild==$DMGBUILD_VERSION"; } \
      >"$TMP/pip.log" 2>&1 || die "couldn't install dmgbuild: $(tail -5 "$TMP/pip.log")"
  fi
  ok "dmgbuild $DMGBUILD_VERSION"
fi
if (( NOTARIZE )); then
  security find-generic-password -s com.apple.gke.notary.tool \
    -a "com.apple.gke.notary.tool.saved-creds.$NOTARY_PROFILE" >/dev/null 2>&1 \
    || xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 \
    || die "notarytool profile $NOTARY_PROFILE doesn't exist; create it with: xcrun notarytool store-credentials $NOTARY_PROFILE --apple-id <id> --team-id $TEAM_ID (or pass --no-notarize)"
  ok "notarytool profile $NOTARY_PROFILE"
fi

# The team's Developer ID Application certificate that expires last, as a SHA-1:
# renewals leave several with one name, so the name would be ambiguous.
newest_developer_id() {
  local usable sha pem expiry best="" best_expiry=0
  usable=$(security find-identity -v -p codesigning \
    | sed -nE "s/^ *[0-9]+\) ([0-9A-F]{40}) \"Developer ID Application: .*\($TEAM_ID\)\"\$/\1/p" | sort -u)
  for sha in ${(f)usable}; do
    pem=$(security find-certificate -a -Z -p -c "Developer ID Application" \
      | awk -v sha="$sha" '/^SHA-1 hash: / { on = ($3 == sha) } on && /^-----BEGIN/, /^-----END/')
    expiry=$(openssl x509 -noout -enddate <<<"$pem" 2>/dev/null | cut -d= -f2)
    expiry=$(LC_ALL=C date -j -u -f "%b %e %T %Y %Z" "$expiry" +%s 2>/dev/null || echo 1)
    (( expiry > best_expiry )) && { best=$sha; best_expiry=$expiry; }
  done
  print -r -- "$best"
}

# notarize FILE-TO-SUBMIT ITEM-TO-STAPLE
notarize() {
  local id state
  echo "▸ Notarising ${2:t} (this takes a few minutes)…"
  xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait --timeout 2h \
    --output-format json >"$TMP/notary.json" 2>"$TMP/notary.err" || true
  id=$(plutil -extract id raw -o - "$TMP/notary.json" 2>/dev/null || true)
  state=$(plutil -extract status raw -o - "$TMP/notary.json" 2>/dev/null || true)
  if [[ "$state" != Accepted ]]; then
    [[ -n "$id" ]] && xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" "${OUT:r}.notary-log.json" >/dev/null 2>&1 || true
    die "notarisation: ${state:-no result} (submission ${id:-none}; $(<"$TMP/notary.err"))${id:+; Apple's log: ${OUT:r}.notary-log.json}"
  fi
  ok "accepted (submission $id)"
  xcrun stapler staple "$2" >"$TMP/staple.log" 2>&1 || die "stapling failed: $(<"$TMP/staple.log")"
  xcrun stapler validate "$2" >/dev/null 2>&1 || die "the stapled ticket of ${2:t} doesn't validate"
}

# --- 2. The app -------------------------------------------------------------
if (( BUILD_APP )); then
  if (( DEV )); then
    IDENTITY=-
    signing=(CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=)
  else
    [[ -n "$IDENTITY" ]] || IDENTITY=$(newest_developer_id)
    [[ -n "$IDENTITY" ]] || die "no Developer ID Application certificate for team $TEAM_ID in the keychain; create one in Xcode (Settings → Accounts → Manage Certificates) or pass --identity"
    signing=(CODE_SIGN_IDENTITY="$IDENTITY" DEVELOPMENT_TEAM="$TEAM_ID" OTHER_CODE_SIGN_FLAGS=--timestamp)
  fi
  ARCHIVE="$ROOT/build/dmg/$NAME-$VERSION-$BUILD$( ((DEV)) && echo -dev || true).xcarchive"
  LOG="$ROOT/build/dmg/archive.log"
  echo "▸ Archiving a Release build (log: ${LOG#$ROOT/})"
  mkdir -p "${ARCHIVE:h}"
  rm -rf "$ARCHIVE"
  # The bundled dsync is signed by a build phase that uses the same identity and flags.
  xcodebuild archive -project "$PROJECT" -scheme "$NAME" -configuration Release \
    -destination 'generic/platform=macOS' -archivePath "$ARCHIVE" -derivedDataPath "$ROOT/build/dmg/DerivedData" \
    CODE_SIGN_STYLE=Manual PROVISIONING_PROFILE_SPECIFIER= CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO "${signing[@]}" \
    >"$LOG" 2>&1 || die "the build failed: $({ grep -E 'error:|errSec' "$LOG" || tail -5 "$LOG"; } | head -5)"
  APP="$ARCHIVE/Products/Applications/$NAME.app"
  [[ -d "$APP" ]] || die "the archive has no $NAME.app"
  ok "archived, signed with $IDENTITY"
  if (( NOTARIZE )); then
    ditto -c -k --keepParent "$APP" "$TMP/$NAME.zip" || die "couldn't zip the app"
    notarize "$TMP/$NAME.zip" "$APP"
    ok "app stapled"
  fi
fi

echo "▸ Checking ${APP:t}"
INFO="$APP/Contents/Info.plist"
[[ "$(plist "$INFO" CFBundleName)" == "$NAME" ]] || die "$APP is named $(plist "$INFO" CFBundleName), not $NAME"
app_version="$(plist "$INFO" CFBundleShortVersionString) ($(plist "$INFO" CFBundleVersion))"
[[ "$app_version" == "$VERSION ($BUILD)" ]] || die "$APP is $app_version, but the project is at $VERSION ($BUILD) (an old build?)"
codesign --verify --strict --deep "$APP" 2>"$TMP/verify.err" || die "the app's signature isn't valid: $(<"$TMP/verify.err")"
# Without this the helper cannot run inside the app's sandbox, and nothing would sync.
codesign -d --entitlements - "$APP/Contents/Helpers/dsync" 2>/dev/null | grep -q com.apple.security.inherit \
  || die "the bundled dsync doesn't have the sandbox-inherit entitlement"
ok "$app_version, signature and bundled dsync valid"
if (( DEV )); then
  echo "  · --dev: not requiring Developer ID or notarisation"
else
  signature=$(codesign -dvv "$APP" 2>&1)
  app_team=$(sed -n 's/^TeamIdentifier=//p' <<<"$signature")
  [[ "$app_team" == "$TEAM_ID" ]] || die "the app is signed by team ${app_team:-none}, not $TEAM_ID"
  grep -q '^Authority=Developer ID Application:' <<<"$signature" \
    || die "the app isn't signed with Developer ID Application ($(sed -n '1s/^Authority=//p' <<<"$(grep '^Authority=' <<<"$signature")"))"
  ok "signed by team $TEAM_ID with Developer ID"
  if (( NOTARIZE )) || (( ! BUILD_APP )); then
    xcrun stapler validate "$APP" >/dev/null 2>&1 || die "the app has no valid stapled notarisation ticket (run without an app path to build and notarise one)"
    assessment=$(spctl -a -vv -t exec "$APP" 2>&1 || true)
    [[ "$assessment" == *": accepted"* && "$assessment" == *"Notarized Developer ID"* ]] \
      || die "Gatekeeper doesn't accept the app: $assessment"
    ok "notarised and stapled, accepted by Gatekeeper"
  fi
fi

# The DMG is signed with the very certificate the app was.
if [[ -z "$IDENTITY" ]] && (( ! PREVIEW )); then
  if ( cd "$TMP" && codesign -d --extract-certificates=cert "$APP" 2>/dev/null ) && [[ -s "$TMP/cert0" ]]; then
    IDENTITY=$(shasum -a 1 "$TMP/cert0" | cut -c1-40 | tr 'a-f' 'A-F')
    security find-identity -v -p codesigning | grep -q "$IDENTITY" \
      || die "the certificate that signed the app ($IDENTITY) isn't in the keychain with its private key; pass --identity"
  else
    (( DEV )) || die "can't read the app's signing certificate"
    IDENTITY=-   # an ad-hoc signed app has none
  fi
fi

icns=$(plist "$INFO" CFBundleIconFile)
icns="$APP/Contents/Resources/${icns%.icns}.icns"
[[ -f "$icns" ]] || die "the app has no icon at ${icns#$APP/}"
ICON=${ICON:-$icns}

# --- 3. Background ----------------------------------------------------------
echo "▸ Rendering the background"
LOGO="$TMP/company-logo.${${COMPANY_LOGO:e}:-svg}"
if [[ "$COMPANY_LOGO" == http*://* ]]; then
  curl -fsSL --max-time 30 -o "$LOGO" "$COMPANY_LOGO" || die "couldn't download $COMPANY_LOGO (pass --company-logo FILE)"
else
  [[ -s "$COMPANY_LOGO" ]] || die "the company logo $COMPANY_LOGO is missing"
  cp "$COMPANY_LOGO" "$LOGO"
fi

cat >"$TMP/background.swift" <<'SWIFT'
import AppKit

let args = CommandLine.arguments
func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("✗ \(message)\n".utf8))
    exit(1)
}
guard args.count == 8 else { fail("usage: background OUT ICON LOGO TITLE VERSION GEOMETRY PREVIEW-APP|-") }
let (out, iconPath, logoPath, title, version) = (args[1], args[2], args[3], args[4], args[5])
let g = args[6].split(separator: ",").map { CGFloat(Double($0)!) }
let (width, height, iconSize) = (g[0], g[1], g[2])
let (app, apps) = (CGPoint(x: g[3], y: g[4]), CGPoint(x: g[5], y: g[6]))
let previewApp = args[7] == "-" ? nil : args[7]

guard let icon = NSImage(contentsOfFile: iconPath) else { fail("can't read \(iconPath)") }
guard let logo = NSImage(contentsOfFile: logoPath) else { fail("can't read \(logoPath)") }

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}
let brand = 0x3692BC as UInt32

func text(_ string: String, size: CGFloat, weight: NSFont.Weight, color: NSColor, kern: CGFloat = 0) -> NSAttributedString {
    NSAttributedString(string: string, attributes: [
        .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color, .kern: kern,
    ])
}
func drawCentered(_ string: NSAttributedString, x: CGFloat, y: CGFloat) {
    let size = string.size()
    string.draw(at: CGPoint(x: x - size.width / 2, y: y))
}
func drawImage(_ image: NSImage, in rect: CGRect) {
    image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
}

// Top-left origin, in points, so the layout reads like Finder's coordinates.
func draw() {
    let bounds = CGRect(x: 0, y: 0, width: width, height: height)
    NSGradient(colors: [color(0xFBFCFE), color(0xEDF1F6)])!.draw(in: bounds, angle: 90)
    // A soft brand-coloured glow behind the icons' row.
    NSGradient(colors: [color(brand, 0.10), color(brand, 0)])!
        .draw(fromCenter: CGPoint(x: width / 2, y: app.y), radius: 0,
              toCenter: CGPoint(x: width / 2, y: app.y), radius: width * 0.48, options: [])

    // Header: the app icon beside the product name, a short instruction below.
    let titleText = text(title, size: 26, weight: .bold, color: color(0x1B2230), kern: -0.3)
    let logoSide: CGFloat = 46, gap: CGFloat = 12
    let rowWidth = logoSide + gap + titleText.size().width
    let rowX = (width - rowWidth) / 2, rowY: CGFloat = 30
    drawImage(icon, in: CGRect(x: rowX, y: rowY, width: logoSide, height: logoSide))
    titleText.draw(at: CGPoint(x: rowX + logoSide + gap, y: rowY + (logoSide - titleText.size().height) / 2))
    drawCentered(text("Drag \(title) onto Applications to install it.", size: 13, weight: .regular, color: color(0x5A6375)),
                 x: width / 2, y: rowY + logoSide + 12)

    // Arrow from the app to Applications.
    let inset = iconSize / 2 + 26
    let start = CGPoint(x: app.x + inset, y: app.y), end = CGPoint(x: apps.x - inset, y: apps.y)
    color(brand, 0.75).setStroke()
    let shaft = NSBezierPath()
    shaft.move(to: start)
    shaft.line(to: CGPoint(x: end.x - 4, y: end.y))
    shaft.lineWidth = 3
    shaft.lineCapStyle = .round
    shaft.setLineDash([0.1, 9], count: 2, phase: 0)
    shaft.stroke()
    let head = NSBezierPath()
    head.move(to: CGPoint(x: end.x - 11, y: end.y - 11))
    head.line(to: end)
    head.line(to: CGPoint(x: end.x - 11, y: end.y + 11))
    head.lineWidth = 3
    head.lineCapStyle = .round
    head.lineJoinStyle = .round
    head.stroke()

    // Footer: a hairline, the company logo, the version.
    let footerTop = height - 50
    color(0x1B2230, 0.08).setFill()
    CGRect(x: 40, y: footerTop, width: width - 80, height: 1).fill()
    let logoHeight: CGFloat = 16
    let logoWidth = logoHeight * logo.size.width / max(logo.size.height, 1)
    drawImage(logo, in: CGRect(x: (width - logoWidth) / 2, y: footerTop + (50 - logoHeight) / 2,
                               width: logoWidth, height: logoHeight))
    let versionText = text("Version \(version)", size: 10.5, weight: .medium, color: color(0x8A93A3))
    versionText.draw(at: CGPoint(x: width - 40 - versionText.size().width,
                                 y: footerTop + (50 - versionText.size().height) / 2))

    // --preview: the icons and labels roughly as Finder draws them.
    if let previewApp {
        let items: [(String, NSImage, CGPoint)] = [
            (title, NSWorkspace.shared.icon(forFile: previewApp), app),
            ("Applications", NSWorkspace.shared.icon(forFile: "/Applications"), apps),
        ]
        for (label, image, centre) in items {
            drawImage(image, in: CGRect(x: centre.x - iconSize / 2, y: centre.y - iconSize / 2, width: iconSize, height: iconSize))
            drawCentered(text(label, size: 12, weight: .regular, color: .black), x: centre.x, y: centre.y + iconSize / 2 + 4)
        }
    }
}

func render(scale: CGFloat, to path: String) {
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width * scale), pixelsHigh: Int(height * scale),
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { fail("no bitmap") }
    // In points: 72 or 144 dpi, what tiffutil pairs up. The context then
    // draws in points too, already scaled to the pixels.
    rep.size = NSSize(width: width, height: height)
    NSGraphicsContext.saveGraphicsState()
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    let flipped = NSGraphicsContext(cgContext: context.cgContext, flipped: true)
    flipped.cgContext.translateBy(x: 0, y: height)
    flipped.cgContext.scaleBy(x: 1, y: -1)
    NSGraphicsContext.current = flipped
    draw()
    NSGraphicsContext.restoreGraphicsState()
    guard let png = rep.representation(using: .png, properties: [:]) else { fail("can't encode \(path)") }
    do { try png.write(to: URL(fileURLWithPath: path)) } catch { fail("can't write \(path): \(error)") }
}

if previewApp != nil {
    render(scale: 2, to: out)
} else {
    render(scale: 1, to: out + ".png")
    render(scale: 2, to: out + "@2x.png")
}
SWIFT

geometry="$WIN_W,$WIN_H,$ICON_SIZE,$APP_X,$APP_Y,$APPS_X,$APPS_Y"
if (( PREVIEW )); then
  swift "$TMP/background.swift" "${OUT:r}.preview.png" "$ICON" "$LOGO" "$NAME" "$VERSION" "$geometry" "$APP" \
    2>"$TMP/swift.err" || die "rendering failed: $(<"$TMP/swift.err")"
  echo "▸ ${OUT:r}.preview.png"
  exit 0
fi
swift "$TMP/background.swift" "$TMP/background" "$ICON" "$LOGO" "$NAME" "$VERSION" "$geometry" - \
  2>"$TMP/swift.err" || die "rendering failed: $(<"$TMP/swift.err")"
# One TIFF with both resolutions: Finder picks the 2x one on Retina displays.
tiffutil -cathidpicheck "$TMP/background.png" "$TMP/background@2x.png" -out "$TMP/background.tiff" >/dev/null 2>&1 \
  || die "tiffutil couldn't combine the 1x and 2x backgrounds"
ok "background ${WIN_W}×${WIN_H} @1x and @2x"

# --- 4. Layout --------------------------------------------------------------
echo "▸ Building the DMG"
# Values come in as -D defines, so paths need no Python quoting.
cat >"$TMP/settings.py" <<'PY'
import os
d = defines
app = d["app"]
files = [app]
symlinks = {"Applications": "/Applications"}
icon = d["icns"]
background = d["background"]
# The deployment target is macOS 14 and lzma (ULMO) needs 10.15, so the
# smallest compression is safe.
format = "ULMO"
filesystem = "HFS+"
window_rect = ((200, 120), (int(d["win_w"]), int(d["win_h"])))
default_view = "icon-view"
show_status_bar = show_tab_view = show_toolbar = show_pathbar = show_sidebar = False
icon_size = int(d["icon_size"])
text_size = 12
arrange_by = None
x = lambda key: tuple(int(v) for v in d[key].split(","))
icon_locations = {os.path.basename(app): x("app_at"), "Applications": x("apps_at")}
# The app's extension stays as it is: hiding it sets a com.apple.FinderInfo
# xattr on the bundle, which breaks its code signature.
PY
"$DMGBUILD_VENV/bin/dmgbuild" -s "$TMP/settings.py" \
  -D app="$APP" -D icns="$icns" -D background="$TMP/background.tiff" \
  -D win_w=$WIN_W -D win_h=$((WIN_H + WINDOW_EXTRA_H)) -D icon_size=$ICON_SIZE \
  -D app_at=$APP_X,$APP_Y -D apps_at=$APPS_X,$APPS_Y \
  "$NAME" "$TMP/out.dmg" >"$TMP/dmgbuild.log" 2>&1 || {
    grep -v deprecated "$TMP/dmgbuild.log" | tail -20 >&2
    die "dmgbuild failed"
  }
ok "laid out"

# --- 5. Sign, notarise, staple -----------------------------------------------
echo "▸ Signing with $IDENTITY"
timestamp=--timestamp
[[ "$IDENTITY" == - ]] && timestamp=--timestamp=none
codesign --force --sign "$IDENTITY" $timestamp "$TMP/out.dmg" 2>"$TMP/sign.err" || die "signing the DMG failed: $(<"$TMP/sign.err")"
codesign --verify --strict "$TMP/out.dmg" 2>/dev/null || die "the DMG's signature doesn't verify"
ok "signed"
if (( NOTARIZE )); then
  notarize "$TMP/out.dmg" "$TMP/out.dmg"
  assessment=$(spctl -a -vv -t open --context context:primary-signature "$TMP/out.dmg" 2>&1 || true)
  [[ "$assessment" == *": accepted"* ]] || die "Gatekeeper doesn't accept the DMG: $assessment"
  ok "stapled, accepted by Gatekeeper"
fi

# --- 6. What users get ------------------------------------------------------
echo "▸ Checking the contents"
mkdir -p "$TMP/mnt"
DEV_NODE=$(hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$TMP/mnt" "$TMP/out.dmg" 2>"$TMP/attach.err" \
  | awk '/^\/dev\// { print $1; exit }')
[[ -n "$DEV_NODE" ]] || die "the DMG doesn't mount: $(grep -v deprecated "$TMP/attach.err")"
codesign --verify --strict --deep "$TMP/mnt/${APP:t}" 2>/dev/null || die "the app inside the DMG isn't valid"
if (( NOTARIZE )); then
  xcrun stapler validate "$TMP/mnt/${APP:t}" >/dev/null 2>&1 || die "the app inside the DMG isn't stapled"
fi
[[ "$(readlink "$TMP/mnt/Applications")" == /Applications ]] || die "the Applications link is missing"
hdiutil detach "$DEV_NODE" >/dev/null 2>&1 || hdiutil detach "$DEV_NODE" -force >/dev/null 2>&1 || true
DEV_NODE=""
ok "app valid$( ((NOTARIZE)) && echo " and stapled" || true), Applications link"

mkdir -p "${OUT:h}"
mv "$TMP/out.dmg" "$OUT"
echo "▸ $OUT ($(stat -f %z "$OUT") bytes)$( ((NOTARIZE)) || echo "; NOT notarised, don't distribute it")"
