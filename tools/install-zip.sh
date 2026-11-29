#!/bin/bash
# Installs an XG Mobile Manager build from a local ZIP (e.g. one built with ./build.sh or downloaded
# from a fork's release), instead of bin/install.sh, which always downloads upstream's latest
# release. Run as the desktop user (it asks for sudo):
#
#   bash tools/install-zip.sh <path/to/xgmobile-manager.zip> [expected sha256]
#
# 1. Checks the ZIP: optional SHA-256, archive integrity, no absolute or ../ paths, the plugin's
#    identity (plugin.json name XGMobile-Manager) and the files it needs.
# 2. Stops Decky, moves the current plugin folder to a timestamped backup under
#    <homebrew>/backups/xgmobile-manager/, and installs the new one in its place.
# 3. Starts Decky again. If anything fails after Decky was stopped, the backup is put back first.
#
# Settings (<homebrew>/settings/xgmobile-manager), data (<homebrew>/data/xgmobile-manager) and
# logs are never touched. Roll back with tools/rollback.sh <backup folder>.
# HOMEBREW_DIR overrides ~/homebrew (for testing).
set -euo pipefail

ZIP="${1:-}"
EXPECTED_SHA="${2:-}"
HOMEBREW="${HOMEBREW_DIR:-$HOME/homebrew}"
PLUGIN_NAME="xgmobile-manager"
PLUGIN_DIR="$HOMEBREW/plugins/$PLUGIN_NAME"
BACKUP_ROOT="$HOMEBREW/backups/$PLUGIN_NAME"
REQUIRED=(plugin.json package.json main.py dist/index.js bin/xgm-common.sh bin/egpu-enable bin/egpu-eject bin/egpu-sync bin/remove-gaming-pin assets/services/xgmobile-boot-sync.service)

die() { echo "ERROR: $*" >&2; exit 1; }

[ -n "$ZIP" ] || die "usage: $0 <xgmobile-manager.zip> [expected sha256]"
[ -f "$ZIP" ] || die "no such file: $ZIP"
[ "$EUID" -ne 0 ] || die "run this as your desktop user, not root (it uses sudo where needed)"

echo "== Checking $ZIP"
SHA=$(sha256sum "$ZIP" | cut -d' ' -f1)
echo "SHA-256: $SHA"
if [ -n "$EXPECTED_SHA" ] && [ "$SHA" != "$EXPECTED_SHA" ]; then
  die "SHA-256 doesn't match the expected $EXPECTED_SHA"
fi
unzip -tq "$ZIP" >/dev/null || die "the ZIP is corrupt"
if unzip -Z1 "$ZIP" | grep -qE '(^/|(^|/)\.\.(/|$))'; then
  die "the ZIP contains absolute or ../ paths"
fi
for f in "${REQUIRED[@]}"; do
  unzip -Z1 "$ZIP" | grep -qxF "$f" || die "the ZIP is missing $f"
done
NAME=$(unzip -p "$ZIP" plugin.json | python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("name",""))')
[ "$NAME" = "XGMobile-Manager" ] || die "plugin.json name is '$NAME', expected XGMobile-Manager"
NEW_VERSION=$(unzip -p "$ZIP" package.json | python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("version",""))')
OLD_VERSION=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("version","unknown"))' "$PLUGIN_DIR/package.json" 2>/dev/null || echo "none")
echo "Installed version: $OLD_VERSION -> new version: $NEW_VERSION"

STAGING=$(mktemp -d)
trap 'rm -rf "$STAGING"' EXIT
unzip -q "$ZIP" -d "$STAGING/$PLUGIN_NAME"

echo "== Stopping Decky (sudo)"
sudo -v
sudo systemctl stop plugin_loader

TS=$(date +%Y%m%d-%H%M%S)
BACKUP=""
# shellcheck disable=SC2329  # called by the ERR trap
restore() {
  echo "Install failed; restoring the previous plugin folder..." >&2
  if [ -n "$BACKUP" ] && [ -d "$BACKUP" ]; then
    sudo rm -rf "$PLUGIN_DIR"
    sudo mv "$BACKUP" "$PLUGIN_DIR"
  fi
  sudo systemctl start plugin_loader || true
  rm -rf "$STAGING"
}
trap restore ERR

if [ -d "$PLUGIN_DIR" ]; then
  BACKUP="$BACKUP_ROOT/$TS-$OLD_VERSION"
  sudo mkdir -p "$BACKUP_ROOT"
  sudo mv "$PLUGIN_DIR" "$BACKUP"
  echo "Backed up the current plugin to $BACKUP"
fi
sudo mkdir -p "$HOMEBREW/plugins"
sudo cp -a "$STAGING/$PLUGIN_NAME" "$PLUGIN_DIR"
sudo chown -R root:root "$PLUGIN_DIR"
sudo chmod +x "$PLUGIN_DIR"/bin/*

echo "== Starting Decky"
sudo systemctl start plugin_loader
trap - ERR
INSTALLED=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$PLUGIN_DIR/package.json")
[ "$INSTALLED" = "$NEW_VERSION" ] || die "installed version reads $INSTALLED, expected $NEW_VERSION"
echo "Installed XG Mobile Manager $INSTALLED."
[ -n "$BACKUP" ] && echo "Roll back with: bash tools/rollback.sh '$BACKUP'"
exit 0
