#!/usr/bin/env bash
# package-linux.sh: makes the Debian and RPM packages of the server from a release build.
#
#   swift build -c release --product wired3 -Xswiftc -DGRDBCUSTOMSQLITE
#   MARKETING_VERSION=3.0 BUILD_NUMBER=51 bash Scripts/package-linux.sh
#
# Meant for the swift:6.0-jammy container of the package workflow, with the packages file,
# dpkg-dev and rpm. Packages for the architecture it runs on, in out-<amd64|arm64>/.
#
# Optional: PACKAGE_NAME, MAINTAINER, DEPENDS, SERVICE_ENABLE (1/0), RPM_ENABLE (1/0),
# RPM_PACKAGE_NAME, RPM_VERSION (without the build number), RPM_RELEASE.
#
# The packages carry the Swift runtime, and a spare copy of libxml2: systems from 2026 on (Ubuntu
# 26.04) only have a later libxml2 the Swift runtime cannot use. The copy of the system, which the
# system keeps up to date, is preferred wherever there is one.
set -euo pipefail
umask 022

PROGRAM=wired3
PRODUCT=wired3
SUMMARY="Wired 3 server daemon"
DESCRIPTION="Wired 3 server for Debian, Ubuntu and RPM distributions, with a systemd service."
DEFAULT_DEPENDS="libc6 (>= 2.35), libgcc-s1, libstdc++6, libsqlite3-0, liblz4-1, zlib1g"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

# What goes in /usr/share/wired3, and the unit.
SHARED_FILES=(
  "Sources/WiredSwift/Resources/wired.xml:wired.xml"
  "Sources/wired3/banner.png:banner.png"
  "Sources/wired3/config.ini:config.ini.example"
)
SERVICE_SOURCE="Scripts/debian/wired3.service"

: "${MARKETING_VERSION:?set MARKETING_VERSION (3.0~beta25)}" "${BUILD_NUMBER:?set BUILD_NUMBER}"
PACKAGE_NAME="${PACKAGE_NAME:-$PROGRAM}"
MAINTAINER="${MAINTAINER:-Wired Team <team@example.com>}"
SERVICE_ENABLE="${SERVICE_ENABLE:-1}"
RPM_ENABLE="${RPM_ENABLE:-1}"
RPM_PACKAGE_NAME="${RPM_PACKAGE_NAME:-$PROGRAM}"
RPM_VERSION="${RPM_VERSION:-$MARKETING_VERSION}"
RPM_RELEASE="${RPM_RELEASE:-1}"
# "libc6" alone is what release settings used to say: the program needs more than that. libxml2 is
# recommended, not required, since some systems no longer have it under that name.
DEPENDS="${DEPENDS:-}"
[[ -n "$DEPENDS" && "$DEPENDS" != "libc6" ]] || DEPENDS="$DEFAULT_DEPENDS"
DEPENDS="$(sed -E 's/(^|, *)libxml2( *\([^)]*\))?(, *|$)/\1/; s/, *$//' <<< "$DEPENDS")"

case "$(uname -m)" in
  x86_64)        DEB_ARCH=amd64; RPM_ARCH=x86_64;  FILE_ARCH=x86-64 ;;
  aarch64|arm64) DEB_ARCH=arm64; RPM_ARCH=aarch64; FILE_ARCH=aarch64 ;;
  *) echo "error: unsupported architecture $(uname -m)" >&2; exit 1 ;;
esac

BIN_PATH="$(swift build -c release --show-bin-path)/$PRODUCT"
OUT_DIR="$ROOT_DIR/out-$DEB_ARCH"
WORK_DIR="$ROOT_DIR/.tmp/package-$DEB_ARCH"
LIB="usr/lib/$PROGRAM"
rm -rf "$OUT_DIR" "$WORK_DIR"
mkdir -p "$OUT_DIR" "$WORK_DIR"
file "$BIN_PATH" | grep -q "$FILE_ARCH"

# ── Files, the same in both packages ──────────────────────────────────
STAGE="$WORK_DIR/files"
mkdir -p "$STAGE/usr/local/bin" "$STAGE/$LIB/compat" "$STAGE/usr/share/$PROGRAM"
install -m 0755 "$BIN_PATH" "$STAGE/$LIB/$PROGRAM-bin"

