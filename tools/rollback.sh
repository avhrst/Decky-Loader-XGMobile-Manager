#!/bin/bash
# Puts back a plugin folder that tools/install-zip.sh backed up, after removing the Game Mode GPU
# pin, which older versions don't know about (their Eject and boot safety net wouldn't remove it).
# Run as the desktop user (it asks for sudo):
#
#   bash tools/rollback.sh <homebrew>/backups/xgmobile-manager/<timestamp>-<version>
#
# The plugin being replaced is kept as <timestamp>-<version>-replaced next to the backups.
# Settings, data and logs are never touched. HOMEBREW_DIR overrides ~/homebrew (for testing).
set -euo pipefail

BACKUP="${1:-}"
HOMEBREW="${HOMEBREW_DIR:-$HOME/homebrew}"
PLUGIN_DIR="$HOMEBREW/plugins/xgmobile-manager"
BACKUP_ROOT="$HOMEBREW/backups/xgmobile-manager"

die() { echo "ERROR: $*" >&2; exit 1; }

[ -n "$BACKUP" ] || die "usage: $0 <backup folder> (see: ls $BACKUP_ROOT)"
[ -f "$BACKUP/plugin.json" ] && [ -f "$BACKUP/main.py" ] || die "$BACKUP doesn't look like a plugin backup"
[ "$EUID" -ne 0 ] || die "run this as your desktop user, not root (it uses sudo where needed)"

sudo -v
echo "== Removing the Game Mode GPU pin"
if [ -x "$PLUGIN_DIR/bin/remove-gaming-pin" ]; then
  sudo "$PLUGIN_DIR/bin/remove-gaming-pin"
else
  PIN=/etc/systemd/user/gamescope-session.service.d/90-xgmobile-manager-vulkan.conf
  if sudo grep -qxF "# Managed by XG Mobile Manager: Gaming Mode GPU pin" "$PIN" 2>/dev/null; then
    sudo rm -f "$PIN"
    sudo rmdir "$(dirname "$PIN")" 2>/dev/null || true
    systemctl --user daemon-reload || true
    echo "Removed $PIN"
  else
    echo "No Game Mode GPU pin written by the plugin."
  fi
fi

echo "== Restoring $BACKUP"
sudo systemctl stop plugin_loader
CURRENT_VERSION=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("version","unknown"))' "$PLUGIN_DIR/package.json" 2>/dev/null || echo "none")
if [ -d "$PLUGIN_DIR" ]; then
  sudo mkdir -p "$BACKUP_ROOT"
  sudo mv "$PLUGIN_DIR" "$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)-$CURRENT_VERSION-replaced"
fi
sudo mv "$BACKUP" "$PLUGIN_DIR"
sudo systemctl start plugin_loader
echo "Restored XG Mobile Manager $(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("version","unknown"))' "$PLUGIN_DIR/package.json")."
