#!/usr/bin/env bats
# The Game Mode GPU pin for an AMD XG Mobile on SteamOS: the gamescope-session.service drop-in
# (MESA_VK_DEVICE_SELECT=<vendor:device>!) that egpu-enable and egpu-sync write, and egpu-eject,
# egpu-sync and remove-gaming-pin remove. The IDs come from the eGPU's sysfs device; the values
# from the reporter's Ally (1002:73df, class 0x038000, card0) are test data only.

setup_file() {
  load helpers/sandbox
  xgm_setup_file
}

setup() {
  load helpers/sandbox
  make_root
  PIN_DIR="$ROOT/etc/systemd/user/gamescope-session.service.d"
  PIN="$PIN_DIR/90-xgmobile-manager-vulkan.conf"
}

run_sync() { run_script egpu-sync "$LOG_DIR" "$DATA_DIR"; }

# The selector line the pin must hold for <vendor:device>.
pin_line() { printf 'Environment="MESA_VK_DEVICE_SELECT=%s!"' "$1"; }

assert_pinned() {
  assert [ -f "$PIN" ]
  assert_equal "$(grep -c '^Environment=' "$PIN")" 1
  assert_equal "$(grep '^Environment=' "$PIN")" "$(pin_line "$1")"
  assert_equal "$(sed -n 1p "$PIN")" "# Managed by XG Mobile Manager: Gaming Mode GPU pin"
  grep -qx '\[Service\]' "$PIN"
}

assert_unpinned() { assert [ ! -e "$PIN" ]; }

# A pin as an earlier run wrote it, for the given selector.
seed_pin() {
  mkdir -p "$PIN_DIR"
  printf '%s\n' "# Managed by XG Mobile Manager: Gaming Mode GPU pin" "[Service]" "$(pin_line "$1")" > "$PIN"
}

# Another drop-in for the same unit (Valve's, or the user's own), which must survive everything.
seed_foreign_dropin() {
  mkdir -p "$PIN_DIR"
  printf '%s\n' "[Service]" "Environment=MY_SETTING=1" > "$PIN_DIR/50-user.conf"
}

# The reporter's XG Mobile: class 0x038000 with no boot_vga file, probing as card0 (the Ally's
# iGPU is card1), already switched on and recorded.
ally_xg_mobile_active() {
  egpu_ids 0x73df 0x038000 none
  gpu_numbering card1 renderD129 card0 renderD128
  egpu_present amd
  record_egpu_pci
}

# Powered off while enabled, then booted without the XG Mobile.
power_off_without_xgm() {
  echo 0 > "$ROOT/sys/devices/platform/asus-nb-wmi/egpu_enable"
  env PATH="$SYSBIN" XGM_ROOT="$ROOT" SHIM_LOG=/dev/null SHIM_STATE="$SHIM_STATE" "$SYSBIN/bash" "$XGM_SHIMS/sleep"
  steam_not_running
  : > "$SHIM_LOG"
}

# Line number of the first log line containing <text>.
log_line_of() { grep -nF -- "$1" <<< "$LOG" | head -n 1 | cut -d: -f1; }

# ---------------------------------------------------------------- enable

@test "enable steamos/amd: pin from the eGPU's sysfs IDs, with the !, before the session starts" {
  egpu_appears amd
  run_plugin_script egpu-enable amd
  assert_success
  assert_pinned 1002:73df
  grep -qF "Pins Game Mode (gamescope-session) to the XG Mobile (0000:01:00.0)" "$PIN"
  assert_called_before "systemctl --user daemon-reload" "systemctl start sddm.service"
  [ "$(log_line_of "Gaming Mode GPU pin set: MESA_VK_DEVICE_SELECT=1002:73df!")" -lt "$(log_line_of "Refreshing DRM session...")" ]
  # Game Mode only: no global Vulkan selector for Desktop Mode or the managers.
  refute grep -q MESA_VK_DEVICE_SELECT "$ROOT/etc/environment"
  refute_called "systemctl set-environment MESA_VK_DEVICE_SELECT"
  refute_called "systemctl --user set-environment MESA_VK_DEVICE_SELECT"
  # The session is started by the display manager as before, never by hand (RefuseManualStart).
  refute_called "systemctl --user start gamescope-session.service"
  refute_called "systemctl --user restart gamescope-session.service"
  assert_equal "$(stat -c %a "$PIN")" 644
}

