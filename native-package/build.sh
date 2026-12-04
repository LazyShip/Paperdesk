#!/bin/bash
set -euo pipefail

if [[ $# != 2 ]]; then
    echo "Usage: $0 {app|pkg|dmg|zip} output-path" >&2
    exit 2
fi
kind="$1"
case "$kind" in app|pkg|dmg|zip) ;; *) echo "Unknown build format: $kind" >&2; exit 2 ;; esac
if [[ "$2" != *."$kind" ]]; then
    echo "Output path must end in .$kind" >&2
    exit 2
fi
mkdir -p "$(dirname "$2")"
output="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
if [[ "$kind" == app && ( -e "$output" || -L "$output" ) ]]; then
    echo "Application output already exists: $output" >&2
    exit 2
fi
source_dir="$(cd "$(dirname "$0")" && pwd)"
library_dir="$source_dir/../paperdesk"
# Build outside cloud-synced folders that may attach Finder metadata to bundles.
staging="$(/usr/bin/mktemp -d /private/tmp/paperdesk-build.XXXXXX)"
trap 'rm -rf "$staging"' EXIT

name='阅档'
root="$staging/payload"
app="$root/$name.app"
contents="$app/Contents"
resources="$contents/Resources"
mkdir -p "$contents/MacOS" "$resources/web"
cp "$source_dir/Info.plist" "$contents/Info.plist"
/usr/bin/plutil -lint "$contents/Info.plist"
get_info() { /usr/libexec/PlistBuddy -c "Print :$1" "$contents/Info.plist"; }
executable="$(get_info CFBundleExecutable)"
identifier="$(get_info CFBundleIdentifier)"
component_version="$(get_info CFBundleVersion)"
version="$(get_info CFBundleShortVersionString)"
minimum_os="$(get_info LSMinimumSystemVersion)"

cp "$library_dir/translation.example.json" "$resources/"
cp "$library_dir/web"/{index.html,style.css,app.js,login.html,login.css,login.js} "$resources/web/"

compiler=(/usr/bin/xcrun --sdk macosx clang -O2 -fobjc-arc -fblocks)
universal=(-arch arm64 -arch x86_64 "-mmacosx-version-min=$minimum_os")
"${compiler[@]}" -framework AppKit -framework CoreGraphics -framework ImageIO "$source_dir/icon.m" -o "$staging/draw-icon"
"$staging/draw-icon" "$resources/AppIcon.icns"
"${compiler[@]}" "${universal[@]}" -framework AppKit -framework PDFKit -framework Vision -framework CoreGraphics \
    "$library_dir/extract.m" "$library_dir/layout_regions.m" "$library_dir/layout_tables.m" "$library_dir/ligatures.m" -lz -o "$resources/extract"
"${compiler[@]}" "${universal[@]}" -framework AppKit -framework PDFKit -framework CoreGraphics -framework ImageIO -lsqlite3 \
    "$source_dir/render.m" -o "$resources/render"
"${compiler[@]}" "${universal[@]}" -framework AppKit -lsqlite3 "$source_dir/location.m" "$source_dir/uninstall.m" -o "$resources/uninstall"
"${compiler[@]}" "${universal[@]}" -framework AppKit -framework ServiceManagement -framework Security -framework WebKit -framework UniformTypeIdentifiers -lsqlite3 \
    "$source_dir/location.m" "$source_dir/launcher.m" "$source_dir/server.m" "$source_dir/worker.m" "$source_dir/title.m" "$source_dir/metadata_topics.m" "$source_dir/profiles.m" "$source_dir/translation_text.m" "$source_dir/translation_math.m" "$source_dir/table_text.m" -o "$contents/MacOS/$executable"
/usr/bin/lipo "$resources/extract" -verify_arch arm64 x86_64
/usr/bin/lipo "$resources/render" -verify_arch arm64 x86_64
/usr/bin/lipo "$resources/uninstall" -verify_arch arm64 x86_64
/usr/bin/lipo "$contents/MacOS/$executable" -verify_arch arm64 x86_64

# Finder metadata can be inherited by copied inputs and prevents bundle signing.
/usr/bin/xattr -cr "$app"
sign_app=(--force --sign -)
if [[ -n "${PAPERDESK_APPLICATION_IDENTITY:-}" ]]; then
    sign_app=(--force --options runtime --timestamp --sign "$PAPERDESK_APPLICATION_IDENTITY")
fi
/usr/bin/codesign "${sign_app[@]}" "$resources/extract"
/usr/bin/codesign "${sign_app[@]}" "$resources/render"
/usr/bin/codesign "${sign_app[@]}" "$resources/uninstall"
/usr/bin/codesign "${sign_app[@]}" "$app"
/usr/bin/codesign --verify --deep --strict "$app"

case "$kind" in
    app)
        /usr/bin/ditto "$app" "$output"
        ;;
    pkg)
        /usr/bin/pkgbuild --analyze --root "$root" "$staging/components.plist"
        if ! /usr/libexec/PlistBuddy -c 'Set :0:BundleIsRelocatable false' "$staging/components.plist" 2>/dev/null; then
            /usr/libexec/PlistBuddy -c 'Add :0:BundleIsRelocatable bool false' "$staging/components.plist"
        fi
        /usr/bin/pkgbuild --root "$root" --component-plist "$staging/components.plist" \
            --install-location /Applications --identifier "$identifier.installer" \
            --version "$component_version" "$staging/Paperdesk-component.pkg"
        cat > "$staging/Distribution" <<XML
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
  <title>$name $version</title>
  <options customize="never" require-scripts="false" hostArchitectures="arm64,x86_64"/>
  <domains enable_anywhere="false" enable_currentUserHome="false" enable_localSystem="true"/>
  <allowed-os-versions><os-version min="$minimum_os"/></allowed-os-versions>
  <choices-outline><line choice="app"/></choices-outline>
  <choice id="app" title="$name"><pkg-ref id="$identifier.installer"/></choice>
  <pkg-ref id="$identifier.installer" version="$component_version">Paperdesk-component.pkg</pkg-ref>
</installer-gui-script>
XML
        sign_installer=()
        if [[ -n "${PAPERDESK_INSTALLER_IDENTITY:-}" ]]; then
            sign_installer=(--sign "$PAPERDESK_INSTALLER_IDENTITY")
        fi
        /usr/bin/productbuild ${sign_installer[@]+"${sign_installer[@]}"} --distribution "$staging/Distribution" \
            --package-path "$staging" "$staging/installer.pkg"
        mv -f "$staging/installer.pkg" "$output"
        ;;
    dmg)
        ln -s /Applications "$root/Applications"
        /usr/bin/hdiutil create -ov -format UDZO -volname "$name" -srcfolder "$root" "$staging/installer.dmg"
        /usr/bin/hdiutil verify "$staging/installer.dmg"
        mv -f "$staging/installer.dmg" "$output"
        ;;
    zip)
        /usr/bin/ditto -c -k --keepParent "$app" "$staging/application.zip"
        mv -f "$staging/application.zip" "$output"
        ;;
esac
printf 'Built %s\n' "$output"
