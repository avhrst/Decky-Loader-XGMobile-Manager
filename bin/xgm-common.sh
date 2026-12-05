#!/bin/bash
# Shared helpers for the bin/ scripts. Source it, don't run it, and fail fast (exit 9, catalogued
# in main.py) before touching anything if it's missing:
#   . "$(dirname "$(readlink -f "$0")")/xgm-common.sh" || { echo "ERROR: ..."; exit 9; }
# Only defines functions and constants; sourcing it has no side effects.
ROOT="${XGM_ROOT:-}"

# The display-manager unit: sddm on SteamOS/Bazzite, plasmalogin on CachyOS Handheld.
# Resolved from the display-manager.service alias, but only known units are accepted, and only if
# the alias target exists. Anything else falls back to sddm.service (the pre-alias behavior) with
# a warning on stderr. Other display managers (gdm, lightdm, greetd) stay on the fallback until a
# community tester has verified enable/eject with them; then add them to the case below.
xgm_dm_service() {
  local alias="$ROOT/etc/systemd/system/display-manager.service" target unit
  if [ ! -L "$alias" ] && [ ! -e "$alias" ]; then
    echo "sddm.service"
    return 0
  fi
  target=$(readlink -f "$alias" 2>/dev/null)
  unit=$(basename "$target" 2>/dev/null)
  case "$unit" in
    sddm.service|plasmalogin.service)
      if [ -e "$target" ]; then
        echo "$unit"
        return 0
      fi
      ;;
  esac
  echo "WARNING: unrecognized display manager '$unit', using sddm.service" >&2
  echo "sddm.service"
}

# steamos-readonly only exists on SteamOS; elsewhere these do nothing.
xgm_ro_disable() {
  if command -v steamos-readonly >/dev/null 2>&1; then
    steamos-readonly disable
  fi
}

xgm_ro_enable() {
  if command -v steamos-readonly >/dev/null 2>&1; then
    steamos-readonly enable
  fi
}

# The user whose session the plugin configures: the owner of the Steam process; when Steam isn't
# running (e.g. at boot), the first regular user (uid 1000-65533) with a home dir; else "deck".
xgm_primary_user() {
  local user candidate
  user=$(ps -o user= -C steam | head -n 1 | xargs)
  if [ -z "$user" ]; then
    for candidate in $(awk -F: '$3 >= 1000 && $3 < 65534 { print $1 }' "$ROOT/etc/passwd" 2>/dev/null); do
      if [ -d "$ROOT/home/$candidate" ]; then
        user="$candidate"
        break
      fi
    done
  fi
  echo "${user:-deck}"
}

# The plugin's log folder: the activity/ subfolder of the one Decky uses for
# DECKY_PLUGIN_LOG_DIR, <homebrew>/logs/<plugin folder name>/activity (Decky deletes all but the
# newest 4 *.log files at its top level on every plugin load). Resolved from this file's location
# (<homebrew>/plugins/<plugin>/bin), for callers that don't get a log dir (egpu-sync at boot).
xgm_log_dir() {
  local plugin
  plugin=$(readlink -m "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/..")
  readlink -m "$plugin/../../logs/$(basename "$plugin")/activity"
}

# The host OS, with the same rules as main.py get_os_type: steamos | cachyos | bazzite |
# bazzite-nvidia | unsupported. For callers that don't get the OS as an argument (egpu-sync at boot).
xgm_os_type() {
  local data
  data=$(tr '[:upper:]' '[:lower:]' < "$ROOT/etc/os-release" 2>/dev/null) || { echo "unsupported"; return 0; }
  case "$data" in
    *bazzite*)
      if [[ "$data" == *nvidia* ]]; then echo "bazzite-nvidia"; else echo "bazzite"; fi ;;
    *cachyos*) echo "cachyos" ;;
    *steamos*) echo "steamos" ;;
    *) echo "unsupported" ;;
  esac
}

# Every variable egpu-enable injects on SteamOS/CachyOS (/etc/environment and systemctl
# set-environment). Keep in sync with egpu-enable.
XGM_ENV_VARS=(MESA_VK_DEVICE_SELECT VK_ICD_FILENAMES WLR_DRM_DEVICES VK_LOADER_LAYERS_DISABLE GAMESCOPE_DISABLE_VK_KHR_PRESENT_WAIT)

# xgm_egpu_env_names: reads `systemctl show-environment` output on stdin and prints the names of
# the eGPU variables in it: XGM_ENV_VARS and KWIN_DRM_DEVICES (from the xgmobile-*-kwin.sh Plasma
# env files, which Plasma imports into the user manager) whatever their value; GBM_BACKEND and
# __GLX_VENDOR_LIBRARY_NAME only with the values those files set, since other setups use them too.
xgm_egpu_env_names() {
  local line name value
  while IFS= read -r line; do
    name="${line%%=*}"
    value="${line#*=}"
    # show-environment shell-quotes values with special characters.
    value="${value#\$}"
    case "$value" in
      \"*\"|\'*\') value="${value:1:${#value}-2}" ;;
    esac
    case "$name" in
      KWIN_DRM_DEVICES) ;;
      GBM_BACKEND) [ "$value" = "nvidia-drm" ] || continue ;;
      __GLX_VENDOR_LIBRARY_NAME) [ "$value" = "nvidia" ] || continue ;;
      *) [[ " ${XGM_ENV_VARS[*]} " == *" $name "* ]] || continue ;;
    esac
    echo "$name"
  done
}