@test "enable: another device ID and swapped DRM numbers, nothing hardcoded" {
  egpu_ids 0x7480
  gpu_numbering card1 renderD129 card0 renderD128
  egpu_appears amd
  run_plugin_script egpu-enable amd
  assert_success
  assert_pinned 1002:7480
  assert_called "systemctl set-environment WLR_DRM_DEVICES=$ROOT/dev/dri/card0:$ROOT/dev/dri/card1"
}

@test "enable: the real XG Mobile layout (class 0x038000, no boot_vga file) is recognised" {
  egpu_ids 0x73df 0x038000 none
  egpu_appears amd
  run_plugin_script egpu-enable amd
  assert_success
  assert_pinned 1002:73df
}

@test "enable: uppercase sysfs IDs are normalised" {
  egpu_ids 0x73DF
  egpu_appears amd
  run_plugin_script egpu-enable amd
  assert_success
  assert_pinned 1002:73df
}

@test "enable again with the XG Mobile already active: no new card needed, pin unchanged, no reload" {
  egpu_appears amd
  run_plugin_script egpu-enable amd
  assert_success
  cp "$PIN" "$BATS_TEST_TMPDIR/pin.first"
  : > "$SHIM_LOG"

  run_plugin_script egpu-enable amd
  assert_success
  [[ "$LOG" == *"XG Mobile already active: using its existing card $ROOT/dev/dri/card1 (iGPU: $ROOT/dev/dri/card0)."* ]]
  [[ "$LOG" == *"Gaming Mode GPU pin already set: MESA_VK_DEVICE_SELECT=1002:73df!"* ]]
  [[ "$LOG" != *"Waiting for eGPU card... (1)"* ]]
  cmp "$BATS_TEST_TMPDIR/pin.first" "$PIN"
  refute_called "systemctl --user daemon-reload"
  assert_called "systemctl set-environment WLR_DRM_DEVICES=$ROOT/dev/dri/card1:$ROOT/dev/dri/card0"
}

@test "enable with the Ally's own layout already active (eGPU card0): iGPU is the boot VGA card1" {
  ally_xg_mobile_active
  run_plugin_script egpu-enable amd
  assert_success
  assert_pinned 1002:73df
  assert_called "systemctl set-environment WLR_DRM_DEVICES=$ROOT/dev/dri/card0:$ROOT/dev/dri/card1"
  assert_equal "$(cat "$DATA_DIR/egpu_pci_address")" "0000:01:00.0"
}

@test "enable: a stale pin for another device is replaced by the current eGPU's" {
  seed_pin 1002:aaaa
  egpu_appears amd
  run_plugin_script egpu-enable amd
  assert_success
  assert_pinned 1002:73df
  assert_called "systemctl --user daemon-reload"
}

@test "enable: pin can't be written: exit 8, no pin, display manager restarted" {
  mkdir -p "$ROOT/etc/systemd/user"
  : > "$PIN_DIR"   # a file where the drop-in dir must go: mkdir fails
  egpu_appears amd
  run_plugin_script egpu-enable amd
  assert_failure 8
  assert [ -f "$PIN_DIR" ]
  [[ "$LOG" == *"WARNING: couldn't write the Gaming Mode GPU pin"* ]]
  [[ "$LOG" == *"WARNING: Gaming Mode isn't pinned to the XG Mobile"* ]]
  assert_called_before "systemctl stop sddm.service" "systemctl start sddm.service"
  assert_equal "$(calls_matching 'systemctl start sddm.service' | wc -l)" 1
}

@test "enable: malformed sysfs device ID: exit 8, the old pin is removed, not kept stale" {
  seed_pin 1002:73df
  egpu_ids 0xZZZZ
  egpu_appears amd
  run_plugin_script egpu-enable amd
  assert_failure 8
  assert_unpinned
  [[ "$LOG" == *"Gaming Mode GPU pin not applied: 0000:01:00.0 has missing or malformed vendor/device IDs."* ]]
  assert_called "systemctl start sddm.service"
}

