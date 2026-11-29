"""
_uninstall removes the Game Mode GPU pin through bin/remove-gaming-pin; _unload (which also runs on
every plugin reload, while the XG Mobile may be enabled) never does. The NVIDIA uninstaller is never
part of either.
"""
import os
import shutil
import subprocess

from xgm_helpers import REPO


def crash_log(xgm):
  path = xgm.mod.PYTHONERROR_LOG
  return open(path).read() if os.path.exists(path) else ""


def calls(xgm):
  path = xgm.tmp / "calls"
  return path.read_text().splitlines() if path.exists() else []


def record(xgm, name, extra=""):
  xgm.stub(name, f'echo "{name} $*" >> "{xgm.tmp / "calls"}"\n{extra}')


def test_uninstall_runs_remove_gaming_pin_with_the_log_dir(xgm):
  record(xgm, "remove-gaming-pin")
  record(xgm, "uninstall.sh")
  xgm.run(xgm.plugin._uninstall())
  assert calls(xgm) == [f"remove-gaming-pin {xgm.mod.LOG_DIR}"]
  assert crash_log(xgm) == ""


def test_unload_leaves_the_pin_alone(xgm):
  record(xgm, "remove-gaming-pin")
  record(xgm, "uninstall.sh")
  xgm.run(xgm.plugin._unload())
  assert calls(xgm) == []


def test_uninstall_failure_is_logged_not_raised(xgm):
  record(xgm, "remove-gaming-pin", "exit 3")
  xgm.run(xgm.plugin._uninstall())
  assert "remove-gaming-pin failed (exit code 3)" in crash_log(xgm)


def test_uninstall_with_the_script_missing_is_logged_not_raised(xgm):
  path = xgm.bin / "remove-gaming-pin"
  if path.exists():
    path.unlink()
  xgm.run(xgm.plugin._uninstall())
  assert "remove-gaming-pin is missing" in crash_log(xgm)


def test_uninstall_hang_is_stopped(xgm, monkeypatch):
  monkeypatch.setattr(xgm.mod, "REMOVE_GAMING_PIN_TIMEOUT", 0.2)
  xgm.stub("remove-gaming-pin", "exec sleep 30")
  xgm.run(xgm.plugin._uninstall())
  assert "didn't finish within 0.2s and was stopped" in crash_log(xgm)


def test_real_script_removes_only_the_plugins_pin(xgm, tmp_path):
  """The shipped script, run as _uninstall runs it, against a fake root (XGM_ROOT)."""
  root = tmp_path / "root"
  dropins = root / "etc/systemd/user/gamescope-session.service.d"
  dropins.mkdir(parents=True)
  pin = dropins / "90-xgmobile-manager-vulkan.conf"
  pin.write_text('# Managed by XG Mobile Manager: Gaming Mode GPU pin\n[Service]\nEnvironment="MESA_VK_DEVICE_SELECT=1002:73df!"\n')
  other = dropins / "50-user.conf"
  other.write_text("[Service]\nEnvironment=FOO=1\n")
  # No passwd entry for a test user and no Steam: the reload is skipped, never run against the host.
  (root / "etc/passwd").write_text("root:x:0:0::/root:/bin/bash\n")
  bindir = xgm.bin
  for name in ("remove-gaming-pin", "xgm-common.sh"):
    shutil.copy(REPO / "bin" / name, bindir / name)
  shims = tmp_path / "shims"
  shims.mkdir()
  for name in ("ps", "systemctl", "id"):
    (shims / name).write_text("#!/bin/sh\nexit 1\n")
    (shims / name).chmod(0o755)
  env = {"PATH": f"{shims}:/usr/bin:/bin", "XGM_ROOT": str(root)}
  logdir = tmp_path / "logs"
  res = subprocess.run(["bash", str(bindir / "remove-gaming-pin"), str(logdir)], env=env,
                       capture_output=True, text=True, timeout=30)
  assert res.returncode == 0, res.stdout + res.stderr
  assert not pin.exists()
  assert other.read_text() == "[Service]\nEnvironment=FOO=1\n"
  assert "Gaming Mode GPU pin removed" in (logdir / "remove_gaming_pin.log").read_text()
