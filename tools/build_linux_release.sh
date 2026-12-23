#!/usr/bin/env bash
set -euo pipefail

APP_ID="com.dropnet.DropNet"
APP_NAME="DropNet"
BINARY_NAME="dropnet"
DEVELOPER_NAME="Arijeet Das"
APP_SUMMARY="Fast, private, encrypted local network file sharing"
APP_HOMEPAGE="https://github.com/arijeetdas/dropnet"
APP_LICENSE="MIT"
FLATPAK_RUNTIME_BRANCH="48"

ICON_SOURCE="assets/icon/app_icon.png"
LICENSE_SOURCE="LICENSE"
DESKTOP_TEMPLATE="linux/packaging/${APP_ID}.desktop"
METAINFO_TEMPLATE="linux/packaging/${APP_ID}.metainfo.xml"
APPIMAGETOOL="tools/appimagetool-x86_64.AppImage"

OUTPUT_DIR="dist/linux"
DEB_STAGING_DIR="deb_pkg"
APPDIR="AppDir"
RPM_TOPDIR="rpm_build"
ARCH_STAGING_DIR="arch_pkg"
FLATPAK_BUILD_DIR="flatpak_build"
FLATPAK_REPO_DIR="flatpak_repo"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

fail() {
  echo "error: $*" >&2
  exit 1
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || fail "Required command not found: $1"
}

version_line="$(grep -E '^version:[[:space:]]*' pubspec.yaml | head -n 1 || true)"
[[ -n "$version_line" ]] || fail "Could not read version from pubspec.yaml"
VERSION="$(printf '%s\n' "$version_line" | sed -E 's/^version:[[:space:]]*([^+[:space:]]+).*/\1/')"
[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){1,3}([~-][A-Za-z0-9.+-]+)?$ ]] || fail "Invalid pubspec version: $VERSION"
RPM_VERSION="${VERSION//-/\~}"
RELEASE_DATE="$(date -u +%Y-%m-%d)"
BUILD_EPOCH="$(date -u +%s)"

DEB_NAME="${APP_NAME}-v${VERSION}-Linux-amd64.deb"
APPIMAGE_NAME="${APP_NAME}-v${VERSION}-Linux-x86_64.AppImage"
RPM_NAME="${APP_NAME}-v${VERSION}-Linux-x86_64.rpm"
ARCH_NAME="${APP_NAME}-v${VERSION}-Linux-x86_64.pkg.tar.zst"
FLATPAK_NAME="${APP_NAME}-v${VERSION}-Linux-x86_64.flatpak"

DEB_PATH="${OUTPUT_DIR}/${DEB_NAME}"
APPIMAGE_PATH="${OUTPUT_DIR}/${APPIMAGE_NAME}"
RPM_PATH="${OUTPUT_DIR}/${RPM_NAME}"
ARCH_PATH="${OUTPUT_DIR}/${ARCH_NAME}"
FLATPAK_PATH="${OUTPUT_DIR}/${FLATPAK_NAME}"

BUILD_BUNDLE="build/linux/x64/release/bundle"

require_command flutter
require_command python3
require_command dpkg-deb
require_command rpmbuild
require_command rpm
require_command tar
require_command zstd
require_command flatpak
require_command desktop-file-validate
require_command appstreamcli
require_command sed
require_command grep
require_command find
require_command du
require_command install
require_command chmod
require_command mktemp
require_command timeout

[[ -f "$ICON_SOURCE" ]] || fail "Missing Linux icon: $ICON_SOURCE"
[[ -f "$LICENSE_SOURCE" ]] || fail "Missing LICENSE file: $LICENSE_SOURCE"
[[ -f "$DESKTOP_TEMPLATE" ]] || fail "Missing desktop template: $DESKTOP_TEMPLATE"
[[ -f "$METAINFO_TEMPLATE" ]] || fail "Missing AppStream metainfo template: $METAINFO_TEMPLATE"
[[ -f "$APPIMAGETOOL" ]] || fail "Missing appimagetool: $APPIMAGETOOL"