@test "enable fails (eGPU never appears): a stale pin for a missing GPU is removed, none written" {
  seed_pin 1002:73df
  egpu_appears never
  run_plugin_script egpu-enable amd
  assert_failure 5
  assert_unpinned
  [[ "$LOG" == *"The Gaming Mode GPU pin names a GPU that isn't active (1002:73df); removing it."* ]]
}

@test "enable fails (eGPU never appears) with no pin: none is created" {
  egpu_appears never
  run_plugin_script egpu-enable amd
  assert_failure 5
  assert_unpinned
  assert [ ! -e "$PIN_DIR" ]
}

@test "enable fails (cable unlocked) while the XG Mobile is still on: its pin is kept" {
  ally_xg_mobile_active
  seed_pin 1002:73df
  set_connected 0
  run_plugin_script egpu-enable amd
  assert_failure 1
  assert_pinned 1002:73df
  [[ "$LOG" == *"Gaming Mode GPU pin kept: 1002:73df is still on the bus (0000:01:00.0)."* ]]
}

# Other OS and vendor branches: no pin, and the pin code doesn't log anything.
check_no_pin_on_enable() {
  set_os "$1"
  [ "$1" != "steamos" ] && no_steamos_readonly
  if [ "$2" = "nvidia" ]; then
    nvidia_driver installed
    nvidia_configs backup
  fi
  egpu_appears "$2"
  run_plugin_script egpu-enable "$2"
  assert_success
  assert [ ! -e "$ROOT/etc/systemd/user/gamescope-session.service.d" ]
  [[ "$LOG" != *"Gaming Mode"* ]]
}

@test "enable cachyos/amd: no pin" { check_no_pin_on_enable cachyos amd; }
@test "enable bazzite/amd: no pin" { check_no_pin_on_enable bazzite amd; }
@test "enable steamos/nvidia: no pin" { check_no_pin_on_enable steamos nvidia; }

@test "enable steamos/nvidia: environment unchanged by this feature (MESA selector still global)" {
  nvidia_driver installed
  nvidia_configs backup
  egpu_appears nvidia
  run_plugin_script egpu-enable nvidia
  assert_success
  grep -qx "MESA_VK_DEVICE_SELECT=10de:2717" "$ROOT/etc/environment"
  assert_unpinned
}

# ---------------------------------------------------------------- eject

@test "eject: pin removed once the eGPU dropped, before the handheld UI starts" {
  egpu_appears amd
  run_plugin_script egpu-enable amd
  assert_success
  assert_pinned 1002:73df
  : > "$SHIM_LOG"

  run_plugin_script egpu-eject amd
  assert_success
  assert_unpinned
  assert [ ! -e "$PIN_DIR" ]
  [ "$(log_line_of "Success! eGPU 0000:01:00.0 dropped")" -lt "$(log_line_of "Gaming Mode GPU pin removed")" ]
  [ "$(log_line_of "Gaming Mode GPU pin removed")" -lt "$(log_line_of "Starting sddm.service...")" ]
}

@test "eject: other drop-ins for gamescope-session are kept, and so is their dir" {
  seed_foreign_dropin
  egpu_present amd
  seed_pin 1002:73df
  run_plugin_script egpu-eject amd
  assert_success
  assert_unpinned
  assert [ -f "$PIN_DIR/50-user.conf" ]
}

@test "eject: a file at the pin's path that the plugin didn't write is left alone" {
  mkdir -p "$PIN_DIR"
  printf '%s\n' "[Service]" "Environment=MESA_VK_DEVICE_SELECT=1234:5678" > "$PIN"
  egpu_present amd
  run_plugin_script egpu-eject amd
  assert_success
  assert [ -f "$PIN" ]
  grep -q 1234:5678 "$PIN"
  [[ "$LOG" == *"wasn't written by XG Mobile Manager; leaving it in place."* ]]
}

@test "eject cancelled (eGPU still in use): pin kept, exit 7" {
  egpu_present amd
  record_egpu_pci
  seed_pin 1002:73df
  gpu_holders unkillable
  run_plugin_script egpu-eject amd
  assert_failure 7
  assert_pinned 1002:73df
  [[ "$LOG" == *"MESA_VK_DEVICE_SELECT=1002:73df!"* ]]
  [[ "$LOG" != *"Gaming Mode GPU pin removed"* ]]
}

