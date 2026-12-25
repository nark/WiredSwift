#!/usr/bin/env bash
#
# Builds and tests, on Linux, the Swift code that is only compiled on Windows.
#
# Works on a copy of the sources in which os(Windows) is true and os(Linux) is not, and where
# Tests/WindowsShim/stand_in.c takes the place of the C code of CWiredWindows. It finds type errors
# and mistakes in the Swift branches for Windows. It says nothing of Windows itself, nor of the
# Swift toolchain and Foundation of Windows.
#
# Usage: Scripts/simulate-windows.sh <folder for the copy, reused for the next builds> [swift test options]

set -euo pipefail

[[ "$(uname -s)" == Linux ]] || { echo "Linux only (a swift container will do)" >&2; exit 2; }
root="$(cd "$(dirname "$0")/.." && pwd)"
[[ $# -ge 1 ]] || { echo "Usage: $0 <folder> [swift test options]" >&2; exit 2; }
mkdir -p "$1"
copy="$(cd "$1" && pwd)"
shift
[[ "$copy" != "$root" ]] || { echo "Choose another folder than the sources" >&2; exit 2; }

for item in Package.swift Package.resolved Sources Tests Vendor; do
  rm -rf "${copy:?}/$item"
  cp -R "$root/$item" "$copy/$item"
done

cd "$copy"
rm Sources/CWiredWindows/*.c
cp Tests/WindowsShim/stand_in.c Sources/CWiredWindows/
grep -rlE 'os\((Windows|Linux)\)|canImport\(Glibc\)' Package.swift Sources Tests Vendor --include='*.swift' | while read -r file; do
  sed -i -E 's/os\(Linux\)/os(OpenBSD)/g; s/canImport\(Glibc\)/os(OpenBSD)/g; s/os\(Windows\)/os(Linux)/g' "$file"
done
sed -i -E 's/\.linkedLibrary\("(ws2_32|bcrypt|advapi32)"\)(, )?//g' Package.swift

# That one looks at a file of a real Windows.
swift test --skip testAnOrdinaryFileIsNotTakenForAPrivateOne "$@"