format_size() {
  if [[ -e "$1" ]]; then
    du -h "$1" | awk '{print $1}'
  else
    printf '-'
  fi
}

print_status() {
  local artifact="$1"
  local status="$2"
  local path="$3"
  printf '| %s | %s | %s | %s |\n' "$artifact" "$status" "$(format_size "$path")" "$path"
}

STAGING_TMP="$(mktemp -d)"
trap 'rm -rf "$STAGING_TMP"' EXIT

ICONS_STAGE="${STAGING_TMP}/icons"
RENDERED_DESKTOP="${STAGING_TMP}/${APP_ID}.desktop"
RENDERED_METAINFO="${STAGING_TMP}/${APP_ID}.metainfo.xml"

install_hicolor_icons() {
  local share_dir="$1"
  for size in 64 128 256 512; do
    install -d "${share_dir}/icons/hicolor/${size}x${size}/apps"
    install -m 0644 \
      "${ICONS_STAGE}/${size}x${size}.png" \
      "${share_dir}/icons/hicolor/${size}x${size}/apps/${APP_ID}.png"
  done
}

echo "==> Generating resized hicolor PNG icons (64, 128, 256, 512)"
mkdir -p "$ICONS_STAGE"
python3 - "$ICON_SOURCE" "$ICONS_STAGE" <<'PY'
import os
import sys
from PIL import Image

src_path, out_dir = sys.argv[1], sys.argv[2]
with Image.open(src_path) as img:
    rgba = img.convert("RGBA")
    for size in (64, 128, 256, 512):
        resized = rgba.resize((size, size), Image.Resampling.LANCZOS)
        resized.save(os.path.join(out_dir, f"{size}x{size}.png"), format="PNG", optimize=True)
PY

echo "==> Rendering and validating Desktop Entry & AppStream Metainfo"
install -m 0644 "$DESKTOP_TEMPLATE" "$RENDERED_DESKTOP"
sed \
  -e "s|@VERSION@|${VERSION}|g" \
  -e "s|@RELEASE_DATE@|${RELEASE_DATE}|g" \
  "$METAINFO_TEMPLATE" >"$RENDERED_METAINFO"

desktop-file-validate "$RENDERED_DESKTOP"
appstreamcli validate --no-net --explain "$RENDERED_METAINFO"

echo "==> Building ${APP_NAME} ${VERSION} for Linux"
flutter clean
rm -rf build/linux
rm -rf linux/flutter/ephemeral
flutter pub get
flutter build linux --release --obfuscate --split-debug-info=build/linux/symbols

[[ -x "$BUILD_BUNDLE/$BINARY_NAME" ]] || fail "Missing built executable: $BUILD_BUNDLE/$BINARY_NAME"
[[ -d "$BUILD_BUNDLE/data" ]] || fail "Missing Flutter data directory: $BUILD_BUNDLE/data"
[[ -d "$BUILD_BUNDLE/lib" ]] || fail "Missing Flutter lib directory: $BUILD_BUNDLE/lib"

mkdir -p "$OUTPUT_DIR"
rm -f "${OUTPUT_DIR}/DropNet-v"*-Linux-*

# ---------------------------------------------------------------------------
# 1. Debian / Ubuntu (.deb)
# ---------------------------------------------------------------------------
echo "==> Building Debian package (${DEB_NAME})"
rm -rf "$DEB_STAGING_DIR"
install -d "$DEB_STAGING_DIR/DEBIAN"
install -d "$DEB_STAGING_DIR/usr/bin"
install -d "$DEB_STAGING_DIR/usr/share/${BINARY_NAME}"
install -d "$DEB_STAGING_DIR/usr/share/applications"
install -d "$DEB_STAGING_DIR/usr/share/metainfo"
install -d "$DEB_STAGING_DIR/usr/share/licenses/${BINARY_NAME}"

cp -a "$BUILD_BUNDLE/." "$DEB_STAGING_DIR/usr/share/${BINARY_NAME}/"
cat >"$DEB_STAGING_DIR/usr/bin/${BINARY_NAME}" <<EOF
#!/usr/bin/env sh
exec /usr/share/${BINARY_NAME}/${BINARY_NAME} "\$@"
EOF