@test "eject cancelled with no pin (enabled by an older version): pin restored" {
  egpu_present amd
  record_egpu_pci
  gpu_holders unkillable
  run_plugin_script egpu-eject amd
  assert_failure 7
  assert_pinned 1002:73df
  assert_called_before "systemctl --user daemon-reload" "systemctl start sddm.service"
}

@test "eject: eGPU doesn't drop from the bus: pin kept, UI restored" {
  egpu_present amd
  seed_pin 1002:73df
  egpu_drops no
  run_plugin_script egpu-eject amd
  assert_success
  assert_pinned 1002:73df
  [[ "$LOG" == *"The eGPU is still on the PCIe bus; keeping Gaming Mode pinned to it."* ]]
  assert_called "systemctl start sddm.service"
}

@test "eject with the XG Mobile already off: a leftover pin is removed" {
  seed_pin 1002:73df
  run_plugin_script egpu-eject amd
  assert_success
  assert_unpinned
}

@test "eject: user manager not running: pin removed without a reload" {
  egpu_present amd
  seed_pin 1002:73df
  no_user_session
  run_plugin_script egpu-eject amd
  assert_success
  assert_unpinned
  refute_called "systemctl --user daemon-reload"
}

@test "eject on cachyos/amd: pin code doesn't run" {
  set_os cachyos
  no_steamos_readonly
  egpu_present amd
  run_plugin_script egpu-eject amd
  assert_success
  [[ "$LOG" != *"Gaming Mode"* ]]
}

# ---------------------------------------------------------------- boot sync

@test "boot with the XG Mobile active: pin written before any login, user manager not needed" {
  ally_xg_mobile_active
  steam_not_running
  no_user_session
  : > "$SHIM_LOG"
  run_sync
  assert_success
  assert_pinned 1002:73df
  [[ "$LOG" == *"isn't running; it reads the change when it starts."* ]]
  [[ "$LOG" == *"Skipped cleanly"* ]]
  refute_called "systemctl --user"
  refute_called "setpriv"
}

@test "boot with the XG Mobile active and the user bus unreachable: pin written, warning, exit 0" {
  ally_xg_mobile_active
  user_manager_down
  run_sync
  assert_success
  assert_pinned 1002:73df
  [[ "$LOG" == *"WARNING: couldn't reload the user manager for xgmtest"* ]]
}

@test "boot with the XG Mobile active: an existing pin is refreshed (another device ID now)" {
  seed_pin 1002:73df
  egpu_ids 0x73ff
  egpu_present amd
  record_egpu_pci
  run_sync
  assert_success
  assert_pinned 1002:73ff
}

@test "boot with the XG Mobile active and an up-to-date pin: file untouched, no reload" {
  ally_xg_mobile_active
  run_sync
  assert_success
  cp "$PIN" "$BATS_TEST_TMPDIR/pin.first"
  : > "$SHIM_LOG"
  run_sync
  assert_success
  cmp "$BATS_TEST_TMPDIR/pin.first" "$PIN"
  refute_called "systemctl --user daemon-reload"
}

@test "boot without the XG Mobile after a power-off without Eject: pin removed, other drop-ins kept" {
  seed_foreign_dropin
  ally_xg_mobile_active
  run_sync
  assert_pinned 1002:73df
  power_off_without_xgm
  run_sync
  assert_success
  assert_unpinned
  assert [ -f "$PIN_DIR/50-user.conf" ]
  [[ "$LOG" == *"XG Mobile not active: egpu_enable is 0."* ]]
}

@test "boot with egpu_enable on but the cable not locked: pin removed" {
  ally_xg_mobile_active
  seed_pin 1002:73df
  set_connected 0
  run_sync
  assert_success
  assert_unpinned
  [[ "$LOG" == *"isn't connected (egpu_connected=0)"* ]]
}