# _xgm_user_systemctl <user> <uid> <systemctl args...>: runs `systemctl --user` against that user's
# manager as the user. setpriv, not sudo/runuser: their PAM stacks can open a logind session, which
# would keep a stopping user manager alive. Without setpriv, falls back to the sudo form used
# before (_xgm_check_setpriv logs that). Killed after 2 s, so a hung manager can't block the caller.
_xgm_user_systemctl() {
  local user="$1" uid="$2" gid
  shift 2
  if command -v setpriv >/dev/null 2>&1; then
    gid=$(id -g "$user" 2>/dev/null)
    timeout -s KILL 2 setpriv --reuid="$uid" --regid="${gid:-$uid}" --init-groups \
      env XDG_RUNTIME_DIR="$ROOT/run/user/$uid" systemctl --user "$@"
  else
    # The inner timeout also bounds systemctl if the outer one only kills sudo.
    timeout -s KILL 2 sudo -u "$user" XDG_RUNTIME_DIR=/run/user/$uid timeout -s KILL 2 systemctl --user "$@"
  fi
}

# _xgm_check_setpriv: logs, once per run, that setpriv is missing (_xgm_user_systemctl then uses
# sudo). Call it outside $(...), where the log line would be captured instead.
_xgm_check_setpriv() {
  command -v setpriv >/dev/null 2>&1 && return 0
  [ -n "${_XGM_SETPRIV_LOGGED:-}" ] && return 0
  echo "setpriv not found; using sudo -u"
  _XGM_SETPRIV_LOGGED=1
}

# _xgm_manager <system|user> <user> <uid> <systemctl args...>: runs systemctl against the system
# manager, or against that user's manager as the user.
_xgm_manager() {
  local scope="$1" user="$2" uid="$3"
  shift 3
  if [ "$scope" = "system" ]; then
    systemctl "$@"
  else
    _xgm_user_systemctl "$user" "$uid" "$@"
  fi
}

# _xgm_manager_egpu_vars <system|user> <user> <uid>: the eGPU variables in that manager as
# "<names>", "none", or "unknown (...)" if its environment can't be read.
_xgm_manager_egpu_vars() {
  local out names
  if ! out=$(_xgm_manager "$@" show-environment 2>&1); then
    echo "unknown (couldn't read it: $(head -n 1 <<< "$out"))"
    return 0
  fi
  names=$(xgm_egpu_env_names <<< "$out" | xargs)
  echo "${names:-none}"
}

# _xgm_clean_manager <system|user> <user> <uid>: logs the eGPU variables in that manager, unsets
# them, and logs what's left. The variables that are always ours are unset even when the
# environment can't be read; GBM_BACKEND and __GLX_VENDOR_LIBRARY_NAME only when seen with our values.
_xgm_clean_manager() {
  local found var
  found=$(_xgm_manager_egpu_vars "$@")
  echo "eGPU variables found in $1 manager: $found"
  for var in "${XGM_ENV_VARS[@]}" KWIN_DRM_DEVICES; do
    if [[ "$found" == unknown* ]]; then
      # The manager doesn't answer; the line above already says so, once.
      _xgm_manager "$@" unset-environment "$var" 2>/dev/null
    else
      _xgm_manager "$@" unset-environment "$var"
    fi
  done
  for var in GBM_BACKEND __GLX_VENDOR_LIBRARY_NAME; do
    [[ " $found " == *" $var "* ]] && _xgm_manager "$@" unset-environment "$var"
  done
  echo "eGPU variables left in $1 manager: $(_xgm_manager_egpu_vars "$@")"
}

# _xgm_cs <seconds>: seconds (0.25) as whole centiseconds, at least 1. _xgm_secs <cs>: back as "0.25".
_xgm_cs() { awk -v s="$1" 'BEGIN { c = int(s * 100 + 0.5); print (c < 1 ? 1 : c) }'; }
_xgm_secs() { printf '%d.%02d' $(($1 / 100)) $(($1 % 100)); }

# _xgm_now: the wall clock in seconds with a fraction ($EPOCHREALTIME, else date). The waits use
# it, not poll counts: a single check can take seconds when the user manager is hung. Tests point
# XGM_FAKE_CLOCK at a file that the sleep shim advances.
_xgm_now() {
  if [ -n "${XGM_FAKE_CLOCK:-}" ] && [ -f "$XGM_FAKE_CLOCK" ]; then
    cat "$XGM_FAKE_CLOCK"
  elif [ -n "${EPOCHREALTIME:-}" ]; then
    echo "${EPOCHREALTIME/,/.}"
  else
    date +%s.%N
  fi
}

