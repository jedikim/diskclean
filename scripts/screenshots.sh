#!/bin/zsh
# Takes the screenshots of the manual with sample data, in English and Korean, into docs/images.
# The terminal needs permission to record the screen (Privacy & Security > Screen & System Audio Recording).
set -e
cd "${0:A:h}/.."
app=build/screenshots/DiskClean.app
scripts/build-app.sh build/screenshots >/dev/null
work=$(mktemp -d)
trap 'rm -rf "$work"; pkill -f "$PWD/$app/Contents/MacOS/DiskClean -demo" || true' EXIT
cat > "$work/windows.swift" <<'SWIFT'
// Prints the numbers of a process's windows, the frontmost first.
import CoreGraphics
let pid = Int32(CommandLine.arguments[1])!
for window in CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]] where window[kCGWindowOwnerPID as String] as? Int32 == pid {
    if (window[kCGWindowBounds as String] as! [String: Double])["Height"]! > 200 { print(window[kCGWindowNumber as String]!) }
}
SWIFT
swiftc -o "$work/windows" "$work/windows.swift"
mkdir -p docs/images

shoot() {  # language, screen
  "$PWD/$app/Contents/MacOS/DiskClean" -demo $2 -AppleLanguages "($1)" -AppleLocale $1 -NSRequiresAquaSystemAppearance YES -ApplePersistenceIgnoreState YES >/dev/null 2>&1 &
  local pid=$!
  sleep 4
  screencapture -x -o -l "$("$work/windows" $pid | head -1)" "$work/$2-$1.png"
  kill $pid
  sips --resampleWidth $(( $(sips -g pixelWidth "$work/$2-$1.png" | awk '/pixelWidth/{print $2}') * 2 / 3 )) "$work/$2-$1.png" --out "docs/images/$2-$1.png" >/dev/null
  # Of a sheet, keep only the sheet.
  case $2 in
    storage|setup) sips --cropToHeightWidth 600 860 "docs/images/$2-$1.png" >/dev/null ;;
    review) sips --cropToHeightWidth 800 940 "docs/images/$2-$1.png" >/dev/null ;;
  esac
  echo "docs/images/$2-$1.png"
}
screens=("$@")
(( $# )) || screens=(recommend map history setup review)
for language in en ko; do
  for screen in $screens; do shoot $language $screen & done
  wait
done