@test "boot with egpu_enable on but the recorded eGPU gone from the bus: pin removed" {
  egpu_present amd
  record_egpu_pci 0000:05:00.0
  seed_pin 1002:73df
  run_sync
  assert_success
  assert_unpinned
  [[ "$LOG" == *"no eGPU PCI device was found"* ]]
}

@test "boot with egpu_enable on but egpu_enable unreadable: pin removed" {
  seed_pin 1002:73df
  rm "$ROOT/sys/devices/platform/asus-nb-wmi/egpu_enable"
  run_sync
  assert_success
  assert_unpinned
}

@test "boot: eGPU with malformed sysfs IDs: no pin, a clear log line, exit 0" {
  seed_pin 1002:73df
  egpu_ids 0x73d
  egpu_present amd
  record_egpu_pci
  run_sync
  assert_success
  assert_unpinned
  [[ "$LOG" == *"Gaming Mode GPU pin not applied: 0000:01:00.0 has missing or malformed vendor/device IDs."* ]]
  [[ "$LOG" == *"WARNING: Gaming Mode isn't pinned to the XG Mobile for this boot; it starts on the default GPU."* ]]
}

@test "boot: the only non-boot-VGA device isn't a display controller: no pin" {
  egpu_ids 0x73df 0x040300
  egpu_present amd
  run_sync
  assert_success
  assert_unpinned
}

@test "boot: the recorded eGPU is the boot VGA device: refused, no pin" {
  egpu_ids 0x73df 0x030000 1
  egpu_present amd
  record_egpu_pci
  run_sync
  assert_success
  assert_unpinned
  [[ "$LOG" == *"0000:01:00.0 is the boot VGA device (the internal GPU)"* ]]
}

@test "boot steamos with an NVIDIA eGPU: a leftover AMD pin is removed, NVIDIA sync unchanged" {
  seed_pin 1002:73df
  egpu_present nvidia
  record_egpu_pci
  echo "WLR_DRM_DEVICES=/dev/dri/card2:/dev/dri/card0" >> "$ROOT/etc/environment"
  run_sync
  assert_success
  assert_unpinned
  grep -qx "WLR_DRM_DEVICES=/dev/dri/card1:/dev/dri/card0" "$ROOT/etc/environment"
}

check_no_pin_at_boot() {
  set_os "$1"
  no_steamos_readonly
  egpu_present amd
  run_sync
  assert_success
  assert [ ! -e "$ROOT/etc/systemd/user/gamescope-session.service.d" ]
}

@test "boot on cachyos with an AMD eGPU: no pin written" { check_no_pin_at_boot cachyos; }
@test "boot on bazzite with an AMD eGPU: no pin written" { check_no_pin_at_boot bazzite; }

@test "boot: eGPU's sysfs device file missing: no pin, exit 0" {
  seed_pin 1002:73df
  egpu_present amd
  record_egpu_pci
  rm "$ROOT/sys/bus/pci/devices/0000:01:00.0/device"
  run_sync
  assert_success
  assert_unpinned
  [[ "$LOG" == *"has missing or malformed vendor/device IDs"* ]]
}

# ---------------------------------------------------------------- uninstall / rollback

@test "remove-gaming-pin: removes the plugin's pin, reloads, keeps other drop-ins" {
  seed_foreign_dropin
  seed_pin 1002:73df
  run_script remove-gaming-pin "$LOG_DIR"
  assert_success
  assert_unpinned
  assert [ -f "$PIN_DIR/50-user.conf" ]
  assert_called "systemctl --user daemon-reload"
  [[ "$output" == *"Gaming Mode GPU pin removed"* ]]
  [[ "$(cat "$LOG_DIR/remove_gaming_pin.log")" == *"Gaming Mode GPU pin removed"* ]]
}

@test "remove-gaming-pin: nothing to remove: says so, no reload, exit 0" {
  run_script remove-gaming-pin "$LOG_DIR"
  assert_success
  [[ "$output" == *"No Gaming Mode GPU pin to remove"* ]]
  refute_called "systemctl"
}

@test "remove-gaming-pin: a file the plugin didn't write is kept" {
  mkdir -p "$PIN_DIR"
  printf '%s\n' "[Service]" "Environment=FOO=1" > "$PIN"
  run_script remove-gaming-pin "$LOG_DIR"
  assert_success
  assert [ -f "$PIN" ]
}

