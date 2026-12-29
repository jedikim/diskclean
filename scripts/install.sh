#!/bin/zsh
# Builds DiskClean on this Mac, installs it in the Applications folder and opens it. Run it again to update.
# Usage: scripts/install.sh [another folder]
set -e
cd "${0:A:h}/.."
if ! xcode-select -p >/dev/null 2>&1; then
  echo "Apple's command line tools are missing. Install them with this command, then run scripts/install.sh again:" >&2
  echo "  xcode-select --install" >&2
  exit 1
fi

folder=${1:-/Applications}
[[ -n $1 || -w $folder ]] || folder=$HOME/Applications
mkdir -p "$folder"
app=${folder:A}/DiskClean.app
if [[ -e $app && "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist" 2>/dev/null)" != local.diskclean.app ]]; then
  echo "$app is a different app. Move it away first." >&2
  exit 1
fi
if pgrep -qf "$app/Contents/MacOS/DiskClean"; then
  echo "DiskClean is running. Quit it and try again." >&2
  exit 1
fi

# The certificate stays in the keychain of this Mac. With it, macOS keeps the permissions of the app after an update.
scripts/make-signing-cert.sh
echo "Building. The first time takes a few minutes."
scripts/build-app.sh build/install
rm -rf "$app"
cp -R build/install/DiskClean.app "$app"
open "$app"
echo "Installed: $app"
echo "Next: System Settings > Privacy & Security > Full Disk Access > turn on DiskClean, then reopen it."