install -m 0644 "$RENDERED_DESKTOP" "$DEB_STAGING_DIR/usr/share/applications/${APP_ID}.desktop"
install -m 0644 "$RENDERED_METAINFO" "$DEB_STAGING_DIR/usr/share/metainfo/${APP_ID}.metainfo.xml"
install -m 0644 "$LICENSE_SOURCE" "$DEB_STAGING_DIR/usr/share/licenses/${BINARY_NAME}/LICENSE"
install_hicolor_icons "$DEB_STAGING_DIR/usr/share"

installed_size="$(du -sk "$DEB_STAGING_DIR/usr" | awk '{print $1}')"
cat >"$DEB_STAGING_DIR/DEBIAN/control" <<EOF
Package: ${BINARY_NAME}
Version: ${VERSION}
Section: net
Priority: optional
Architecture: amd64
Maintainer: ${DEVELOPER_NAME}
Homepage: ${APP_HOMEPAGE}
Installed-Size: ${installed_size}
Depends: libgtk-3-0t64 | libgtk-3-0, libglib2.0-0t64 | libglib2.0-0, libstdc++6, libc6
Description: ${APP_SUMMARY}
 DropNet lets you share files, folders, and text directly between your
 Linux, Windows, macOS, Android, and iOS devices over your local network
 without requiring an internet connection or cloud servers.
EOF

cat >"$DEB_STAGING_DIR/DEBIAN/postinst" <<'EOF'
#!/bin/sh
set -e
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor || true
fi
if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database -q /usr/share/applications || true
fi
EOF

cat >"$DEB_STAGING_DIR/DEBIAN/postrm" <<'EOF'
#!/bin/sh
set -e
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor || true
fi
if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database -q /usr/share/applications || true
fi
EOF

find "$DEB_STAGING_DIR" -type d -exec chmod 0755 {} +
find "$DEB_STAGING_DIR" -type f -not -path '*/DEBIAN/*' -exec chmod 0644 {} +
chmod 0644 "$DEB_STAGING_DIR/DEBIAN/control"
chmod 0755 \
  "$DEB_STAGING_DIR/DEBIAN/postinst" \
  "$DEB_STAGING_DIR/DEBIAN/postrm" \
  "$DEB_STAGING_DIR/usr/bin/${BINARY_NAME}" \
  "$DEB_STAGING_DIR/usr/share/${BINARY_NAME}/${BINARY_NAME}"

dpkg-deb --root-owner-group --build "$DEB_STAGING_DIR" "$DEB_PATH"
dpkg-deb --info "$DEB_PATH" >/dev/null
deb_contents="$(mktemp)"
dpkg-deb --contents "$DEB_PATH" >"$deb_contents"
grep -q "usr/share/applications/${APP_ID}.desktop" "$deb_contents"
grep -q "usr/share/metainfo/${APP_ID}.metainfo.xml" "$deb_contents"
grep -q "usr/share/icons/hicolor/256x256/apps/${APP_ID}.png" "$deb_contents"
rm -f "$deb_contents"

# ---------------------------------------------------------------------------
# 2. Universal AppImage (.AppImage)
# ---------------------------------------------------------------------------
echo "==> Building AppImage (${APPIMAGE_NAME})"
rm -rf "$APPDIR"
install -d "$APPDIR/usr/bundle"
install -d "$APPDIR/usr/bin"
install -d "$APPDIR/usr/share/applications"
install -d "$APPDIR/usr/share/metainfo"
install -d "$APPDIR/usr/share/licenses/${BINARY_NAME}"

cp -a "$BUILD_BUNDLE/." "$APPDIR/usr/bundle/"
cat >"$APPDIR/usr/bin/${BINARY_NAME}" <<EOF
#!/usr/bin/env sh
HERE="\$(dirname "\$(readlink -f "\$0")")"
exec "\$HERE/../bundle/${BINARY_NAME}" "\$@"
EOF