@test "remove-gaming-pin: never runs the NVIDIA uninstaller or touches the eGPU environment" {
  seed_pin 1002:73df
  echo "WLR_DRM_DEVICES=/dev/dri/card1:/dev/dri/card0" >> "$ROOT/etc/environment"
  cp "$ROOT/etc/environment" "$BATS_TEST_TMPDIR/environment.before"
  run_script remove-gaming-pin "$LOG_DIR"
  assert_success
  cmp "$BATS_TEST_TMPDIR/environment.before" "$ROOT/etc/environment"
  refute_called "steamos-readonly"
  refute_called "modprobe"
  refute_called "pacman"
  refute_called "systemctl unset-environment"
}

@test "remove-gaming-pin: half-written temp files from an interrupted write are cleaned too" {
  seed_pin 1002:73df
  : > "$PIN.tmp.12345"
  run_script remove-gaming-pin "$LOG_DIR"
  assert_success
  assert_unpinned
  assert [ ! -e "$PIN.tmp.12345" ]
}

@test "remove-gaming-pin: the sleep/wake diagnostics units are disabled and removed, then a reload" {
  local unit
  mkdir -p "$SHIM_STATE/enabled"
  for unit in xgmobile-sleep-log.service xgmobile-wake-log.service; do
    printf '%s\n' '[Service]' "ExecStart=/x/bin/egpu-wake-log" > "$ROOT/etc/systemd/system/$unit"
    touch "$SHIM_STATE/enabled/$unit"
  done
  run_script remove-gaming-pin "$LOG_DIR"
  assert_success
  for unit in xgmobile-sleep-log.service xgmobile-wake-log.service; do
    assert [ ! -e "$ROOT/etc/systemd/system/$unit" ]
    assert [ ! -e "$SHIM_STATE/enabled/$unit" ]
    [[ "$output" == *"Removed $unit (sleep/wake diagnostics)."* ]]
  done
  assert_called_before "systemctl disable xgmobile-wake-log.service" "systemctl daemon-reload"
  # The boot safety net isn't the uninstaller's business here.
  refute_called "systemctl disable xgmobile-boot-sync.service"
}

# ---------------------------------------------------------------- built-in screen
# Pinned, gamescope never drives the built-in panel, and the kernel console kept it lit. The
# connector's sysfs status is forced "off" while pinned and back to "detect" when the pin goes. In
# the sandbox status is a plain file, so it holds what was last written.

# internal_panel <status>: the Ally's built-in panel (on the iGPU, card0 here) and an external DP
# output on the same GPU, which must never be touched.
internal_panel() {
  mkdir -p "$ROOT/sys/class/drm/card0-eDP-1" "$ROOT/sys/class/drm/card0-DP-2"
  echo "$1" > "$ROOT/sys/class/drm/card0-eDP-1/status"
  echo disconnected > "$ROOT/sys/class/drm/card0-DP-2/status"
}

panel_status() { cat "$ROOT/sys/class/drm/card0-eDP-1/status"; }

assert_external_untouched() { assert_equal "$(cat "$ROOT/sys/class/drm/card0-DP-2/status")" disconnected; }

@test "screen: enable steamos/amd turns the built-in screen off with the pin, before the session starts" {
  internal_panel connected
  egpu_appears amd
  run_plugin_script egpu-enable amd
  assert_success
  assert_pinned 1002:73df
  assert_equal "$(panel_status)" off
  assert_external_untouched
  [ "$(log_line_of "Gaming Mode GPU pin set")" -lt "$(log_line_of "Built-in screen turned off while Game Mode runs on the XG Mobile (card0-eDP-1).")" ]
  [ "$(log_line_of "Built-in screen turned off")" -lt "$(log_line_of "Refreshing DRM session...")" ]
}

@test "screen: enable again with the screen already off: not written again" {
  internal_panel disconnected
  ally_xg_mobile_active
  run_plugin_script egpu-enable amd
  assert_success
  assert_equal "$(panel_status)" disconnected
  [[ "$LOG" != *"Built-in screen"* ]]
}

