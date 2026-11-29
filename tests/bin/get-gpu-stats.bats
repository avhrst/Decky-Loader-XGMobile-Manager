#!/usr/bin/env bats
# bin/get-gpu-stats: always prints one valid JSON object.

setup_file() {
  load helpers/sandbox
  xgm_setup_file
}

setup() {
  load helpers/sandbox
  make_root
}

# Parses $output as JSON and prints "key=value" lines, sorted.
json_fields() {
  python3 -c '
import json, sys
data = json.loads(sys.stdin.buffer.read().decode("utf-8"))
for k in sorted(data):
  print(f"{k}={data[k]}")
' <<< "$output"
}

# fake_nvidia_smi "<csv lines>" [exit code]: answers only the combined query (one line per GPU)
# and logs each call.
fake_nvidia_smi() {
  printf '%s\n' "$1" > "$ROOT/usr/bin/nvidia-smi.out"
  cat > "$ROOT/usr/bin/nvidia-smi" <<EOF
#!/usr/bin/env bash
echo "nvidia-smi \$*" >> "\$SHIM_LOG"
[ "\$1" = "--query-gpu=temperature.gpu,utilization.gpu,memory.used,memory.total,power.draw,enforced.power.limit,pci.bus_id" ] || exit 9
[ "\$#" = 2 ] && [ "\$2" = "--format=csv,noheader,nounits" ] || exit 9
cat "$ROOT/usr/bin/nvidia-smi.out"
exit ${2:-0}
EOF
  chmod +x "$ROOT/usr/bin/nvidia-smi"
}

# Every numeric key, as json_fields prints a null
assert_numerics_null() {
  local key
  for key in power_limit_w power_w temp_c util_pct vram_mb vram_total_mb; do
    assert_line "$key=None"
  done
}

@test "nvidia: nvidia-smi values in valid JSON" {
  set_lsmod nvidia
  fake_nvidia_smi "61, 87, 5120, 16376, 142.30, 150.00, 00000000:01:00.0"

  run_script get-gpu-stats "$DATA_DIR"
  assert_success
  run json_fields
  assert_success
  assert_output "$(printf '%s\n' 'power=142.30W' 'power_limit_w=150.0' 'power_w=142.3' 'temp=61°C' 'temp_c=61' \
    'util=87%' 'util_pct=87' 'vendor=nvidia' 'vram=5120MB' 'vram_mb=5120' 'vram_total_mb=16376')"
}

@test "nvidia: one nvidia-smi call per poll" {
  set_lsmod nvidia
  fake_nvidia_smi "61, 87, 5120, 16376, 142.30, 150.00, 00000000:01:00.0"
  run_script get-gpu-stats "$DATA_DIR"
  assert_success
  run grep -c "^nvidia-smi " "$SHIM_LOG"
  assert_output "1"
}

@test "nvidia: [N/A] and [Not Supported] fields are null" {
  set_lsmod nvidia
  fake_nvidia_smi "61, [Not Supported], 5120, 16376, 142.30, [N/A], 00000000:01:00.0"
  run_script get-gpu-stats "$DATA_DIR"
  assert_success
  run json_fields
  assert_success
  assert_line "power_limit_w=None"
  assert_line "util_pct=None"
  # nvidia-smi's text never reaches the old string keys
  assert_line "util=0%"
  assert_line "power_w=142.3"
  assert_line "temp_c=61"
}

@test "nvidia: an empty field is null" {
  set_lsmod nvidia
  fake_nvidia_smi "61, 87, 5120, , 142.30, 150.00, 00000000:01:00.0"
  run_script get-gpu-stats "$DATA_DIR"
  run json_fields
  assert_success
  assert_line "vram_total_mb=None"
  assert_line "vram_mb=5120"
}

@test "nvidia-smi failing: still valid JSON, numerics null" {
  set_lsmod nvidia
  # A failing nvidia-smi prints its error on stdout
  fake_nvidia_smi 'NVIDIA-SMI has failed because it could not communicate with the "NVIDIA" driver.' 9
  run_script get-gpu-stats "$DATA_DIR"
  assert_success
  run json_fields
  assert_success
  assert_line "vendor=nvidia"
  assert_line "temp=0°C"
  assert_line "power=0W"
  assert_numerics_null
}

