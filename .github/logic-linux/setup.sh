#!/usr/bin/env bash
# Prepares a GitHub Ubuntu machine for Scripts/*-tests/run.sh: zsh, SQLite, the modules in stubs/
# (the workflow caches their build) and the xcrun stand-in on the PATH.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
swiftc --version
sudo apt-get update -qq
sudo apt-get install -y -qq zsh libsqlite3-dev > /dev/null
(cd "$here/stubs" && swift build -c release)
lib="$(cd "$here/stubs" && swift build -c release --show-bin-path)"
tools="$RUNNER_TEMP/logic-linux"
mkdir -p "$tools/bin" "$tools/sqlite"
cat > "$tools/sqlite/module.modulemap" <<'M'
module SQLite3 [system] {
  header "/usr/include/sqlite3.h"
  link "sqlite3"
  export *
}
M
install -m 755 "$here/xcrun" "$tools/bin/xcrun"
flags=(-I "$lib" -I "$lib/Modules" -I "$tools/sqlite" -L "$lib" -lLogicLinuxStubs -Xlinker -rpath -Xlinker "$lib")
# swift-crypto's C modules, which its Swift module refers to.
for map in $(find "$here/stubs/.build/checkouts/swift-crypto/Sources" "$lib" -name module.modulemap -not -path '*/linux/*' | sort -u); do
  flags+=(-Xcc "-fmodule-map-file=$map" -Xcc -I -Xcc "$(dirname "$map")")
done
printf '%s\n' "${flags[@]}" > "$tools/flags"
echo "LOGIC_LINUX_FLAGS=$tools/flags" >> "$GITHUB_ENV"
echo "$tools/bin" >> "$GITHUB_PATH"
