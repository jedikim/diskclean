#!/bin/zsh
# Builds once and runs the test suites at the same time. With arguments, runs only those suites.
cd "${0:A:h}/.." || exit 1
log=$(mktemp -d)
trap 'rm -rf "$log"' EXIT
if ! swift build --build-tests >"$log/build" 2>&1; then
  grep -E 'error:|warning: unre' "$log/build" | cut -c1-300 | sort -u | head -30
  exit 1
fi
suites=("$@")
(( $# )) || suites=(${(f)"$(grep -hoE '^final class [A-Za-z]+Tests' Tests/*/*.swift | awk '{print $3}')"})
[[ " $suites " == *" EngineTests "* ]] && suites=(${suites:#EngineTests} "EngineTests/test[A-L]" "EngineTests/test[M-Q]" "EngineTests/test[R]" "EngineTests/test[S-Z]")
for s in $suites; do
  f=${s//[^A-Za-z]/_}
  ( swift test --skip-build --filter "DiskCleanCoreTests.$s" >"$log/$f" 2>&1; echo $? >"$log/$f.rc" ) &
done
wait
failed=0
for s in $suites; do
  f=${s//[^A-Za-z]/_}
  if [[ "$(<"$log/$f.rc")" == 0 ]] && grep -qE "Executed [1-9]" "$log/$f"; then
    echo "ok   $s: $(grep -oE 'Executed [0-9]+ tests?.*' "$log/$f" | head -1)"
  else
    failed=1
    echo "FAIL $s"
    grep -E 'error:|Fatal|crash' "$log/$f" | cut -c1-400 | head -20
    [[ -s "$log/$f" ]] && tail -3 "$log/$f" | cut -c1-300
  fi
done
exit $failed