@test "nvidia: two GPUs (a Flow laptop's dGPU first): the recorded eGPU's line" {
  set_lsmod nvidia
  record_egpu_pci 0000:0a:00.0
  # nvidia-smi prints an 8-digit domain and uppercase hex
  fake_nvidia_smi "$(printf '%s\n' "45, 10, 300, 4096, 20.00, 80.00, 00000000:64:00.0" \
    "61, 87, 5120, 16376, 142.30, 150.00, 00000000:0A:00.0")"
  run_script get-gpu-stats "$DATA_DIR"
  assert_success
  run json_fields
  assert_success
  assert_line "temp_c=61"
  assert_line "power_limit_w=150.0"
}

@test "nvidia: two GPUs, the eGPU first: the recorded eGPU's line, not the last" {
  set_lsmod nvidia
  record_egpu_pci 0000:01:00.0
  fake_nvidia_smi "$(printf '%s\n' "61, 87, 5120, 16376, 142.30, 150.00, 00000000:01:00.0" \
    "45, 10, 300, 4096, 20.00, 80.00, 00000000:64:00.0")"
  run_script get-gpu-stats "$DATA_DIR"
  run json_fields
  assert_success
  assert_line "temp_c=61"
}

@test "nvidia: two GPUs, no recorded eGPU address: the last line" {
  set_lsmod nvidia
  fake_nvidia_smi "$(printf '%s\n' "45, 10, 300, 4096, 20.00, 80.00, 00000000:0A:00.0" \
    "61, 87, 5120, 16376, 142.30, 150.00, 00000000:64:00.0")"
  run_script get-gpu-stats "$DATA_DIR"
  run json_fields
  assert_success
  assert_line "temp_c=61"
}

@test "nvidia: two GPUs, the recorded address matches neither: the last line" {
  set_lsmod nvidia
  record_egpu_pci 0000:05:00.0
  fake_nvidia_smi "$(printf '%s\n' "45, 10, 300, 4096, 20.00, 80.00, 00000000:0A:00.0" \
    "61, 87, 5120, 16376, 142.30, 150.00, 00000000:64:00.0")"
  run_script get-gpu-stats "$DATA_DIR"
  run json_fields
  assert_success
  assert_line "temp_c=61"
}

@test "nvidia: one GPU with the recorded address: its line" {
  set_lsmod nvidia
  record_egpu_pci 0000:01:00.0
  fake_nvidia_smi "61, 87, 5120, 16376, 142.30, 150.00, 00000000:01:00.0"
  run_script get-gpu-stats "$DATA_DIR"
  run json_fields
  assert_success
  assert_line "temp_c=61"
  assert_line "power=142.30W"
}

@test "nvidia without nvidia-smi: zeros, still valid JSON" {
  set_lsmod nvidia
  run_script get-gpu-stats "$DATA_DIR"
  assert_success
  run json_fields
  assert_success
  assert_line "vendor=nvidia"
  assert_line "temp=0°C"
  assert_numerics_null
}

# amd_egpu [cardN] [renderDN]: the AMD XG Mobile (6850M XT: class 0x038000, no boot_vga file) on
# the bus with its DRM nodes, next to the sandbox's iGPU.
amd_egpu() {
  fake_gpu_add "$FAKE_EGPU_PCI_ADDR" 0x1002 none "${1:-card1}" "${2:-renderD129}" "" 0x73df 0x038000
}

# amd_stats <pci address> <temp mC> <busy %> <vram used B> [power uW]: that GPU's amdgpu sysfs values.
amd_stats() {
  local dev
  dev=$(fake_gpu_pci_dir "$1")
  mkdir -p "$dev/hwmon/hwmon3"
  echo "$2" > "$dev/hwmon/hwmon3/temp1_input"
  echo "$3" > "$dev/gpu_busy_percent"
  echo "$4" > "$dev/mem_info_vram_used"
  [ -z "${5:-}" ] || echo "$5" > "$dev/hwmon/hwmon3/power1_average"
}

amd_egpu_dev() { fake_gpu_pci_dir "$FAKE_EGPU_PCI_ADDR"; }

@test "amd: sysfs values converted, valid JSON" {
  set_lsmod amdgpu
  amd_egpu
  record_egpu_pci
  local dev
  dev=$(amd_egpu_dev)
  amd_stats "$FAKE_EGPU_PCI_ADDR" 54000 37 1073741824 15000000
  echo 17163091968 > "$dev/mem_info_vram_total"
  echo 120000000 > "$dev/hwmon/hwmon3/power1_cap"

  run_script get-gpu-stats "$DATA_DIR"
  assert_success
  run json_fields
  assert_success
  assert_output "$(printf '%s\n' 'power=15W' 'power_limit_w=120' 'power_w=15.0' 'temp=54°C' 'temp_c=54' \
    'util=37%' 'util_pct=37' 'vendor=amd' 'vram=1024MB' 'vram_mb=1024' 'vram_total_mb=16368')"
}