install -m 0644 "$RENDERED_DESKTOP" "$APPDIR/${APP_ID}.desktop"
install -m 0644 "$RENDERED_DESKTOP" "$APPDIR/usr/share/applications/${APP_ID}.desktop"
install -m 0644 "$RENDERED_METAINFO" "$APPDIR/usr/share/metainfo/${APP_ID}.metainfo.xml"
install -m 0644 "$RENDERED_METAINFO" "$APPDIR/usr/share/metainfo/${APP_ID}.appdata.xml"
install -m 0644 "$LICENSE_SOURCE" "$APPDIR/usr/share/licenses/${BINARY_NAME}/LICENSE"
install -m 0644 "${ICONS_STAGE}/256x256.png" "$APPDIR/${APP_ID}.png"
install -m 0644 "${ICONS_STAGE}/256x256.png" "$APPDIR/.DirIcon"
install_hicolor_icons "$APPDIR/usr/share"

cat >"$APPDIR/AppRun" <<EOF
#!/usr/bin/env sh
set -eu
HERE="\$(dirname "\$(readlink -f "\$0")")"
export APPDIR="\$HERE"
export PATH="\$HERE/usr/bin:\${PATH:-/usr/bin:/bin}"
export XDG_DATA_DIRS="\$HERE/usr/share:\${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"
exec "\$HERE/usr/bundle/${BINARY_NAME}" "\$@"
EOF
chmod 0755 \
  "$APPDIR/AppRun" \
  "$APPDIR/usr/bin/${BINARY_NAME}" \
  "$APPDIR/usr/bundle/${BINARY_NAME}"

grep -q '^Name=DropNet$' "$APPDIR/${APP_ID}.desktop"
grep -q "^Icon=${APP_ID}$" "$APPDIR/${APP_ID}.desktop"
grep -q "^StartupWMClass=${APP_ID}$" "$APPDIR/${APP_ID}.desktop"

chmod 0755 "$APPIMAGETOOL"
ARCH=x86_64 "$APPIMAGETOOL" "$APPDIR" "$APPIMAGE_PATH"
[[ -x "$APPIMAGE_PATH" ]] || chmod 0755 "$APPIMAGE_PATH"

tmp_extract="$(mktemp -d)"
(
  cd "$tmp_extract"
  "$ROOT_DIR/${APPIMAGE_PATH}" --appimage-extract >/dev/null
  [[ -x "squashfs-root/usr/bundle/$BINARY_NAME" ]]
  [[ -d "squashfs-root/usr/bundle/data" ]]
  [[ -d "squashfs-root/usr/bundle/lib" ]]
  [[ -f "squashfs-root/${APP_ID}.desktop" ]]
  [[ -f "squashfs-root/${APP_ID}.png" ]]
  [[ -f "squashfs-root/.DirIcon" ]]
  [[ -f "squashfs-root/usr/share/applications/${APP_ID}.desktop" ]]
  [[ -f "squashfs-root/usr/share/metainfo/${APP_ID}.metainfo.xml" ]]
  [[ -f "squashfs-root/usr/share/icons/hicolor/256x256/apps/${APP_ID}.png" ]]
)
rm -rf "$tmp_extract"

# ---------------------------------------------------------------------------
# 3. Fedora / RHEL / openSUSE (.rpm)
# ---------------------------------------------------------------------------
echo "==> Building RPM package (${RPM_NAME})"
rm -rf "$RPM_TOPDIR"
mkdir -p \
  "$RPM_TOPDIR/BUILD" \
  "$RPM_TOPDIR/RPMS" \
  "$RPM_TOPDIR/SOURCES" \
  "$RPM_TOPDIR/SPECS" \
  "$RPM_TOPDIR/SRPMS"

RPM_SPEC="$RPM_TOPDIR/SPECS/${BINARY_NAME}.spec"
cat >"$RPM_SPEC" <<EOF
%global debug_package %{nil}
%global __strip /bin/true
%define _build_id_links none

