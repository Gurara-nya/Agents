#!/usr/bin/env bash
set -euo pipefail

# Build and package the Agents Flutter client for Ubuntu x64 (.tar.gz + .deb).
# Tested for Ubuntu 22.04 / 24.04 (x86_64). Build on Ubuntu 22.04 for broadest glibc compatibility.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLIENT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
DIST_DIR="${CLIENT_DIR}/dist"

ARCH="$(uname -m)"
if [[ "${ARCH}" != "x86_64" ]]; then
  echo "Error: Expected x86_64 host, got '${ARCH}'." >&2
  exit 1
fi

for cmd in flutter clang++ cmake ninja pkg-config dpkg-deb tar; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "Error: Missing required command '${cmd}'." >&2
    echo "Install Ubuntu build deps with:" >&2
    echo "  sudo apt-get update && sudo apt-get install -y clang cmake ninja-build pkg-config libgtk-3-dev liblzma-dev dpkg-dev" >&2
    exit 1
  fi
done

if ! pkg-config --exists gtk+-3.0; then
  echo "Error: GTK 3 development headers not found (libgtk-3-dev)." >&2
  exit 1
fi

cd "${CLIENT_DIR}"

VERSION="$(awk '/^version:/ {print $2; exit}' pubspec.yaml | cut -d'+' -f1)"
VERSION="${VERSION:-0.1.0}"

echo "==> [1/4] Fetching dependencies & running static checks (v${VERSION})"
flutter pub get
flutter analyze
flutter test

echo "==> [2/4] Building Linux x64 release bundle"
flutter build linux --release

BUNDLE_DIR="${CLIENT_DIR}/build/linux/x64/release/bundle"
if [[ ! -x "${BUNDLE_DIR}/agents_client" ]]; then
  echo "Error: Expected binary not found at ${BUNDLE_DIR}/agents_client" >&2
  exit 1
fi

rm -rf "${DIST_DIR}"
mkdir -p "${DIST_DIR}"

echo "==> [3/4] Creating portable tarball"
STAGE_TAR="${DIST_DIR}/agents-${VERSION}-linux-x64"
mkdir -p "${STAGE_TAR}"
cp -a "${BUNDLE_DIR}/." "${STAGE_TAR}/"
ln -sf agents_client "${STAGE_TAR}/agents"
tar -C "${DIST_DIR}" -czf "${DIST_DIR}/agents-${VERSION}-linux-x64.tar.gz" "agents-${VERSION}-linux-x64"
rm -rf "${STAGE_TAR}"

echo "==> [4/4] Creating Ubuntu .deb package (amd64)"
DEB_ROOT="${DIST_DIR}/deb-pkg"
mkdir -p "${DEB_ROOT}/DEBIAN" \
         "${DEB_ROOT}/opt/agents" \
         "${DEB_ROOT}/usr/bin" \
         "${DEB_ROOT}/usr/share/applications"

cp -a "${BUNDLE_DIR}/." "${DEB_ROOT}/opt/agents/"
chmod 0755 "${DEB_ROOT}/opt/agents/agents_client"
ln -sf /opt/agents/agents_client "${DEB_ROOT}/usr/bin/agents"

install -Dm644 "${BUNDLE_DIR}/data/agents.png" "${DEB_ROOT}/usr/share/icons/hicolor/192x192/apps/dev.agents.agents_client.png"

cat > "${DEB_ROOT}/usr/share/applications/dev.agents.agents_client.desktop" <<'EOF'
[Desktop Entry]
Name=Agents
Comment=Multi-AI project room desktop client
Exec=/usr/bin/agents %U
Icon=dev.agents.agents_client
Terminal=false
Type=Application
Categories=Development;Utility;
StartupNotify=true
StartupWMClass=dev.agents.agents_client
EOF

INSTALLED_KB="$(du -sk "${DEB_ROOT}/opt/agents" | awk '{print $1}')"

cat > "${DEB_ROOT}/DEBIAN/control" <<EOF
Package: agents-client
Version: ${VERSION}
Section: devel
Priority: optional
Architecture: amd64
Installed-Size: ${INSTALLED_KB}
Depends: libgtk-3-0t64 | libgtk-3-0, libstdc++6, libgl1
Recommends: libayatana-appindicator3-1
Maintainer: Agents <dev@agents.local>
Description: Agents multi-AI project room desktop client
 Native Flutter desktop client for connecting to the Agents room-server.
EOF

DEB_OUT="${DIST_DIR}/agents-client_${VERSION}_amd64.deb"
dpkg-deb --build --root-owner-group "${DEB_ROOT}" "${DEB_OUT}"
rm -rf "${DEB_ROOT}"

echo ""
echo "Done! Ubuntu x64 release artifacts:"
ls -lh "${DIST_DIR}"
echo ""
echo "Install .deb on Ubuntu:  sudo apt install ./$(basename "${DEB_OUT}")"
echo "Run in demo mode:        agents --demo"