@test "screen: enable can't write the status: warning, still pinned, exit 0" {
  internal_panel connected
  chmod 444 "$ROOT/sys/class/drm/card0-eDP-1/status"
  egpu_appears amd
  run_plugin_script egpu-enable amd
  assert_success
  assert_pinned 1002:73df
  [[ "$LOG" == *"WARNING: couldn't turn off the built-in screen (card0-eDP-1); it may stay lit."* ]]
}

@test "screen: enable with a malformed eGPU ID (no pin): the built-in screen stays on" {
  internal_panel connected
  egpu_ids 0xZZZZ
  egpu_appears amd
  run_plugin_script egpu-enable amd
  assert_failure 8
  assert_equal "$(panel_status)" connected
}

@test "screen: enable fails (eGPU never appears): a screen left off is turned back on" {
  internal_panel disconnected
  seed_pin 1002:73df
  egpu_appears never
  run_plugin_script egpu-enable amd
  assert_failure 5
  assert_equal "$(panel_status)" detect
}

check_screen_untouched_on_enable() {
  internal_panel connected
  check_no_pin_on_enable "$@"
  assert_equal "$(panel_status)" connected
}

@test "screen: enable cachyos/amd leaves the built-in screen alone" { check_screen_untouched_on_enable cachyos amd; }
@test "screen: enable steamos/nvidia leaves the built-in screen alone" { check_screen_untouched_on_enable steamos nvidia; }

@test "screen: eject turns the built-in screen back on before the handheld UI starts" {
  internal_panel connected
  egpu_appears amd
  run_plugin_script egpu-enable amd
  assert_equal "$(panel_status)" off
  echo disconnected > "$ROOT/sys/class/drm/card0-eDP-1/status"   # what the kernel reports once forced off
  : > "$SHIM_LOG"

  run_plugin_script egpu-eject amd
  assert_success
  assert_equal "$(panel_status)" detect
  assert_external_untouched
  [ "$(log_line_of "Built-in screen turned back on (card0-eDP-1).")" -lt "$(log_line_of "Starting sddm.service...")" ]
}

@test "screen: eject cancelled (eGPU still in use): the built-in screen stays off" {
  internal_panel disconnected
  egpu_present amd
  record_egpu_pci
  seed_pin 1002:73df
  gpu_holders unkillable
  run_plugin_script egpu-eject amd
  assert_failure 7
  assert_equal "$(panel_status)" disconnected
}

@test "screen: eject with the eGPU still on the bus: the built-in screen stays off" {
  internal_panel disconnected
  egpu_present amd
  seed_pin 1002:73df
  egpu_drops no
  run_plugin_script egpu-eject amd
  assert_success
  assert_equal "$(panel_status)" disconnected
}

@test "screen: eject can't write the status: warning names the fix, eject still succeeds" {
  internal_panel disconnected
  chmod 444 "$ROOT/sys/class/drm/card0-eDP-1/status"
  egpu_present amd
  seed_pin 1002:73df
  run_plugin_script egpu-eject amd
  assert_success
  assert_unpinned
  [[ "$LOG" == *"WARNING: couldn't turn the built-in screen back on (card0-eDP-1); a reboot does."* ]]
}

@test "screen: boot with the XG Mobile active turns the built-in screen off" {
  internal_panel connected
  ally_xg_mobile_active
  steam_not_running
  no_user_session
  run_sync
  assert_success
  assert_equal "$(panel_status)" off
}

@test "screen: boot without the XG Mobile leaves a connected built-in screen alone" {
  internal_panel connected
  seed_pin 1002:73df
  run_sync
  assert_success
  assert_unpinned
  assert_equal "$(panel_status)" connected
}

@test "screen: remove-gaming-pin turns the built-in screen back on, with or without a pin" {
  internal_panel disconnected
  seed_pin 1002:73df
  run_script remove-gaming-pin "$LOG_DIR"
  assert_success
  assert_equal "$(panel_status)" detect

  echo disconnected > "$ROOT/sys/class/drm/card0-eDP-1/status"
  run_script remove-gaming-pin "$LOG_DIR"
  assert_success
  assert_equal "$(panel_status)" detect
  [[ "$output" == *"Built-in screen turned back on (card0-eDP-1)."* ]]
}