Name:           ${BINARY_NAME}
Version:        ${RPM_VERSION}
Release:        1
Summary:        ${APP_SUMMARY}
License:        ${APP_LICENSE}
URL:            ${APP_HOMEPAGE}
Packager:       ${DEVELOPER_NAME}
Vendor:         ${DEVELOPER_NAME}
AutoReqProv:    no
Requires:       libgtk-3.so.0()(64bit)

%description
DropNet lets you share files, folders, and text directly between your
Linux, Windows, macOS, Android, and iOS devices over your local network
without requiring an internet connection or cloud servers.

%install
rm -rf %{buildroot}
install -d %{buildroot}/usr/bin
install -d %{buildroot}/usr/share/${BINARY_NAME}
install -d %{buildroot}/usr/share/applications
install -d %{buildroot}/usr/share/metainfo
install -d %{buildroot}/usr/share/licenses/${BINARY_NAME}

cp -a "${ROOT_DIR}/${BUILD_BUNDLE}/." "%{buildroot}/usr/share/${BINARY_NAME}/"
cat >"%{buildroot}/usr/bin/${BINARY_NAME}" <<'WRAP'
#!/usr/bin/env sh
exec /usr/share/${BINARY_NAME}/${BINARY_NAME} "\$@"
WRAP
chmod 0755 "%{buildroot}/usr/bin/${BINARY_NAME}" "%{buildroot}/usr/share/${BINARY_NAME}/${BINARY_NAME}"

install -m 0644 "${RENDERED_DESKTOP}" "%{buildroot}/usr/share/applications/${APP_ID}.desktop"
install -m 0644 "${RENDERED_METAINFO}" "%{buildroot}/usr/share/metainfo/${APP_ID}.metainfo.xml"
install -m 0644 "${ROOT_DIR}/${LICENSE_SOURCE}" "%{buildroot}/usr/share/licenses/${BINARY_NAME}/LICENSE"

for size in 64 128 256 512; do
  install -d "%{buildroot}/usr/share/icons/hicolor/\${size}x\${size}/apps"
  install -m 0644 \
    "${ICONS_STAGE}/\${size}x\${size}.png" \
    "%{buildroot}/usr/share/icons/hicolor/\${size}x\${size}/apps/${APP_ID}.png"
done

%post
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor || true
fi
if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database -q /usr/share/applications || true
fi

%postun
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor || true
fi
if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database -q /usr/share/applications || true
fi

