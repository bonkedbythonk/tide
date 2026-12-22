#!/bin/zsh
# Builds a release binary and wraps it in an app.
#   ./run.sh            "Tide Dev.app", opened: its own sign-in, settings and queue,
#                       so trying a change leaves the Tide you listen with alone
#   ./run.sh --install  Tide.app in /Applications, the one to listen with
#   ./run.sh --package  Tide.app here, for Scripts/release.sh
set -e
cd "${0:A:h}"
swift build -c release
name=Tide id=local.music-sample
case $1 in
  --install)
    app=.build/Tide.app
    if pgrep -f '^/Applications/Tide.app/' >/dev/null; then
      echo "Quit Tide first, then run this again." >&2; exit 1
    fi ;;
  --package) app=Tide.app ;;
  *) name="Tide Dev" id=local.music-sample.dev app="Tide Dev.app" ;;
esac
version=$(cat version.txt)
rm -rf $app
mkdir -p $app/Contents/MacOS $app/Contents/Resources
cp .build/release/MusicSample $app/Contents/MacOS/
cp Branding/Icon.icns THIRD_PARTY_NOTICES.txt $app/Contents/Resources/
cat > $app/Contents/Info.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>$name</string>
<key>CFBundleDisplayName</key><string>$name</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>$version</string>
<key>CFBundleIconFile</key><string>Icon</string>
<!-- Kept from the sample days: the sign-in cookies and settings live under this id. -->
<key>CFBundleIdentifier</key><string>$id</string>
<key>CFBundleExecutable</key><string>MusicSample</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSLocalNetworkUsageDescription</key><string>Tide on Apple TV plays through this Mac over your home network.</string>
<key>NSBonjourServices</key><array><string>_tide._tcp</string></array>
</dict></plist>
EOF
case $1 in
  --install)
    codesign --force --deep -s - $app
    rm -rf /Applications/Tide.app
    mv $app /Applications/
    echo "Installed Tide $version in /Applications." ;;
  --package) ;;
  *) open $app ;;
esac
