#!/usr/bin/env bats
# bin/egpu-wake-log: the sleep/wake diagnostics (xgmobile-sleep-log.service runs it with "before",
# xgmobile-wake-log.service with "after"). Read-only; always exits 0.

setup_file() {
  load helpers/sandbox
  xgm_setup_file
}

setup() {
  load helpers/sandbox
  make_root
  WLOG="$LOG_DIR/sleep_wake.log"
}

run_wake() { run_script egpu-wake-log "$1" "$LOG_DIR"; }

EGPU_DIR() { echo "$ROOT/sys/devices/pci0000:00/0000:00:01.1/0000:01:00.0"; }

# The AMD XG Mobile on, with link, clock and load files as amdgpu has them, behind its root port
# (0000:00:01.1, PCIe 3.0 x4). The eGPU's own link reads 16 GT/s x16 (the XG Mobile's internal bridge).
xgm_on_with_sysfs() {
  egpu_present amd
  local gpu port
  gpu=$(EGPU_DIR)
  port=$(dirname "$gpu")
  echo "16.0 GT/s PCIe" > "$gpu/current_link_speed"
  echo 16 > "$gpu/current_link_width"
  echo "16.0 GT/s PCIe" > "$gpu/max_link_speed"
  echo 16 > "$gpu/max_link_width"
  echo "8.0 GT/s PCIe" > "$port/current_link_speed"
  echo 4 > "$port/current_link_width"
  echo 97 > "$gpu/gpu_busy_percent"
  echo auto > "$gpu/power_dpm_force_performance_level"
  printf '%s\n' "0: 300Mhz " "1: 500Mhz " "2: 2700Mhz *" > "$gpu/pp_dpm_sclk"
  printf '%s\n' "0: 2.5GT/s, x1 310Mhz " "1: 8.0GT/s, x4 619Mhz *" > "$gpu/pp_dpm_pcie"
  local hw="$gpu/hwmon/hwmon3"
  mkdir -p "$hw"
  echo 148000000 > "$hw/power1_average"
  echo 165000000 > "$hw/power1_cap"
  echo 61000 > "$hw/temp1_input"; echo edge > "$hw/temp1_label"
  echo 80500 > "$hw/temp2_input"; echo junction > "$hw/temp2_label"
  echo 1650 > "$hw/fan1_input"
}

