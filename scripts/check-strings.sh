#!/bin/zsh
# Checks that every text in the app has a Korean translation, and that no translation is left over.
# The compiler lists the texts itself (-emit-localized-strings), so none can be missed.
set -e
cd "${0:A:h}/.."
work=.build/strings
rm -rf "$work/found"; mkdir -p "$work/found"
flags=(-Xswiftc -emit-localized-strings -Xswiftc -emit-localized-strings-path -Xswiftc "$PWD/$work/found")
touch Sources/DiskClean/*.swift Sources/DiskCleanCore/*.swift
if ! swift build --scratch-path "$work/build" --product DiskClean $flags >"$work/log" 2>&1; then
  grep -E 'error' "$work/log" | head -20
  exit 1
fi
/usr/bin/python3 -I - "$work/found" Resources "${1:-}" <<'PY'
import json, pathlib, plistlib, re, subprocess, sys
found, resources, dump = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3]
keys = {}
for file in found.glob("*.stringsdata"):
    for table in json.loads(file.read_text())["tables"].values():
        for entry in table:
            keys.setdefault(entry["key"], f'{pathlib.Path(file).stem}.swift:{entry["location"]["startingLine"]}')
if dump:
    pathlib.Path(dump).write_text(json.dumps(keys, ensure_ascii=False, indent=0, sort_keys=True))
def load(path):
    data = subprocess.run(["/usr/bin/plutil", "-convert", "xml1", "-o", "-", str(path)], capture_output=True, check=True).stdout
    return plistlib.loads(data)
def specifiers(text):
    """The arguments a text uses, by position, such as {1: 'lld', 2: '@'}"""
    result, position = {}, 0
    for number, kind in re.findall(r"%(?:(\d+)\$)?(lld|llu|ld|lu|lf|d|u|@|%)", text):
        if kind == "%": continue
        position += 1
        result[int(number) if number else position] = kind
    return result
problems = []
korean = load(resources / "ko.lproj/Localizable.strings")
for key in sorted(keys.keys() - korean.keys()): problems.append(f"no Korean text: {key!r} ({keys[key]})")
for key in sorted(korean.keys() - keys.keys()): problems.append(f"not used any more: {key!r}")
for key, text in korean.items():
    if specifiers(key) != specifiers(text): problems.append(f"arguments differ: {key!r} -> {text!r}")
plurals = load(resources / "en.lproj/Localizable.stringsdict")
for key, entry in plurals.items():
    if key not in keys: problems.append(f"plural not used any more: {key!r}")
counted = r"%lld (?:[\w-]+ )*?(?:items|folders|files|days|times|sockets|repositories)\b"
for key in keys:
    if re.search(counted, key) and key not in plurals: problems.append(f"no singular form: {key!r} ({keys[key]})")
print("\n".join(problems) or f"{len(keys)} texts, all translated")
sys.exit(1 if problems else 0)
PY