# The Ally with an AMD XG Mobile: the eGPU is card0 and the iGPU card1. The panel showed the
# iGPU's values (it read card1) while Game Mode ran on the XG Mobile.
@test "amd: eGPU card0, iGPU card1: the eGPU's values, not the iGPU's" {
  set_lsmod amdgpu
  gpu_numbering card1 renderD129 card0 renderD128
  amd_egpu card0 renderD128
  record_egpu_pci
  amd_stats "$FAKE_IGPU_PCI_ADDR" 70000 99 536870912
  amd_stats "$FAKE_EGPU_PCI_ADDR" 52000 12 2147483648
  run_script get-gpu-stats "$DATA_DIR"
  assert_success
  run json_fields
  assert_line "temp_c=52"
  assert_line "util_pct=12"
  assert_line "vram_mb=2048"
}

@test "amd: eGPU card1, iGPU card0: the eGPU's values" {
  set_lsmod amdgpu
  amd_egpu card1 renderD129
  record_egpu_pci
  amd_stats "$FAKE_IGPU_PCI_ADDR" 70000 99 536870912
  amd_stats "$FAKE_EGPU_PCI_ADDR" 52000 12 2147483648
  run_script get-gpu-stats "$DATA_DIR"
  run json_fields
  assert_line "temp_c=52"
  assert_line "vram_mb=2048"
}

@test "amd: no recorded address: the display controller that isn't the boot VGA" {
  set_lsmod amdgpu
  gpu_numbering card1 renderD129 card0 renderD128
  amd_egpu card0 renderD128
  amd_stats "$FAKE_IGPU_PCI_ADDR" 70000 99 536870912
  amd_stats "$FAKE_EGPU_PCI_ADDR" 52000 12 2147483648
  run_script get-gpu-stats "$DATA_DIR"
  run json_fields
  assert_line "temp_c=52"
  assert_line "util_pct=12"
}

@test "amd: no eGPU (ejected): numerics null, never the iGPU's values" {
  set_lsmod amdgpu
  gpu_numbering card1 renderD129 card0 renderD128
  amd_stats "$FAKE_IGPU_PCI_ADDR" 70000 99 536870912
  run_script get-gpu-stats "$DATA_DIR"
  assert_success
  run json_fields
  assert_success
  assert_line "vendor=amd"
  assert_line "temp=0°C"
  assert_numerics_null
}

@test "amd: helper missing: still valid JSON, numerics null" {
  set_lsmod amdgpu
  amd_egpu
  record_egpu_pci
  amd_stats "$FAKE_EGPU_PCI_ADDR" 52000 12 2147483648
  run_without_helper get-gpu-stats "$DATA_DIR"
  assert_success
  run json_fields
  assert_success
  assert_line "vendor=amd"
  assert_numerics_null
}

@test "amd: unreadable sysfs values are null, string keys still zero" {
  set_lsmod amdgpu
  amd_egpu
  record_egpu_pci
  mkdir -p "$(amd_egpu_dev)/hwmon/hwmon3"
  run_script get-gpu-stats "$DATA_DIR"
  assert_success
  run json_fields
  assert_success
  assert_line "temp=0°C"
  assert_line "vram=0MB"
  assert_numerics_null
}

@test "amd without power1_average: falls back to power1_input" {
  set_lsmod amdgpu
  amd_egpu
  record_egpu_pci
  mkdir -p "$(amd_egpu_dev)/hwmon/hwmon3"
  echo 22000000 > "$(amd_egpu_dev)/hwmon/hwmon3/power1_input"
  run_script get-gpu-stats "$DATA_DIR"
  run json_fields
  assert_line "power=22W"
  assert_line "power_w=22.0"
}

@test "amd: power_w keeps one decimal" {
  set_lsmod amdgpu
  amd_egpu
  record_egpu_pci
  mkdir -p "$(amd_egpu_dev)/hwmon/hwmon3"
  echo 142750000 > "$(amd_egpu_dev)/hwmon/hwmon3/power1_average"
  run_script get-gpu-stats "$DATA_DIR"
  run json_fields
  assert_success
  assert_line "power_w=142.7"
  assert_line "power=142W"
}

@test "none: vendor none, valid JSON" {
  set_lsmod none
  run_script get-gpu-stats "$DATA_DIR"
  assert_success
  run json_fields
  assert_success
  assert_output "vendor=none"
}