%files
/usr/bin/${BINARY_NAME}
/usr/share/${BINARY_NAME}
/usr/share/applications/${APP_ID}.desktop
/usr/share/metainfo/${APP_ID}.metainfo.xml
/usr/share/icons/hicolor/*/apps/${APP_ID}.png
%license /usr/share/licenses/${BINARY_NAME}/LICENSE
EOF

rpmbuild --define "_topdir ${ROOT_DIR}/${RPM_TOPDIR}" --target x86_64 -bb "$RPM_SPEC"
BUILT_RPM="$(find "$RPM_TOPDIR/RPMS" -name '*.rpm' -type f | head -n 1)"
[[ -f "$BUILT_RPM" ]] || fail "Failed to locate built RPM package"
cp -f "$BUILT_RPM" "$RPM_PATH"

rpm -qip "$RPM_PATH" >/dev/null
rpm_contents="$(mktemp)"
rpm -qlp "$RPM_PATH" >"$rpm_contents"
grep -q "/usr/share/applications/${APP_ID}.desktop" "$rpm_contents"
grep -q "/usr/share/metainfo/${APP_ID}.metainfo.xml" "$rpm_contents"
grep -q "/usr/share/icons/hicolor/256x256/apps/${APP_ID}.png" "$rpm_contents"
rm -f "$rpm_contents"

# ---------------------------------------------------------------------------
# 4. Arch Linux / Manjaro / EndeavourOS (.pkg.tar.zst)
# ---------------------------------------------------------------------------
echo "==> Building Arch Linux package (${ARCH_NAME})"
rm -rf "$ARCH_STAGING_DIR"
install -d "$ARCH_STAGING_DIR/usr/bin"
install -d "$ARCH_STAGING_DIR/usr/share/${BINARY_NAME}"
install -d "$ARCH_STAGING_DIR/usr/share/applications"
install -d "$ARCH_STAGING_DIR/usr/share/metainfo"
install -d "$ARCH_STAGING_DIR/usr/share/licenses/${BINARY_NAME}"

cp -a "$BUILD_BUNDLE/." "$ARCH_STAGING_DIR/usr/share/${BINARY_NAME}/"
cat >"$ARCH_STAGING_DIR/usr/bin/${BINARY_NAME}" <<EOF
#!/usr/bin/env sh
exec /usr/share/${BINARY_NAME}/${BINARY_NAME} "\$@"
EOF
chmod 0755 \
  "$ARCH_STAGING_DIR/usr/bin/${BINARY_NAME}" \
  "$ARCH_STAGING_DIR/usr/share/${BINARY_NAME}/${BINARY_NAME}"

install -m 0644 "$RENDERED_DESKTOP" "$ARCH_STAGING_DIR/usr/share/applications/${APP_ID}.desktop"
install -m 0644 "$RENDERED_METAINFO" "$ARCH_STAGING_DIR/usr/share/metainfo/${APP_ID}.metainfo.xml"
install -m 0644 "$LICENSE_SOURCE" "$ARCH_STAGING_DIR/usr/share/licenses/${BINARY_NAME}/LICENSE"
install_hicolor_icons "$ARCH_STAGING_DIR/usr/share"

arch_size_bytes="$(du -sb "$ARCH_STAGING_DIR/usr" | awk '{print $1}')"
cat >"$ARCH_STAGING_DIR/.PKGINFO" <<EOF
# Generated by DropNet Linux release packager
pkgname = ${BINARY_NAME}
pkgbase = ${BINARY_NAME}
pkgver = ${VERSION}-1
pkgdesc = ${APP_SUMMARY}
url = ${APP_HOMEPAGE}
builddate = ${BUILD_EPOCH}
packager = ${DEVELOPER_NAME}
size = ${arch_size_bytes}
arch = x86_64
license = ${APP_LICENSE}
depend = gtk3
depend = glib2
depend = glibc
depend = gcc-libs
EOF

tar --owner=0 --group=0 --zstd -cf "$ARCH_PATH" -C "$ARCH_STAGING_DIR" .PKGINFO usr
arch_contents="$(mktemp)"
tar --zstd -tf "$ARCH_PATH" >"$arch_contents"
grep -q '^\.PKGINFO$' "$arch_contents"
grep -q "^usr/share/applications/${APP_ID}.desktop$" "$arch_contents"
grep -q "^usr/share/metainfo/${APP_ID}.metainfo.xml$" "$arch_contents"
grep -q "^usr/share/icons/hicolor/256x256/apps/${APP_ID}.png$" "$arch_contents"
rm -f "$arch_contents"

# ---------------------------------------------------------------------------
# 5. Universal Flatpak Bundle (.flatpak)
# ---------------------------------------------------------------------------
echo "==> Building Flatpak bundle (${FLATPAK_NAME})"
rm -rf "$FLATPAK_BUILD_DIR" "$FLATPAK_REPO_DIR"
# Write the Flatpak build directory skeleton directly instead of calling
# `flatpak build-init`, which requires the multi-GB org.gnome.Sdk to be
# pre-installed on the runner even though we are packaging a pre-built bundle.
install -d "$FLATPAK_BUILD_DIR/files"
cat >"$FLATPAK_BUILD_DIR/metadata" <<EOF
[Application]
name=${APP_ID}
runtime=org.gnome.Platform/x86_64/${FLATPAK_RUNTIME_BRANCH}
sdk=org.gnome.Sdk/x86_64/${FLATPAK_RUNTIME_BRANCH}
EOF

install -d "$FLATPAK_BUILD_DIR/files/bin"
install -d "$FLATPAK_BUILD_DIR/files/share/${BINARY_NAME}"
install -d "$FLATPAK_BUILD_DIR/files/share/applications"
install -d "$FLATPAK_BUILD_DIR/files/share/metainfo"
install -d "$FLATPAK_BUILD_DIR/files/share/licenses/${BINARY_NAME}"

cp -a "$BUILD_BUNDLE/." "$FLATPAK_BUILD_DIR/files/share/${BINARY_NAME}/"
cat >"$FLATPAK_BUILD_DIR/files/bin/${BINARY_NAME}" <<EOF
#!/usr/bin/env sh
exec /app/share/${BINARY_NAME}/${BINARY_NAME} "\$@"
EOF
chmod 0755 \
  "$FLATPAK_BUILD_DIR/files/bin/${BINARY_NAME}" \
  "$FLATPAK_BUILD_DIR/files/share/${BINARY_NAME}/${BINARY_NAME}"

install -m 0644 "$RENDERED_DESKTOP" "$FLATPAK_BUILD_DIR/files/share/applications/${APP_ID}.desktop"
install -m 0644 "$RENDERED_METAINFO" "$FLATPAK_BUILD_DIR/files/share/metainfo/${APP_ID}.metainfo.xml"
install -m 0644 "$LICENSE_SOURCE" "$FLATPAK_BUILD_DIR/files/share/licenses/${BINARY_NAME}/LICENSE"
install_hicolor_icons "$FLATPAK_BUILD_DIR/files/share"

flatpak build-finish "$FLATPAK_BUILD_DIR" \
  --command="${BINARY_NAME}" \
  --share=ipc \
  --share=network \
  --socket=fallback-x11 \
  --socket=wayland \
  --device=dri \
  --filesystem=home \
  --talk-name=org.freedesktop.Notifications \
  --talk-name=org.freedesktop.portal.Desktop

[[ -f "$FLATPAK_BUILD_DIR/export/share/applications/${APP_ID}.desktop" ]] || fail "Flatpak failed to export desktop file"
[[ -f "$FLATPAK_BUILD_DIR/export/share/metainfo/${APP_ID}.metainfo.xml" ]] || fail "Flatpak failed to export metainfo file"
[[ -f "$FLATPAK_BUILD_DIR/export/share/icons/hicolor/256x256/apps/${APP_ID}.png" ]] || fail "Flatpak failed to export icon"

flatpak build-export --arch=x86_64 "$FLATPAK_REPO_DIR" "$FLATPAK_BUILD_DIR"
flatpak build-bundle \
  --arch=x86_64 \
  --runtime-repo=https://dl.flathub.org/repo/flathub.flatpakrepo \
  "$FLATPAK_REPO_DIR" \
  "$FLATPAK_PATH" \
  "$APP_ID"

[[ -s "$FLATPAK_PATH" ]] || fail "Flatpak bundle was not created or is empty: $FLATPAK_PATH"

echo
echo "==> Validation Summary"
timeout 5s "$BUILD_BUNDLE/$BINARY_NAME" --help >/dev/null 2>&1 || true
timeout 5s "$APPDIR/AppRun" --help >/dev/null 2>&1 || true
printf '| Artifact | Status | Size | Output Path |\n'
printf '| -------- | ------ | ---- | ----------- |\n'
print_status "$DEB_NAME" "built" "$DEB_PATH"
print_status "$APPIMAGE_NAME" "built" "$APPIMAGE_PATH"
print_status "$RPM_NAME" "built" "$RPM_PATH"
print_status "$ARCH_NAME" "built" "$ARCH_PATH"
print_status "$FLATPAK_NAME" "built" "$FLATPAK_PATH"

cat <<EOF

Desktop identity:
  Application ID: ${APP_ID}
  App Name:       ${APP_NAME}
  Developer:      ${DEVELOPER_NAME}
  Desktop file:   ${APP_ID}.desktop
  Metainfo file:  ${APP_ID}.metainfo.xml
  Icon name:      ${APP_ID} (64, 128, 256, 512)
  StartupWMClass: ${APP_ID}
EOF
