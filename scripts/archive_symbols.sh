#!/bin/bash
set -euo pipefail

app="$1"
output="$2"
name=$(basename "$app" .app)
binary="$app/$name"
if [[ -d "$app/Contents/MacOS" ]]; then
  binary="$app/Contents/MacOS/$name"
fi

uuids() {
  xcrun dwarfdump --uuid "$1" | awk '/^UUID:/ { print $2, $3 }' | sort
}

expected=$(uuids "$binary")
actual=$(uuids "$app.dSYM")
if [[ -z "$expected" || "$expected" != "$actual" ]]; then
  echo "dSYM UUID mismatch: $expected / $actual" >&2
  exit 1
fi

echo "${name}: $actual"
ditto -c -k --keepParent "$app.dSYM" "$output"