mapfile -t SWIFT_LIBS < <(ldd "$BIN_PATH" | awk '/=> \// {print $3}' | grep '/swift/' | sort -u)
[[ ${#SWIFT_LIBS[@]} -gt 0 ]] || { echo "error: no Swift runtime library found" >&2; ldd "$BIN_PATH" >&2; exit 1; }
install -m 0644 "${SWIFT_LIBS[@]}" "$STAGE/$LIB/"

XML_LIB="$(ldd "$BIN_PATH" | awk '$1 == "libxml2.so.2" {print $3}')"
[[ -n "$XML_LIB" ]] || { echo "error: libxml2.so.2 not found" >&2; exit 1; }
mapfile -t XML_LIBS < <(ldd "$XML_LIB" | awk '$1 ~ /^lib(icuuc|icudata|lzma)\.so/ {print $3}')
install -m 0644 "$XML_LIB" "${XML_LIBS[@]}" "$STAGE/$LIB/compat/"

for entry in "${SHARED_FILES[@]}"; do
  install -m 0644 "${entry%%:*}" "$STAGE/usr/share/$PROGRAM/${entry#*:}"
done
if [[ "$SERVICE_ENABLE" == "1" ]]; then
  install -D -m 0644 "$SERVICE_SOURCE" "$STAGE/usr/lib/systemd/system/$PROGRAM.service"
fi

cat > "$STAGE/usr/local/bin/$PROGRAM" <<LAUNCHER
#!/bin/sh
# Starts $PROGRAM with the Swift runtime of its package.
libraries=/$LIB
# The libxml2 of the system when it has one the program can use, else the copy of the package.
for folder in /usr/lib/\$(uname -m)-linux-gnu /usr/lib64 /usr/lib; do
  [ -e "\$folder/libxml2.so.2" ] && found=1
done
[ -n "\${found:-}" ] || libraries="\$libraries:/$LIB/compat"
export LD_LIBRARY_PATH="\$libraries\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
exec /$LIB/$PROGRAM-bin "\$@"
LAUNCHER
chmod 0755 "$STAGE/usr/local/bin/$PROGRAM"

# ── Debian ────────────────────────────────────────────────────────────
DEB="$OUT_DIR/${PACKAGE_NAME}_${MARKETING_VERSION}+${BUILD_NUMBER}_${DEB_ARCH}.deb"
DEB_STAGE="$WORK_DIR/deb"
cp -a "$STAGE" "$DEB_STAGE"
if [[ "$SERVICE_ENABLE" == "1" ]]; then
  mkdir -p "$DEB_STAGE/lib/systemd"
  mv "$DEB_STAGE/usr/lib/systemd/system" "$DEB_STAGE/lib/systemd/system"
  rmdir "$DEB_STAGE/usr/lib/systemd"
fi
mkdir -p "$DEB_STAGE/DEBIAN"
cat > "$DEB_STAGE/DEBIAN/control" <<CONTROL
Package: $PACKAGE_NAME
Version: ${MARKETING_VERSION}+${BUILD_NUMBER}
Section: net
Priority: optional
Architecture: $DEB_ARCH
Maintainer: $MAINTAINER
Depends: $DEPENDS
Recommends: libxml2
Description: $SUMMARY
 $DESCRIPTION
CONTROL
install -m 0755 Scripts/debian/postinst Scripts/debian/prerm "$DEB_STAGE/DEBIAN/"
# copyright holds everything: it is the one file a system set up without documentation keeps.
DEB_DOC="$DEB_STAGE/usr/share/doc/$PACKAGE_NAME"
mkdir -p "$DEB_DOC"
{ cat LICENSE; echo; echo; cat NOTICE; echo; echo; cat THIRD_PARTY_LICENSES.txt; } > "$DEB_DOC/copyright"
install -m 0644 THIRD_PARTY_LICENSES.txt "$DEB_DOC/"
dpkg-deb --build --root-owner-group "$DEB_STAGE" "$DEB"

# ── RPM ───────────────────────────────────────────────────────────────
if [[ "$RPM_ENABLE" == "1" ]]; then
  RPMBUILD_DIR="$WORK_DIR/rpmbuild"
  SPEC="$RPMBUILD_DIR/SPECS/$RPM_PACKAGE_NAME.spec"
  mkdir -p "$RPMBUILD_DIR"/{BUILD,RPMS,SRPMS,SOURCES,SPECS}
  RPM_LICENSES="usr/share/licenses/$RPM_PACKAGE_NAME"
  mkdir -p "$STAGE/$RPM_LICENSES"
  install -m 0644 LICENSE NOTICE THIRD_PARTY_LICENSES.txt "$STAGE/$RPM_LICENSES/"
  tar -C "$STAGE" -czf "$RPMBUILD_DIR/SOURCES/rootfs.tar.gz" .

  # The libraries of the package are its own business: announced to the system, another program
  # could be told that it has a libxml2.
  OWN_LIBS="$(cd "$STAGE/$LIB" && find . -name '*.so*' -printf '%f\n' | sort -u | sed 's/\./\\\\./g; s/+/\\\\+/g' | paste -sd '|' -)"

  # The scripts are written into the package. (Naming a source file there leaves in the package
  # the path that file had on the machine that built it, and nothing runs.)
  script() { sed -e 's/%/%%/g' "$1"; }
  {
    cat <<HEADER
%global debug_package %{nil}
%global _build_id_links none
%global __provides_exclude_from ^/$LIB/.*$
%global __requires_exclude_from ^/$LIB/compat/.*$
%global __requires_exclude ^($OWN_LIBS)[(]
Name:           $RPM_PACKAGE_NAME
Version:        ${RPM_VERSION}+${BUILD_NUMBER}
Release:        $RPM_RELEASE
Summary:        $SUMMARY
License:        BSD-2-Clause
BuildArch:      $RPM_ARCH
Source0:        rootfs.tar.gz
Requires(post): /usr/sbin/groupadd, /usr/sbin/useradd
Recommends:     libxml2.so.2()(64bit)

%description
$DESCRIPTION

%prep
%setup -q -c -T
tar -xzf %{SOURCE0} -C .

%build

%install
mkdir -p %{buildroot}
cp -a . %{buildroot}/

%post -p /bin/bash
HEADER
    script Scripts/debian/postinst
    # \$1 counts the versions left once the operation is over: 0 when the package goes away.
    cat <<SCRIPTS

%preun -p /bin/bash
if [[ "\${1:-0}" == 0 ]] && command -v systemctl >/dev/null 2>&1; then
  systemctl disable --now $PROGRAM.service >/dev/null 2>&1 || true
fi

%postun -p /bin/bash
if command -v systemctl >/dev/null 2>&1; then
  systemctl daemon-reload || true
  if [[ "\${1:-0}" -ge 1 ]]; then
    systemctl try-restart $PROGRAM.service || true
  fi
fi

%files
%license /$RPM_LICENSES
/usr/local/bin/$PROGRAM
/$LIB
/usr/share/$PROGRAM
SCRIPTS
    if [[ "$SERVICE_ENABLE" == "1" ]]; then echo "/usr/lib/systemd/system/$PROGRAM.service"; fi
  } > "$SPEC"

  rpmbuild -bb "$SPEC" --define "_topdir $RPMBUILD_DIR" --define "dist %{nil}"
  RPM="$OUT_DIR/${RPM_PACKAGE_NAME}-${RPM_VERSION}+${BUILD_NUMBER}-${RPM_RELEASE}.${RPM_ARCH}.rpm"
  cp "$RPMBUILD_DIR/RPMS/$RPM_ARCH/"*.rpm "$RPM"
fi

# ── Checks ────────────────────────────────────────────────────────────
VERIFY_DIR="$WORK_DIR/verify"
mkdir -p "$VERIFY_DIR"
dpkg-deb -x "$DEB" "$VERIFY_DIR"
dpkg-deb -e "$DEB" "$VERIFY_DIR/control"
grep -q 'useradd' "$VERIFY_DIR/control/postinst"
grep -q 'libxml2' "$VERIFY_DIR/usr/share/doc/$PACKAGE_NAME/copyright" || { echo "error: the licences are missing from the package" >&2; exit 1; }
MISSING="$(LD_LIBRARY_PATH="$VERIFY_DIR/$LIB:$VERIFY_DIR/$LIB/compat" ldd "$VERIFY_DIR/$LIB/$PROGRAM-bin" | grep -E '/usr/lib/swift/|not found' || true)"
[[ -z "$MISSING" ]] || { echo "error: libraries missing from the package: $MISSING" >&2; exit 1; }
if [[ "$RPM_ENABLE" == "1" ]]; then
  SCRIPTS="$(rpm -qp --scripts "$RPM")"
  grep -q 'useradd' <<< "$SCRIPTS" || { echo "error: the RPM does not create its account" >&2; exit 1; }
  grep -q "^/$RPM_LICENSES/THIRD_PARTY_LICENSES.txt$" <<< "$(rpm -qp --licensefiles "$RPM")" || { echo "error: the licences are missing from the RPM" >&2; exit 1; }
  if grep -qF "$ROOT_DIR" <<< "$SCRIPTS"; then echo "error: the RPM names a path of this machine" >&2; exit 1; fi
  if rpm -qp --provides "$RPM" | grep -q '\.so'; then echo "error: the RPM announces its private libraries" >&2; exit 1; fi
  rpm -qp --requires "$RPM"
fi
ls -l "$OUT_DIR"
