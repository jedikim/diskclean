#!/bin/zsh
# Builds DiskClean.app for this Mac. Usage: scripts/build-app.sh [output folder, default build]
# To install it as well, use scripts/install.sh.
set -e
cd "${0:A:h}/.."
version=1.0.0
out=${1:-build}
app=$out/DiskClean.app
if pgrep -qf "${app:A}/Contents/MacOS/DiskClean"; then
  echo "DiskClean is running. Quit it and try again." >&2
  exit 1
fi

swift build -c release --product DiskClean
binary=$(swift build -c release --show-bin-path)/DiskClean

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$binary" "$app/Contents/MacOS/DiskClean"
# Debug information holds the paths of this Mac.
strip -S -x "$app/Contents/MacOS/DiskClean"
cp -R Resources/en.lproj Resources/ko.lproj Resources/AppIcon.icns "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.diskclean.app</string>
  <key>CFBundleName</key><string>DiskClean</string>
  <key>CFBundleDisplayName</key><string>DiskClean</string>
  <key>CFBundleExecutable</key><string>DiskClean</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$version</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>ko</string></array>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSHumanReadableCopyright</key><string>MIT License</string>
  <key>NSLocalNetworkUsageDescription</key><string>Used to move cleaned-up files to the network share you chose.</string>
  <key>NSNetworkVolumesUsageDescription</key><string>Used to move cleaned-up files to the network share you chose.</string>
  <key>NSRemovableVolumesUsageDescription</key><string>Used to move cleaned-up files to the external drive you chose.</string>
  <key>NSDesktopFolderUsageDescription</key><string>Used to find large files on your desktop.</string>
  <key>NSDocumentsFolderUsageDescription</key><string>Used to find large files in your Documents folder.</string>
  <key>NSDownloadsFolderUsageDescription</key><string>Used to find large files in your Downloads folder.</string>
</dict></plist>
PLIST

# With a certificate of its own, the app keeps Full Disk Access when it is rebuilt (scripts/make-signing-cert.sh).
identity=$(security find-identity -p codesigning | awk '/"DiskClean Local Signing"/{print $2; exit}')
if [[ -z $identity ]]; then
  echo "Note: no signing certificate, so the app gets an ad hoc signature. You will have to turn on Full Disk Access again after every build." >&2
  identity=-
fi
codesign --force --sign "$identity" "$app"
echo "${app:A}"
