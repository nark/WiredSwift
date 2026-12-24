#!/usr/bin/env bash
#
# Compiles the C code that only exists on Windows (CWiredWindows, CWiredPQ) with MinGW-w64 and,
# when Wine is there or when this runs on Windows, runs its test. No Swift toolchain is needed.
#
# This is a quick check from a Mac or Linux. It does not replace a build on Windows: neither the
# compiler, the headers nor the system are those of a real one.
#
# Usage: Scripts/check-windows-shim.sh [output folder]

set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:-$(mktemp -d)}"
cc="${WINDOWS_CC:-x86_64-w64-mingw32-gcc}"

command -v "$cc" >/dev/null || { echo "$cc not found (Homebrew: mingw-w64, Debian: gcc-mingw-w64-x86-64)" >&2; exit 2; }
mkdir -p "$out"

"$cc" -std=c11 -O2 -Wall -Wextra -Werror -static \
  -I "$root/Sources/CWiredWindows/include" -I "$root/Sources/CWiredPQ/include" -I "$root/Sources/CWiredPQ" \
  "$root"/Sources/CWiredWindows/*.c "$root"/Sources/CWiredPQ/*.c "$root/Tests/WindowsShim/shim_test.c" \
  -lws2_32 -lbcrypt -ladvapi32 -o "$out/shim_test.exe"
echo "Built $out/shim_test.exe"

case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) "$out/shim_test.exe" ;;
  *) if command -v wine >/dev/null; then wine "$out/shim_test.exe"; else echo "Wine not found: compiled only, not run."; fi ;;
esac