# _xgm_now_cs: _xgm_now in whole centiseconds.
_xgm_now_cs() {
  local t frac
  t=$(_xgm_now)
  frac=00
  if [[ "$t" == *.* ]]; then
    frac="${t#*.}00"
    t="${t%%.*}"
  fi
  echo $((10#${t:-0} * 100 + 10#${frac:0:2}))
}

# _xgm_since <cs>: centiseconds from <cs> (an _xgm_now_cs value) to now, never negative.
_xgm_since() {
  local d=$(($(_xgm_now_cs) - $1))
  echo $((d < 0 ? 0 : d))
}

# _xgm_new_user_session <user> <known ids>: prints the ID of a login session of that user with
# Class=user and State active or online that isn't in <known ids> (space-separated; empty: any
# counts). The user manager's own session (Class=manager), greeter and lock-screen sessions, and
# sessions still listed as closing don't count. Fails if there's none.
_xgm_new_user_session() {
  local user="$1" known=" $2 " id props
  for id in $(loginctl list-sessions --no-legend 2>/dev/null | awk -v u="$user" '$3 == u { print $1 }'); do
    [ -n "${known// }" ] && [[ "$known" == *" $id "* ]] && continue
    props=$(loginctl show-session "$id" -p Class -p State 2>/dev/null)
    grep -qx "Class=user" <<< "$props" || continue
    grep -qxE "State=(active|online)" <<< "$props" || continue
    echo "$id"
    return 0
  done
  return 1
}

# _xgm_manager_state <uid>: user@<uid>.service's ActiveState and InvocationID, as "<state> <id>".
_xgm_manager_state() {
  systemctl show -p ActiveState -p InvocationID "user@$1.service" 2>/dev/null \
    | awk -F= '$1 == "ActiveState" { s = $2 } $1 == "InvocationID" { i = $2 } END { print s, i }'
}

# _xgm_still_stopping <uid> <invocation id> <what>: succeeds if the user manager that was seen
# stopping (that invocation) is still the one there and still deactivating. Otherwise logs that
# <what> won't be killed: a new user manager must never be.
# The few-ms window between this check and the kill can't be closed from shell: systemctl kill has
# no invocation-conditional form, the cgroup path is reused by the next user@<uid>, and there's no
# pidfd; killing only MainPID would leave the stuck fusermount3 child behind.
_xgm_still_stopping() {
  local state id
  read -r state id < <(_xgm_manager_state "$1")
  [ "$state" = "deactivating" ] && [ "$id" = "$2" ] && return 0
  echo "old user manager gone; not killing $3"
  return 1
}

# _xgm_end_stuck_units <user> <uid> <invocation id>: unmounts the document portal's FUSE mount (a
# fusermount3 child of xdg-document-portal kept the old manager stopping for 90 s) and kills every
# unit the stopping user manager still has in "deactivating". Rechecks before each action that
# it's still that manager; stops (and fails) as soon as it isn't.
_xgm_end_stuck_units() {
  local user="$1" uid="$2" id="$3" doc="$ROOT/run/user/$2/doc" unit
  if findmnt -n "$doc" >/dev/null 2>&1; then
    _xgm_still_stopping "$uid" "$id" "$doc" || return 1
    timeout -s KILL 2 fusermount3 -uz "$doc"
  fi
  for unit in $(_xgm_user_systemctl "$user" "$uid" list-units --state=deactivating --no-legend --plain 2>/dev/null | awk '{ print $1 }'); do
    _xgm_still_stopping "$uid" "$id" "$unit" || return 1
    if _xgm_user_systemctl "$user" "$uid" kill -s KILL -- "$unit"; then
      echo "killed stuck unit: $unit"
    else
      echo "couldn't kill stuck unit: $unit"
    fi
  done
}

# _xgm_clock_read [slept cs]: sets now for xgm_wait_for_user_session and
# xgm_restart_dirty_user_manager, whose locals it shares (bash's dynamic scope): start, last,
# deact_since and step1_at. If the clock shows less time since the last reading than certainly
# passed (the poll just slept; NTP stepped the clock back), those reference times move back by
# the difference, so the time already waited still counts.
_xgm_clock_read() {
  local d
  now=$(_xgm_now_cs)
  d=$((last + ${1:-0} - now))
  if [ "$d" -gt 0 ]; then
    start=$((start - d))
    [ "$deact_since" -ge 0 ] && deact_since=$((deact_since - d))
    [ "$step1_at" -ge 0 ] && step1_at=$((step1_at - d))
  fi
  last=$now
}

# _xgm_end_hung_manager <user> <uid> <state> <invocation id>: one step of the hung-manager
# escalation, for the user manager state just read. If that manager (its InvocationID) has been
# stopping for XGM_HUNG_AFTER s, its stuck units are killed; if it's still stopping XGM_HUNG_AFTER s
# later, the manager itself. Both recheck that it's still that manager first. Another manager (or
# none) gets a fresh XGM_HUNG_AFTER. Shares the caller's locals (bash's dynamic scope): now,
# hung_cs, deact_since, step1_at, step2 and hung_id (and _xgm_clock_read's).
_xgm_end_hung_manager() {
  local user="$1" uid="$2" state="$3" id="$4"
  if [ "$id" != "$hung_id" ]; then
    # Another manager (or none): it gets its own XGM_HUNG_AFTER.
    deact_since=-1 step1_at=-1 step2=0 hung_id=""
  fi
  if [ "$state" = "deactivating" ]; then
    # Measured from the first time it was seen stopping, and from the end of step 1.
    if [ "$deact_since" -lt 0 ]; then
      deact_since=$now
      hung_id="$id"
    fi
    if [ "$step1_at" -lt 0 ] && [ $((now - deact_since)) -ge "$hung_cs" ]; then
      echo "old user manager still stopping after $(_xgm_secs $((now - deact_since)))s; ending its stuck units"
      _xgm_end_stuck_units "$user" "$uid" "$hung_id"
      _xgm_clock_read
      step1_at=$now
    elif [ "$step1_at" -ge 0 ] && [ "$step2" -eq 0 ] && [ $((now - step1_at)) -ge "$hung_cs" ]; then
      step2=1
      if _xgm_still_stopping "$uid" "$hung_id" "user@$uid.service"; then
        echo "old user manager still stopping; killing it"
        systemctl kill -s KILL "user@$uid.service"
      fi
    fi
  else
    deact_since=-1
  fi
}

# xgm_wait_for_user_session <user> [known session ids]: waits until the user's new graphical
# session is usable, so that a Plasma session that imports its environment into the user manager
# has done it before the cleanup, and steamos-session-select finds a user bus. Ready means all of:
#   1. a new login session (see _xgm_new_user_session; <known ids> are the ones from before eject)
#   2. user@<uid>.service active
#   3. the user bus socket exists
#   4. graphical-session.target active in the user manager
#   5. no jobs queued in the user manager
# Checks every XGM_WAIT_POLL s (0.25) for up to XGM_WAIT_CAP s (60) of wall-clock time (_xgm_now).
# A missing runtime dir or a manager that doesn't answer only means "not yet": the eject stopped
# the display manager, and logind removes the old user manager seconds later. If the old manager
# is stuck stopping for XGM_HUNG_AFTER s (5), its stuck units are killed; if it's still stopping
# XGM_HUNG_AFTER s later, the manager itself. Only that manager (its InvocationID): a new one gets a
# fresh XGM_HUNG_AFTER. Logs how long it took, or what was still missing.
# Always returns 0: the caller cleans anyway.
xgm_wait_for_user_session() {
  local user="$1" known="${2:-}" uid poll poll_cs cap cap_cs hung_cs start now last slept=0
  local deact_since=-1 step1_at=-1 step2=0 state id hung_id="" session target jobs missing
  uid=$(id -u "$user" 2>/dev/null)
  [ -n "$uid" ] || return 0
  _xgm_check_setpriv
  poll="${XGM_WAIT_POLL:-0.25}"
  cap="${XGM_WAIT_CAP:-60}"
  poll_cs=$(_xgm_cs "$poll")
  cap_cs=$(_xgm_cs "$cap")
  hung_cs=$(_xgm_cs "${XGM_HUNG_AFTER:-5}")
  start=$(_xgm_now_cs)
  last=$start
  while :; do
    read -r state id < <(_xgm_manager_state "$uid")
    _xgm_clock_read "$slept"
    slept=0
    _xgm_end_hung_manager "$user" "$uid" "$state" "$id"

    if ! session=$(_xgm_new_user_session "$user" "$known"); then
      missing="no new user session for $user"
    elif [ "$state" != "active" ]; then
      missing="user@$uid.service is ${state:-unknown}"
    elif [ ! -e "$ROOT/run/user/$uid/bus" ]; then
      missing="no $ROOT/run/user/$uid/bus"
    elif ! target=$(_xgm_user_systemctl "$user" "$uid" is-active graphical-session.target 2>/dev/null); then
      missing="graphical-session.target is ${target:-not answering}"
    elif ! jobs=$(_xgm_user_systemctl "$user" "$uid" list-jobs --no-legend 2>/dev/null) || [ -n "$jobs" ]; then
      missing="the user manager has jobs queued"
    else
      _xgm_clock_read
      echo "user session ready after $(_xgm_secs $((now - start)))s (session $session)"
      return 0
    fi
    _xgm_clock_read
    if [ $((now - start)) -ge "$cap_cs" ]; then
      echo "user session not ready after ${cap}s ($missing), continuing anyway"
      return 0
    fi
    sleep "$poll"
    slept=$poll_cs
  done
}

# xgm_restart_dirty_user_manager <user>: stops that user's systemd manager if it still holds eGPU
# variables after the cleanup. A manager that started while /etc/environment had them (a boot with
# the eGPU active) keeps them in its initial environment, which unset-environment and daemon-reload
# can't remove; if the display manager starts again within logind's UserStopDelay (10 s), or
# another login (SSH) is open, that manager survives the eject and the next Game Mode session
# inherits them. Stopped with --no-block and not started again: logind starts a fresh one, from
# the clean /etc/environment, at the next login. SSH shells live in their session scopes, not in
# user@<uid>.service, so they survive. A manager that isn't active, or is clean, is left alone; one
# whose environment can't be read is stopped, since it can't be proven clean.
# Waits until that manager (its InvocationID) is gone, for up to XGM_RESTART_CAP s (15) of wall-clock
# time, checking every XGM_WAIT_POLL s (0.25), with the same hung-manager escalation as
# xgm_wait_for_user_session. Always returns 0: the eject must go on to start the display manager.
xgm_restart_dirty_user_manager() {
  local user="$1" uid vars old_id poll poll_cs cap cap_cs hung_cs start now last slept=0
  local deact_since=-1 step1_at=-1 step2=0 state id hung_id=""
  uid=$(id -u "$user" 2>/dev/null)
  [ -n "$uid" ] || return 0
  read -r state old_id < <(_xgm_manager_state "$uid")
  [ "$state" = "active" ] || return 0
  _xgm_check_setpriv
  vars=$(_xgm_manager_egpu_vars user "$user" "$uid")
  [ "$vars" = "none" ] && return 0
  if [[ "$vars" == unknown* ]]; then
    echo "the user manager's environment can't be read ${vars#unknown }; restarting it so the next login starts clean"
  else
    echo "eGPU variables can't be removed from the running user manager (it started with them): $vars; restarting it so the next login starts clean"
  fi
  systemctl stop --no-block "user@$uid.service"
  poll="${XGM_WAIT_POLL:-0.25}"
  cap="${XGM_RESTART_CAP:-15}"
  poll_cs=$(_xgm_cs "$poll")
  cap_cs=$(_xgm_cs "$cap")
  hung_cs=$(_xgm_cs "${XGM_HUNG_AFTER:-5}")
  start=$(_xgm_now_cs)
  last=$start
  while :; do
    read -r state id < <(_xgm_manager_state "$uid")
    _xgm_clock_read "$slept"
    slept=0
    if [ "$id" != "$old_id" ] || [ "$state" = "inactive" ] || [ "$state" = "failed" ]; then
      echo "old user manager stopped after $(_xgm_secs $((now - start)))s"
      return 0
    fi
    _xgm_end_hung_manager "$user" "$uid" "$state" "$id"
    _xgm_clock_read
    if [ $((now - start)) -ge "$cap_cs" ]; then
      echo "user manager still running after ${cap}s; continuing (a reboot clears the eGPU variables)"
      return 0
    fi
    sleep "$poll"
    slept=$poll_cs
  done
}

# xgm_clean_session_env <user>: unsets the eGPU variables in the system manager and in that user's
# manager (no files), logging what each held before and after. A user manager that isn't running
# (no runtime dir: no session yet, or the display manager is stopped) or is stopping is logged, not
# skipped silently.
xgm_clean_session_env() {
  local user="$1" uid
  _xgm_clean_manager system "" ""
  uid=$(id -u "$user" 2>/dev/null)
  if [ -z "$uid" ]; then
    echo "eGPU variables left in user manager: not checked (no user '$user')"
  elif [ ! -d "$ROOT/run/user/$uid" ]; then
    echo "eGPU variables left in user manager: not checked (the user manager for $user isn't running: no $ROOT/run/user/$uid)"
  elif [ "$(systemctl show -p ActiveState --value "user@$uid.service" 2>/dev/null)" = "deactivating" ]; then
    echo "eGPU variables left in user manager: not checked (the user manager for $user is stopping; its environment won't carry over)"
  else
    _xgm_check_setpriv
    _xgm_clean_manager user "$user" "$uid"
  fi
}

# Undoes everything egpu-enable injects on SteamOS/CachyOS: the variables in /etc/environment,
# the system and user systemd managers (xgm_clean_session_env), the Plasma env files and
# nvidia-egpu.conf.
xgm_sanitize_environment() {
  local user="$1" var left
  echo "Sanitizing the eGPU environment..."
  for var in "${XGM_ENV_VARS[@]}"; do
    sed -i "/^$var=/d" "$ROOT/etc/environment"
  done
  left=$(for var in "${XGM_ENV_VARS[@]}"; do grep -q "^$var=" "$ROOT/etc/environment" 2>/dev/null && echo "$var"; done | xargs)
  echo "eGPU variables left in /etc/environment: ${left:-none}"
  xgm_clean_session_env "$user"
  rm -f "$ROOT/home/$user/.config/plasma-workspace/env/xgmobile-kwin.sh"
  rm -f "$ROOT/home/$user/.config/plasma-workspace/env/xgmobile-nvidia-kwin.sh"
  rm -f "$ROOT/etc/modprobe.d/nvidia-egpu.conf"
}

# xgm_write_egpu_enable <0|1> <path>: switches the eGPU off/on through asus-nb-wmi's egpu_enable.
# The write often fails with "Input/output error" even when the switch works, so the shell's
# error is dropped and one friendly line logged instead; the caller's bus check decides success.
xgm_write_egpu_enable() {
  { echo "$1" > "$2"; } 2>/dev/null && return 0
  if [ "$1" = "1" ]; then
    echo "asus-nb-wmi reported an error switching the eGPU on (usually harmless); checking for the eGPU..."
  else
    echo "asus-nb-wmi reported an error switching the eGPU off (usually harmless); checking that the eGPU dropped..."
  fi
  return 0
}

# xgm_flush_log <file>: writes the log to disk now. A black screen during a switch often ends in a
# forced power-off, which otherwise loses the last lines (the ones that say where it stopped).
# sync with a file argument needs coreutils 8.24+; else everything is synced.
xgm_flush_log() {
  sync -- "$1" 2>/dev/null || sync 2>/dev/null || true
}

# xgm_set_env_line <file> <VAR> <value>: leaves exactly one VAR=value line in an environment file
# (/etc/environment), where the first VAR= line was, or appended if there was none. Other VAR=
# lines (duplicates, stale values from an earlier boot) are removed; other lines are untouched. The
# file is rewritten in place, so its owner and mode stay. Fails if the file can't be read.
xgm_set_env_line() {
  local file="$1" var="$2" value="$3" new
  new=$(awk -v v="$var" -v line="$var=$value" '
    index($0, v "=") == 1 { if (!done) { print line; done = 1 }; next }
    { print }
    END { if (!done) print line }' "$file" 2>/dev/null) || return 1
  printf '%s\n' "$new" > "$file"
}

# xgm_egpu_pci_paths <data_dir> [strict]: the eGPU's PCI device dir(s) in sysfs, one per line,
# resolved in this order:
#   1. the PCI address egpu-enable recorded in <data_dir>/egpu_pci_address, if that device exists
#      and is a display controller (PCI class 0x03....)
#   2. the display controller(s) that aren't the boot VGA device (boot_vga != 1); read from the PCI
#      bus, not the DRM cards, so it works before a driver is bound (early boot)
#   3. nothing
# With "strict" (the boot safety net), a well-formed record is final: if its device is gone or
# isn't a display controller, the eGPU is absent and step 2 is skipped. On a Flow laptop step 2
# would find the internal dGPU instead.
# DRM card numbers change between boots; the PCI address of the XG Mobile slot doesn't.
xgm_egpu_pci_paths() {
  local addr dev
  addr=$(cat "$1/egpu_pci_address" 2>/dev/null)
  if [[ "$addr" =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]]; then
    if [[ "$(cat "$ROOT/sys/bus/pci/devices/$addr/class" 2>/dev/null)" == 0x03* ]]; then
      readlink -f "$ROOT/sys/bus/pci/devices/$addr"
      return 0
    fi
    [ "${2:-}" = "strict" ] && return 0
  fi
  for dev in $ROOT/sys/bus/pci/devices/*; do
    [[ "$(cat "$dev/class" 2>/dev/null)" == 0x03* ]] || continue
    [ "$(cat "$dev/boot_vga" 2>/dev/null)" = "1" ] && continue
    readlink -f "$dev"
  done
}

# xgm_drm_nodes <pci dir> [card|renderD]: the DRM node names (card0, renderD129...) that belong to
# that PCI device, matched through each sys/class/drm entry's device link. Never assumes numbers.
xgm_drm_nodes() {
  local entry name
  for entry in $ROOT/sys/class/drm/${2:-}*; do
    name=$(basename "$entry")
    [[ "$name" =~ ^(card|renderD)[0-9]+$ ]] || continue
    [ "$(readlink -f "$entry/device" 2>/dev/null)" = "$1" ] && echo "$name"
  done
}

# xgm_fb_nodes <pci dir>: the framebuffer devices (fb0, fb1...) that belong to that PCI device,
# matched through each sys/class/graphics entry's device link.
xgm_fb_nodes() {
  local entry name target
  for entry in $ROOT/sys/class/graphics/fb*; do
    name=$(basename "$entry")
    [[ "$name" =~ ^fb[0-9]+$ ]] || continue
    target=$(readlink -f "$entry/device" 2>/dev/null)
    if [ -n "$target" ] && { [ "$target" = "$1" ] || [[ "$target" == "$1"/* ]]; }; then
      echo "$name"
    fi
  done
}

# --- Gaming Mode GPU pin (SteamOS, AMD XG Mobile) ---
# On the Ally both GPUs are AMD, and gamescope picks the first Vulkan device: the session stays on
# the internal screen. A drop-in for the user unit gamescope-session.service sets
# MESA_VK_DEVICE_SELECT=<vendor:device>! (the "!" makes Mesa expose only that GPU) for Game Mode
# only; Desktop Mode doesn't read it. It lives in /etc/systemd/user so it applies whichever user
# logs in and needs no file in a home dir. Only the file with this name and marker is ever written
# or removed: other drop-ins (Valve's, the user's) are left alone.
XGM_VK_PIN_MARKER="# Managed by XG Mobile Manager: Gaming Mode GPU pin"
XGM_VK_PIN_CHANGED=0

xgm_vk_pin_path() { echo "$ROOT/etc/systemd/user/gamescope-session.service.d/90-xgmobile-manager-vulkan.conf"; }

# xgm_vk_pin_is_ours <file>: succeeds if XG Mobile Manager wrote that file (it has the marker).
xgm_vk_pin_is_ours() { grep -qxF "$XGM_VK_PIN_MARKER" "$1" 2>/dev/null; }

# xgm_pci_vk_id <pci dir>: the device's Vulkan selector, "<vendor>:<device>" in lowercase hex
# without 0x (1002:73df), from its sysfs vendor and device files. Fails if either is missing or
# isn't a 16-bit hex ID.
xgm_pci_vk_id() {
  local vendor device
  vendor=$(tr '[:upper:]' '[:lower:]' < "$1/vendor" 2>/dev/null) || return 1
  device=$(tr '[:upper:]' '[:lower:]' < "$1/device" 2>/dev/null) || return 1
  [[ "$vendor" =~ ^0x[0-9a-f]{4}$ && "$device" =~ ^0x[0-9a-f]{4}$ ]] || return 1
  echo "${vendor#0x}:${device#0x}"
}

# xgm_amd_egpu_check <pci dir>: succeeds, with XGM_EGPU_VK_ID set to its selector, if that device
# is an AMD external GPU: present, a display controller (class 0x03....: VGA or, like the XG
# Mobile 6850M XT, 0x038000), not the boot VGA device (the internal GPU), vendor 0x1002, with
# well-formed IDs. Otherwise fails with XGM_EGPU_VK_REASON set. Both GPUs on an Ally are AMD, so the
# vendor alone never identifies the eGPU.
xgm_amd_egpu_check() {
  local pci="$1" name class id
  XGM_EGPU_VK_ID="" XGM_EGPU_VK_REASON=""
  name=$(basename "${pci:-none}")
  if [ -z "$pci" ] || [ ! -d "$pci" ]; then
    XGM_EGPU_VK_REASON="no eGPU PCI device${pci:+ ($pci is gone)}"
    return 1
  fi
  class=$(cat "$pci/class" 2>/dev/null)
  if [[ "$class" != 0x03* ]]; then
    XGM_EGPU_VK_REASON="$name isn't a display controller (class ${class:-unreadable})"
    return 1
  fi
  if [ "$(cat "$pci/boot_vga" 2>/dev/null)" = "1" ]; then
    XGM_EGPU_VK_REASON="$name is the boot VGA device (the internal GPU)"
    return 1
  fi
  if ! id=$(xgm_pci_vk_id "$pci"); then
    XGM_EGPU_VK_REASON="$name has missing or malformed vendor/device IDs"
    return 1
  fi
  if [ "${id%%:*}" != "1002" ]; then
    XGM_EGPU_VK_REASON="$name isn't an AMD GPU (vendor ${id%%:*})"
    return 1
  fi
  XGM_EGPU_VK_ID="$id"
}

# xgm_vk_pin_remove: removes the pin (and any half-written temp file) if XG Mobile Manager wrote
# it; a file without the marker is left in place. Sets XGM_VK_PIN_CHANGED=1 if something went.
# Always returns 0. The built-in screen comes back either way (xgm_internal_panel_restore): unpinned,
# Game Mode may start on the built-in GPU, which needs it.
xgm_vk_pin_remove() {
  local file
  file=$(xgm_vk_pin_path)
  xgm_internal_panel_restore
  rm -f "$file".tmp.* 2>/dev/null
  [ -e "$file" ] || return 0
  if ! xgm_vk_pin_is_ours "$file"; then
    echo "WARNING: $file wasn't written by XG Mobile Manager; leaving it in place."
    return 0
  fi
  if rm -f "$file" 2>/dev/null && [ ! -e "$file" ]; then
    echo "Gaming Mode GPU pin removed ($file)."
    XGM_VK_PIN_CHANGED=1
  else
    echo "WARNING: couldn't remove the Gaming Mode GPU pin ($file)."
  fi
  # The drop-in dir goes too, but only if nothing else is in it.
  rmdir "$(dirname "$file")" 2>/dev/null
  return 0
}

# xgm_vk_pin_write <vendor:device> [pci address]: writes the pin, or leaves it if it already says
# the same (XGM_VK_PIN_CHANGED=1 only when the file changed). Written to a temp file and renamed,
# so a reader never sees half a file. On any failure the pin is removed instead, so Game Mode
# never starts pinned to a stale GPU, and it returns 1.
xgm_vk_pin_write() {
  local id="$1" addr="${2:-unknown}" file dir tmp content
  file=$(xgm_vk_pin_path)
  dir=$(dirname "$file")
  if ! [[ "$id" =~ ^[0-9a-f]{4}:[0-9a-f]{4}$ ]]; then
    echo "WARNING: not pinning Gaming Mode to a malformed GPU ID '$id'."
    xgm_vk_pin_remove
    return 1
  fi
  if [ -e "$file" ] && ! xgm_vk_pin_is_ours "$file"; then
    echo "WARNING: $file exists but wasn't written by XG Mobile Manager; not replacing it."
    return 1
  fi
  content=$(printf '%s\n' "$XGM_VK_PIN_MARKER" \
    "# Pins Game Mode (gamescope-session) to the XG Mobile ($addr). Removed by Eject, by the boot" \
    "# safety net when the XG Mobile isn't active, and when the plugin is uninstalled." \
    "[Service]" \
    "Environment=\"MESA_VK_DEVICE_SELECT=$id!\"")
  if [ "$(cat "$file" 2>/dev/null)" = "$content" ]; then
    echo "Gaming Mode GPU pin already set: MESA_VK_DEVICE_SELECT=$id! ($file)"
    return 0
  fi
  tmp="$file.tmp.$$"
  if mkdir -p "$dir" 2>/dev/null && { printf '%s\n' "$content" > "$tmp"; } 2>/dev/null \
    && chmod 644 "$tmp" 2>/dev/null && mv -f "$tmp" "$file" 2>/dev/null; then
    echo "Gaming Mode GPU pin set: MESA_VK_DEVICE_SELECT=$id! ($file)"
    XGM_VK_PIN_CHANGED=1
    return 0
  fi
  rm -f "$tmp" 2>/dev/null
  echo "WARNING: couldn't write the Gaming Mode GPU pin ($file)."
  xgm_vk_pin_remove
  return 1
}

# xgm_vk_pin_reload <user>: reloads that user's systemd manager, so a running one reads the
# changed drop-in before gamescope-session starts again. A manager that isn't running reads it
# when it starts (at boot, before any login); that's logged, not an error. Always returns 0.
xgm_vk_pin_reload() {
  local user="$1" uid
  uid=$(id -u "$user" 2>/dev/null)
  if [ -n "$uid" ] && [ "$(systemctl show -p ActiveState --value "user@$uid.service" 2>/dev/null)" = "active" ] \
    && [ -S "$ROOT/run/user/$uid/bus" ]; then
    _xgm_check_setpriv
    if _xgm_user_systemctl "$user" "$uid" daemon-reload; then
      echo "Reloaded the user manager for $user."
    else
      echo "WARNING: couldn't reload the user manager for $user; it reads the change when it starts again."
    fi
  else
    echo "The user manager for ${user:-the primary user} isn't running; it reads the change when it starts."
  fi
  return 0
}

# --- Built-in screen while Game Mode is pinned (SteamOS, AMD XG Mobile) ---
# Pinned, gamescope opens only the XG Mobile, so nothing takes over the GPU behind the built-in
# panel. The kernel console (fbcon on that GPU's framebuffer) keeps driving the panel, which stays
# lit beside the external display. Forcing its connector off ("off" in the connector's sysfs
# status) makes the kernel treat the panel as unplugged: the console lets go of it and it goes
# dark. The force is in memory only (a reboot clears it), survives sleep, and is put back to
# "detect" (the kernel default) whenever the pin is removed, before any session starts on the
# built-in GPU. Only built-in connector types are touched (eDP, LVDS, DSI); an external output never is.

# xgm_internal_panels: the built-in panel connector dirs in sysfs, one per line.
xgm_internal_panels() {
  local c
  for c in $ROOT/sys/class/drm/card*-eDP-* $ROOT/sys/class/drm/card*-LVDS-* $ROOT/sys/class/drm/card*-DSI-*; do
    [ -f "$c/status" ] && echo "$c"
  done
}

# xgm_internal_panel_off: forces every built-in panel that's connected off. Always returns 0.
xgm_internal_panel_off() {
  local c
  for c in $(xgm_internal_panels); do
    [ "$(cat "$c/status" 2>/dev/null)" = "connected" ] || continue
    if { echo off > "$c/status"; } 2>/dev/null; then
      echo "Built-in screen turned off while Game Mode runs on the XG Mobile ($(basename "$c"))."
    else
      echo "WARNING: couldn't turn off the built-in screen ($(basename "$c")); it may stay lit."
    fi
  done
  return 0
}

# xgm_internal_panel_restore: hands every built-in panel that reads disconnected back to the
# kernel's own detection, which finds it again. A panel that's already connected is left alone.
# Always returns 0.
xgm_internal_panel_restore() {
  local c
  for c in $(xgm_internal_panels); do
    [ "$(cat "$c/status" 2>/dev/null)" = "disconnected" ] || continue
    if { echo detect > "$c/status"; } 2>/dev/null; then
      echo "Built-in screen turned back on ($(basename "$c"))."
    else
      echo "WARNING: couldn't turn the built-in screen back on ($(basename "$c")); a reboot does."
    fi
  done
  return 0
}

# xgm_vk_unpin <user>: removes the pin, and reloads the user manager if it was there. The
# built-in screen comes back (xgm_vk_pin_remove).
xgm_vk_unpin() {
  XGM_VK_PIN_CHANGED=0
  xgm_vk_pin_remove
  [ "$XGM_VK_PIN_CHANGED" -eq 1 ] && xgm_vk_pin_reload "$1"
  return 0
}

# xgm_vk_pin_sync <pci dir> <user>: pins Game Mode to that device if it's an AMD eGPU
# (xgm_amd_egpu_check), else removes the pin with the reason logged, so Game Mode starts on the
# default GPU instead of a missing one. Reloads the user manager if the file changed. Returns 0 if
# Game Mode is pinned to the device, 1 if it isn't.
xgm_vk_pin_sync() {
  local pci="$1" user="$2" rc=0
  XGM_VK_PIN_CHANGED=0
  if xgm_amd_egpu_check "$pci"; then
    xgm_vk_pin_write "$XGM_EGPU_VK_ID" "$(basename "$pci")" || rc=1
  else
    echo "Gaming Mode GPU pin not applied: $XGM_EGPU_VK_REASON."
    xgm_vk_pin_remove
    rc=1
  fi
  [ "$XGM_VK_PIN_CHANGED" -eq 1 ] && xgm_vk_pin_reload "$user"
  # Pinned: the built-in screen goes dark. Not pinned: xgm_vk_pin_remove brought it back.
  [ "$rc" -eq 0 ] && xgm_internal_panel_off
  return "$rc"
}

# xgm_vk_pin_prune <user> <data dir>: keeps the pin only if the GPU it names is an AMD eGPU on the
# bus right now (xgm_egpu_pci_paths); otherwise removes it. Never writes a new one: for failure
# paths, which must not leave Game Mode pinned to a GPU that isn't there.
xgm_vk_pin_prune() {
  local user="$1" file id pci
  file=$(xgm_vk_pin_path)
  [ -e "$file" ] && xgm_vk_pin_is_ours "$file" || return 0
  id=$(sed -n 's/^Environment="MESA_VK_DEVICE_SELECT=\([0-9a-f]\{4\}:[0-9a-f]\{4\}\)!"$/\1/p' "$file" | head -n 1)
  if [ -n "$id" ]; then
    for pci in $(xgm_egpu_pci_paths "$2"); do
      if xgm_amd_egpu_check "$pci" && [ "$XGM_EGPU_VK_ID" = "$id" ]; then
        echo "Gaming Mode GPU pin kept: $id is still on the bus ($(basename "$pci"))."
        return 0
      fi
    done
  fi
  echo "The Gaming Mode GPU pin names a GPU that isn't active (${id:-unreadable}); removing it."
  xgm_vk_unpin "$user"
}