# The Ally's side: asus-armoury power limits, platform profile, two CPU cores, CPU pressure.
ally_sysfs() {
  local fa="$ROOT/sys/class/firmware-attributes/asus-armoury/attributes" a v
  for a in ppt_pl1_spl:30 ppt_pl2_sppt:43 ppt_pl3_fppt:53; do
    mkdir -p "$fa/${a%:*}"
    echo "${a#*:}" > "$fa/${a%:*}/current_value"
  done
  mkdir -p "$ROOT/sys/firmware/acpi" "$ROOT/proc/pressure"
  echo balanced > "$ROOT/sys/firmware/acpi/platform_profile"
  for v in 0:1200000 1:3400000; do
    mkdir -p "$ROOT/sys/devices/system/cpu/cpu${v%:*}/cpufreq"
    echo "${v#*:}" > "$ROOT/sys/devices/system/cpu/cpu${v%:*}/cpufreq/scaling_cur_freq"
    echo $((${v#*:} / 2)) > "$ROOT/sys/devices/system/cpu/cpu${v%:*}/cpufreq/cpuinfo_avg_freq"
    echo 1100000 > "$ROOT/sys/devices/system/cpu/cpu${v%:*}/cpufreq/scaling_min_freq"
    echo 5134889 > "$ROOT/sys/devices/system/cpu/cpu${v%:*}/cpufreq/scaling_max_freq"
    echo powersave > "$ROOT/sys/devices/system/cpu/cpu${v%:*}/cpufreq/scaling_governor"
    echo balance_performance > "$ROOT/sys/devices/system/cpu/cpu${v%:*}/cpufreq/energy_performance_preference"
  done
  printf '%s\n' "some avg10=12.50 avg60=3.00 avg300=1.00 total=5" "full avg10=0.00 avg60=0.00 avg300=0.00 total=0" \
    > "$ROOT/proc/pressure/cpu"
}

# fake_client <pid> <comm> <fd> <client id> <pdev> <vram KiB> <gtt KiB> [evicted KiB]
fake_client() {
  mkdir -p "$ROOT/proc/$1/fdinfo"
  echo "$2" > "$ROOT/proc/$1/comm"
  printf '%s\n' "drm-driver:	amdgpu" "drm-client-id:	$4" "drm-pdev:	$5" \
    "drm-resident-gtt:	$7 KiB" "drm-resident-vram:	$6 KiB" "amd-evicted-vram:	${8:-0} KiB" \
    > "$ROOT/proc/$1/fdinfo/$3"
}

@test "XG Mobile off: one line, no snapshot, exit 0" {
  run_wake before
  assert_success
  run cat "$WLOG"
  assert_output --regexp '^--- before sleep at .*: XG Mobile not active, nothing logged ---$'
}

@test "before: snapshot of each GPU, the eGPU's bridges up to the root port, clocks and load" {
  xgm_on_with_sysfs
  run_wake before
  assert_success
  local log
  log=$(cat "$WLOG")
  [[ "$log" == *"=== Before sleep at "* ]]
  [[ "$log" == *"GPU 0000:01:00.0 0x1002:0x73df boot_vga=0 card=card1"* ]]
  [[ "$log" == *"  link 16.0 GT/s PCIe x16 (max 16.0 GT/s PCIe x16)"* ]]
  [[ "$log" == *"  bridge 0000:00:01.1 link 8.0 GT/s PCIe x4"* ]]
  [[ "$log" == *"  busy=97% perf_level=auto runtime_pm=?"* ]]
  [[ "$log" == *"  sclk=2700Mhz mclk=? pcie=8.0GT/s, x4 619Mhz"* ]]
  [[ "$log" == *"  power=148W cap=165W edge=61C junction=80C fan=1650rpm"* ]]
  [[ "$log" == *"GPU 0000:08:00.0 0x1002:0x15bf boot_vga=1 card=card0"* ]]
  [[ "$log" == *"System: ppt=?/?/?W (pl1/pl2/pl3) platform_profile=? governor=? epp=?"* ]]
  [[ "$log" == *"  cpu mhz=? measured mhz=? limits=?-?mhz pressure=%"* ]]
  [[ "$log" != *"  smu "* ]]
  [[ "$log" != *"after wake"* ]]
  refute_called "sleep"
}

@test "system: power limits, platform profile, CPU governor, EPP, clocks and pressure" {
  xgm_on_with_sysfs
  ally_sysfs
  run_wake before
  assert_success
  local log
  log=$(cat "$WLOG")
  [[ "$log" == *"System: ppt=30/43/53W (pl1/pl2/pl3) platform_profile=balanced governor=powersave epp=balance_performance"* ]]
  [[ "$log" == *"  cpu mhz avg=2300 max=3400 measured mhz avg=1150 max=1700 limits=1100-5134mhz pressure=12.50%"* ]]
}

# gpu_metrics <pci dir> <format> <content> [core MHz...]: a 120-byte gpu_metrics_v2_1 as amdgpu
# writes it (little-endian), with current_coreclk[] at byte 88 (unused cores 0xffff) and
# throttle_status 0x00010004 at byte 108.
gpu_metrics() {
  local dir="$1" i b="" c
  local -a cores=("${@:4}")
  le16() { printf '\\x%02x\\x%02x' $(($1 & 255)) $(($1 >> 8)); }
  b+=$(le16 120)$(printf '\\x%02x\\x%02x' "$2" "$3")
  for ((i = 4; i < 88; i += 2)); do b+=$(le16 0); done
  for ((i = 0; i < 8; i++)); do c=${cores[i]:-65535}; b+=$(le16 "$c"); done
  for ((i = 104; i < 108; i += 2)); do b+=$(le16 0); done
  b+=$(le16 4)$(le16 1)
  for ((i = 112; i < 120; i += 2)); do b+=$(le16 0); done
  printf "$b" > "$dir/gpu_metrics"
}

@test "APU SMU metrics: each core's clock and the throttle bits (v2.1); other layouts named; dGPU none" {
  xgm_on_with_sysfs
  local igpu
  igpu=$(readlink -f "$ROOT/sys/bus/pci/devices/0000:08:00.0")
  gpu_metrics "$igpu" 2 1 544 544 4800 2400
  gpu_metrics "$(EGPU_DIR)" 1 3 2700
  run_wake before
  assert_success
  local log
  log=$(cat "$WLOG")
  [[ "$log" == *"GPU 0000:08:00.0 "*"  smu cores=544,544,4800,2400mhz throttle=0x00010004"* ]]
  [[ "$(grep -c '  smu ' "$WLOG")" == 1 ]]
  gpu_metrics "$igpu" 2 3
  run_wake before
  assert_success
  run grep '  smu ' "$WLOG"
  assert_output "  smu gpu_metrics v2.3 (not decoded)"
}

@test "GPU clients: per process and GPU, in MiB, a client shared by several fds counted once" {
  xgm_on_with_sysfs
  # The game: one client on the eGPU through two fds, with VRAM evicted to system RAM.
  fake_client 500 ForzaHorizon5.e 7 11 0000:01:00.0 2097152 4194304 1048576
  fake_client 500 ForzaHorizon5.e 9 11 0000:01:00.0 2097152 4194304 1048576
  # gamescope on both GPUs, two clients on the eGPU (summed).
  fake_client 600 gamescope-wl 3 21 0000:01:00.0 102400 1024
  fake_client 600 gamescope-wl 4 22 0000:01:00.0 102400 1024
  fake_client 600 gamescope-wl 5 23 0000:08:00.0 10240 2048
  # Not a DRM fd.
  mkdir -p "$ROOT/proc/700/fdinfo"
  printf '%s\n' "pos:	0" "flags:	02" > "$ROOT/proc/700/fdinfo/1"
  run_wake before
  assert_success
  local log
  log=$(cat "$WLOG")
  [[ "$log" == *"  500 ForzaHorizon5.e on 0000:01:00.0: vram=2048MiB gtt=4096MiB evicted=1024MiB"* ]]
  [[ "$log" == *"  600 gamescope-wl on 0000:01:00.0: vram=200MiB gtt=2MiB evicted=0MiB"* ]]
  [[ "$log" == *"  600 gamescope-wl on 0000:08:00.0: vram=10MiB gtt=2MiB evicted=0MiB"* ]]
  [[ "$log" != *" 700 "* ]]
}

@test "after: snapshots right away, 30 s and 120 s later, then the kernel messages of the last sleep" {
  xgm_on_with_sysfs
  # Real order: amdgpu logs its resume before "PM: suspend exit".
  printf '%s\n' "[1.0] amdgpu 0000:01:00.0: old boot message" "[2.0] PM: suspend entry (s2idle)" \
    "[3.0] amdgpu 0000:01:00.0: from the first wake" "[3.5] PM: suspend exit" \
    "[4.0] PM: suspend entry (s2idle)" \
    "[5.0] amdgpu 0000:01:00.0: SMU is resumed successfully!" \
    "[5.05] amdgpu 0000:01:00.0: ring gfx_0.0.0 uses VM inv eng 0 on hub 0" \
    "[5.1] amdgpu 0000:01:00.0: [drm] Losing delta precision while programming shaper LUT." \
    "[5.2] usb 1-1: unrelated" "[5.3] PM: suspend exit" > "$SHIM_STATE/dmesg"
  run_wake after
  assert_success
  assert_called "sleep 30"
  assert_called "sleep 90"
  local log
  log=$(cat "$WLOG")
  [[ "$log" == *"=== Right after wake at "* ]]
  [[ "$log" == *"=== 30s after wake at "*"=== 120s after wake at "* ]]
  [[ "$log" == *"  [5.3] PM: suspend exit"* ]]
  [[ "$log" != *"uses VM inv eng"* ]]
  [[ "$log" == *"  [5.0] amdgpu 0000:01:00.0: SMU is resumed successfully!"* ]]
  [[ "$log" != *"from the first wake"* ]]
  [[ "$log" != *"old boot message"* ]]
  [[ "$log" != *"Losing delta precision"* ]]
  [[ "$log" != *"unrelated"* ]]
  assert_called "sync -- $WLOG"
}

@test "XGM_WAKE_SAMPLES sets the sample times; bad or out-of-order ones are skipped" {
  xgm_on_with_sysfs
  XGM_WAKE_SAMPLES="5 x 3 12" run_wake after
  assert_success
  assert_called "sleep 5"
  assert_called "sleep 7"
  refute_called "sleep 30"
  local log
  log=$(cat "$WLOG")
  [[ "$log" == *"=== 5s after wake at "*"=== 12s after wake at "* ]]
  [[ "$log" != *"=== 3s after"* ]]
}

@test "before rotates the previous sleep's log; after appends to the current one" {
  xgm_on_with_sysfs
  echo "previous sleep" > "$WLOG"
  KEEP_LOG_DIR=1 run_wake before
  assert_success
  assert_equal "$(cat "$LOG_DIR/sleep_wake.prev.log")" "previous sleep"
  KEEP_LOG_DIR=1 run_wake after
  assert_success
  local log
  log=$(cat "$WLOG")
  [[ "$log" == *"=== Before sleep at "*"=== Right after wake at "* ]]
}

@test "unknown mode: usage, exit 0, nothing written" {
  run_wake sideways
  assert_success
  assert_output "Usage: egpu-wake-log before|after [log dir]"
  assert [ ! -e "$WLOG" ]
}

@test "read-only: writes nothing outside the log, never calls systemctl or touches egpu_enable" {
  xgm_on_with_sysfs
  touch "$BATS_TEST_TMPDIR/marker"
  run_wake after
  assert_success
  run find "$ROOT" -newer "$BATS_TEST_TMPDIR/marker" -type f
  assert_output ""
  refute_called "systemctl"
  refute_called "steamos-readonly"
  assert_equal "$(cat "$ROOT/sys/devices/platform/asus-nb-wmi/egpu_enable")" 1
}

# systemd ignores an unknown key with only a warning: a misspelled Condition would leave the units
# running a missing script after the plugin is removed. Skipped where systemd-analyze isn't installed.
@test "unit templates: systemd-analyze verify accepts both, with the plugin path filled in" {
  command -v systemd-analyze >/dev/null || skip "systemd-analyze not installed"
  local unit dir="$BATS_TEST_TMPDIR/units"
  mkdir -p "$dir"
  for unit in xgmobile-sleep-log.service xgmobile-wake-log.service; do
    sed "s|@EGPU_WAKE_LOG@|$XGM_REPO/bin/egpu-wake-log|g" "$XGM_REPO/assets/services/$unit" > "$dir/$unit"
  done
  run systemd-analyze verify "$dir/xgmobile-sleep-log.service" "$dir/xgmobile-wake-log.service"
  assert_success
  assert_output ""
}
