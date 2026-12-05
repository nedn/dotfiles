#!/usr/bin/env bash
# Harden a Debian/Ubuntu Linux machine against silent hangs and capture crash diagnostics:
#   1. Auto-reboot on kernel panic, oops, soft/hard CPU lockup, and hung tasks (sysctl)
#   2. Hardware watchdog auto-detection (intel_oc_wdt -> iTCO_wdt -> mei_wdt) + systemd petting
#      with live countdown verification (detects BIOS-halted watchdogs)
#   3. Crash dumps (kdump-tools) and hardware/MCE error logging (rasdaemon)
#   4. Optional idle-freeze mitigations (--max-cstate, --disable-wifi-powersave)
#   5. Optional GRUB kernel pin/unpin (--pin-kernel / --unpin-kernel) & LVFS updates (--fwupd)
#
# Re-running is safe and idempotent.
#
# Usage:
#   sudo ./setup_linux_recovery.sh
#   sudo ./setup_linux_recovery.sh --max-cstate 1 --disable-wifi-powersave
#   sudo ./setup_linux_recovery.sh --watchdog-module intel_oc_wdt
#   sudo ./setup_linux_recovery.sh --pin-kernel 6.17.0-19-generic
#   sudo ./setup_linux_recovery.sh --unpin-kernel
#   sudo ./setup_linux_recovery.sh --fwupd
#   ./setup_linux_recovery.sh --verify
set -euo pipefail

WATCHDOG_MODULE="auto"
RUNTIME_WATCHDOG_SEC=60
REBOOT_WATCHDOG_SEC="2min"
MAX_CSTATE=""
WIFI_POWERSAVE=""
PIN_KERNEL=""
UNPIN_KERNEL=false
RUN_FWUPD=false
VERIFY_ONLY=false

GRUB_PIN_CFG="/etc/default/grub.d/99-pin-kernel.cfg"
GRUB_IDLE_CFG="/etc/default/grub.d/99-idle-mitigation.cfg"
NM_WIFI_PS_CFG="/etc/NetworkManager/conf.d/zz-wifi-powersave-off.conf"

usage() {
  cat <<'EOF'
Usage: setup_linux_recovery.sh [options]

Options:
  --watchdog-module <mod>    Watchdog kernel module to load: auto (default: tries
                             intel_oc_wdt, iTCO_wdt, mei_wdt), an explicit module
                             name, or "none" to disable
  --watchdog-timeout <sec>   Runtime watchdog timeout in seconds (default: 60;
                             auto-raised to driver min_timeout if higher)
  --max-cstate <N|off>       Cap CPU deep idle states via GRUB (intel_idle.max_cstate=N,
                             e.g. 1 or 2). Use "off" to remove the cap.
  --disable-wifi-powersave   Disable NetworkManager Wi-Fi power saving (wifi.powersave=2)
  --enable-wifi-powersave    Remove NetworkManager Wi-Fi power-save override
  --pin-kernel <ver>         Pin GRUB default to Ubuntu kernel <ver> (e.g. 6.17.0-19-generic)
  --unpin-kernel             Remove GRUB kernel pin (/etc/default/grub.d/99-pin-kernel.cfg)
  --fwupd                    Also run fwupdmgr refresh & update (recommended at physical console)
  --verify                   Print current recovery/watchdog/kdump/mitigation status (no changes)
  -h, --help                 Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --watchdog-module)
      [[ $# -ge 2 ]] || { echo "Missing value for --watchdog-module" >&2; exit 2; }
      WATCHDOG_MODULE="$2"
      shift 2
      ;;
    --watchdog-timeout)
      [[ $# -ge 2 && "$2" =~ ^[0-9]+$ && "$2" -ge 10 ]] || {
        echo "Invalid value for --watchdog-timeout (need integer >= 10)" >&2
        exit 2
      }
      RUNTIME_WATCHDOG_SEC="$2"
      shift 2
      ;;
    --max-cstate)
      [[ $# -ge 2 && ( "$2" == "off" || "$2" =~ ^[0-9]+$ ) ]] || {
        echo "Invalid value for --max-cstate (need non-negative integer or 'off')" >&2
        exit 2
      }
      MAX_CSTATE="$2"
      shift 2
      ;;
    --disable-wifi-powersave)
      WIFI_POWERSAVE="off"
      shift
      ;;
    --enable-wifi-powersave)
      WIFI_POWERSAVE="default"
      shift
      ;;
    --pin-kernel)
      [[ $# -ge 2 ]] || { echo "Missing value for --pin-kernel" >&2; exit 2; }
      PIN_KERNEL="$2"
      shift 2
      ;;
    --unpin-kernel)
      UNPIN_KERNEL=true
      shift
      ;;
    --fwupd)
      RUN_FWUPD=true
      shift
      ;;
    --verify)
      VERIFY_ONLY=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

# Check if /sys/class/watchdog/watchdog0/timeleft actually counts down between systemd pings.
# Returns: 0 = ticking or not exposed, 1 = halted (timeleft never decrements).
check_watchdog_countdown() {
  local wdir="/sys/class/watchdog/watchdog0"
  [[ -d "$wdir" ]] || return 0
  if [[ ! -r "$wdir/timeleft" ]]; then
    echo "timeleft: not exposed by driver $(cat "$wdir/identity" 2>/dev/null || echo unknown)"
    return 0
  fi

  local timeout t1 t2 p1 p2
  timeout="$(cat "$wdir/timeout" 2>/dev/null || echo 0)"
  p1="$(systemctl show -p WatchdogLastPingTimestamp --value 2>/dev/null || true)"
  t1="$(cat "$wdir/timeleft" 2>/dev/null || echo 0)"
  sleep 3
  p2="$(systemctl show -p WatchdogLastPingTimestamp --value 2>/dev/null || true)"
  t2="$(cat "$wdir/timeleft" 2>/dev/null || echo 0)"

  # If systemd pinged during our 3s window, take one fresh 3s sample.
  if [[ "$p1" != "$p2" ]]; then
    p1="$p2"
    t1="$t2"
    sleep 3
    p2="$(systemctl show -p WatchdogLastPingTimestamp --value 2>/dev/null || true)"
    t2="$(cat "$wdir/timeleft" 2>/dev/null || echo 0)"
  fi

  if [[ "$t1" =~ ^[0-9]+$ && "$t2" =~ ^[0-9]+$ && "$t2" -lt "$t1" ]]; then
    echo "timeleft check: OK (counted down ${t1}s -> ${t2}s over 3s)"
    return 0
  else
    echo "timeleft check: WARNING - stuck at ${t2}s (timeout=${timeout}s); hardware timer appears HALTED by BIOS!"
    return 1
  fi
}

verify_status() {
  echo "==> Kernel"
  uname -r
  if [[ -r "$GRUB_PIN_CFG" ]]; then
    echo "GRUB pin: $(cat "$GRUB_PIN_CFG")"
  else
    echo "GRUB pin: none"
  fi

  echo ""
  echo "==> Auto-reboot sysctls"
  grep -H . \
    /proc/sys/kernel/panic \
    /proc/sys/kernel/panic_on_oops \
    /proc/sys/kernel/softlockup_panic \
    /proc/sys/kernel/hardlockup_panic \
    /proc/sys/kernel/hung_task_panic 2>/dev/null || true

  echo ""
  echo "==> Hardware watchdog"
  ls -l /dev/watchdog* 2>/dev/null || echo "No /dev/watchdog* device present"
  if [[ -d /sys/class/watchdog/watchdog0 ]]; then
    for attr in identity state timeout min_timeout max_timeout bootstatus timeleft; do
      if [[ -r "/sys/class/watchdog/watchdog0/$attr" ]]; then
        echo "watchdog0.$attr=$(cat "/sys/class/watchdog/watchdog0/$attr")"
      fi
    done
  fi
  systemctl show -p WatchdogDevice -p RuntimeWatchdogUSec -p RebootWatchdogUSec -p WatchdogLastPingTimestamp
  if systemctl list-unit-files load-watchdog.service >/dev/null 2>&1; then
    echo "load-watchdog.service: enabled=$(systemctl is-enabled load-watchdog.service 2>/dev/null || echo no) active=$(systemctl is-active load-watchdog.service 2>/dev/null || echo inactive)"
  fi
  if [[ -d /sys/class/watchdog/watchdog0 && "$(cat /sys/class/watchdog/watchdog0/state 2>/dev/null || true)" == "active" ]]; then
    check_watchdog_countdown || true
  fi

  echo ""
  echo "==> Idle / power mitigations"
  echo "cmdline max_cstate: $(grep -o 'intel_idle\.max_cstate=[^ ]*' /proc/cmdline || echo 'not set in current boot')"
  if [[ -r "$GRUB_IDLE_CFG" ]]; then
    echo "GRUB idle cfg: $(cat "$GRUB_IDLE_CFG")"
  fi
  if [[ -d /sys/devices/system/cpu/cpu0/cpuidle ]]; then
    local states=""
    local d
    for d in /sys/devices/system/cpu/cpu0/cpuidle/state*; do
      [[ -r "$d/name" ]] || continue
      if [[ "$(cat "$d/disable" 2>/dev/null || echo 0)" == "0" ]]; then
        states="${states:+$states, }$(cat "$d/name")"
      fi
    done
    echo "active CPU C-states: ${states:-none}"
  fi
  if [[ -x /usr/sbin/NetworkManager ]]; then
    local nm_ps
    nm_ps="$(/usr/sbin/NetworkManager --print-config 2>/dev/null | grep -m1 'wifi\.powersave' || true)"
    echo "NetworkManager: ${nm_ps:-wifi.powersave not explicitly set} (2=disabled, 3=enabled)"
  fi

  echo ""
  echo "==> kdump-tools & rasdaemon"
  if command -v kdump-config >/dev/null 2>&1 || [[ -x /usr/sbin/kdump-config ]]; then
    /usr/sbin/kdump-config show 2>&1 | grep -E "USE_KDUMP|current state:|KDUMP_COREDIR" || true
  else
    echo "kdump-tools not installed"
  fi
  echo "crashkernel: $(grep -o 'crashkernel=[^ ]*' /proc/cmdline || echo 'not set in current boot (reboot required after install)')"
  echo "rasdaemon: $(systemctl is-active rasdaemon 2>/dev/null || echo inactive)"
  if [[ $EUID -eq 0 && -x /usr/sbin/ras-mc-ctl ]]; then
    /usr/sbin/ras-mc-ctl --errors 2>/dev/null | grep -v '^$' || true
  fi

  echo ""
  echo "==> BIOS"
  if [[ -r /sys/class/dmi/id/bios_version ]]; then
    echo "$(cat /sys/class/dmi/id/bios_version) ($(cat /sys/class/dmi/id/bios_date 2>/dev/null || echo unknown))"
  fi
}

if [[ "$VERIFY_ONLY" == true ]]; then
  verify_status
  exit 0
fi

if [[ "$(uname -s)" != "Linux" ]]; then
  echo "This script is for Linux only." >&2
  exit 1
fi

if [[ $EUID -ne 0 ]]; then
  echo "Please run as root: sudo $0 [options]" >&2
  exit 1
fi

if [[ -n "$PIN_KERNEL" && "$UNPIN_KERNEL" == true ]]; then
  echo "Cannot combine --pin-kernel and --unpin-kernel." >&2
  exit 2
fi

if [[ -n "$PIN_KERNEL" && ! -e "/boot/vmlinuz-${PIN_KERNEL}" ]]; then
  echo "Kernel /boot/vmlinuz-${PIN_KERNEL} not found. Installed kernels:" >&2
  ls -1 /boot/vmlinuz-* >&2 || true
  exit 1
fi

disarm_and_unload_watchdogs() {
  /usr/bin/busctl set-property org.freedesktop.systemd1 /org/freedesktop/systemd1 \
    org.freedesktop.systemd1.Manager RuntimeWatchdogUSec t 0 2>/dev/null || true
  local m
  for m in intel_oc_wdt iTCO_wdt iTCO_vendor_support mei_wdt; do
    if lsmod | awk '{print $1}' | grep -qx "$m"; then
      /usr/sbin/modprobe -r "$m" 2>/dev/null || true
    fi
  done
}

# Try loading & arming a watchdog module.
# Sets SELECTED_TIMEOUT_SEC on success.
# Returns: 0 = working, 1 = failed to bind/probe, 2 = bound but timeleft halted.
probe_watchdog_module() {
  local mod="$1"
  local strict_mode="$2"

  if ! /usr/sbin/modinfo "$mod" >/dev/null 2>&1; then
    return 1
  fi

  # Skip hardware-specific modules if matching device isn't present in auto mode
  if [[ "$strict_mode" == "auto" ]]; then
    case "$mod" in
      intel_oc_wdt)
        if ! compgen -G "/sys/bus/acpi/devices/INTC1099:*" >/dev/null && \
           ! compgen -G "/sys/bus/acpi/devices/INT3F0D:*" >/dev/null; then
          return 1
        fi
        ;;
      mei_wdt)
        if ! compgen -G "/sys/bus/mei/devices/*05b79a6f-4628-4d7f-899d-a91514cb32ab*" >/dev/null; then
          return 1
        fi
        ;;
    esac
  fi

  disarm_and_unload_watchdogs
  if ! /usr/sbin/modprobe "$mod" 2>/dev/null; then
    return 1
  fi

  local tries=0
  while [[ ! -d /sys/class/watchdog/watchdog0 && $tries -lt 10 ]]; do
    sleep 0.2
    tries=$((tries + 1))
  done

  if [[ ! -d /sys/class/watchdog/watchdog0 ]]; then
    /usr/sbin/modprobe -r "$mod" 2>/dev/null || true
    return 1
  fi

  local min_to eff_to
  min_to="$(cat /sys/class/watchdog/watchdog0/min_timeout 2>/dev/null || echo 0)"
  eff_to="$RUNTIME_WATCHDOG_SEC"
  if [[ "$min_to" =~ ^[0-9]+$ && "$min_to" -gt "$eff_to" ]]; then
    echo "    Note: $mod requires min_timeout=${min_to}s; raising RuntimeWatchdogSec to ${min_to}s."
    eff_to="$min_to"
  fi
  SELECTED_TIMEOUT_SEC="$eff_to"

  /usr/bin/busctl set-property org.freedesktop.systemd1 /org/freedesktop/systemd1 \
    org.freedesktop.systemd1.Manager RuntimeWatchdogUSec t "$((eff_to * 1000000))"

  if ! check_watchdog_countdown; then
    return 2
  fi
  return 0
}

echo "==> 1/5 Configuring auto-reboot sysctls (/etc/sysctl.d/99-autoreboot.conf)"
cat >/etc/sysctl.d/99-autoreboot.conf <<'EOF'
# Reboot automatically on kernel panics, oopses, lockups, and hung tasks
kernel.panic = 10
kernel.panic_on_oops = 1
kernel.hardlockup_panic = 1
kernel.softlockup_panic = 1
kernel.hung_task_panic = 1
EOF
sysctl --system >/dev/null

echo "==> 2/5 Configuring systemd hardware watchdog"
# Remove legacy blacklist-blocked entries if present (Ubuntu HWE kernels blacklist
# watchdog modules in /usr/lib/modprobe.d/, and both systemd-modules-load and
# initramfs-tools pass -b to modprobe).
rm -f /etc/modules-load.d/watchdog.conf
if [[ -f /etc/initramfs-tools/modules ]]; then
  sed -i '/^\(iTCO_wdt\|intel_oc_wdt\|mei_wdt\)$/d' /etc/initramfs-tools/modules
fi

SELECTED_WDT=""
SELECTED_TIMEOUT_SEC="$RUNTIME_WATCHDOG_SEC"

if [[ "$WATCHDOG_MODULE" == "none" ]]; then
  disarm_and_unload_watchdogs
  rm -f /etc/systemd/system.conf.d/99-watchdog.conf
  if systemctl list-unit-files load-watchdog.service >/dev/null 2>&1; then
    systemctl disable --now load-watchdog.service >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/load-watchdog.service
    systemctl daemon-reload
  fi
  echo "    Hardware watchdog disabled (--watchdog-module none)."
elif [[ "$WATCHDOG_MODULE" == "auto" ]]; then
  for cand in intel_oc_wdt iTCO_wdt mei_wdt; do
    echo "    Probing watchdog driver: ${cand}..."
    rc=0
    probe_watchdog_module "$cand" "auto" || rc=$?
    if [[ $rc -eq 0 ]]; then
      SELECTED_WDT="$cand"
      break
    elif [[ $rc -eq 2 ]]; then
      echo "    Skipping ${cand}: hardware timer appears halted by BIOS."
      disarm_and_unload_watchdogs
    fi
  done
  if [[ -z "$SELECTED_WDT" ]]; then
    echo "    WARNING: No working hardware watchdog found (BIOS may lock/halt TCO & OC watchdogs)." >&2
    echo "    Check BIOS settings for Watchdog Timer / Intel AMT, or flash a newer BIOS." >&2
    rm -f /etc/systemd/system.conf.d/99-watchdog.conf /etc/systemd/system/load-watchdog.service
    systemctl daemon-reload
  fi
else
  echo "    Probing requested watchdog driver: ${WATCHDOG_MODULE}..."
  rc=0
  probe_watchdog_module "$WATCHDOG_MODULE" "explicit" || rc=$?
  if [[ $rc -eq 0 || $rc -eq 2 ]]; then
    SELECTED_WDT="$WATCHDOG_MODULE"
    if [[ $rc -eq 2 ]]; then
      echo "    WARNING: Keeping ${WATCHDOG_MODULE} as explicitly requested, though timer appears halted." >&2
    fi
  else
    echo "    Warning: could not load/bind ${WATCHDOG_MODULE} on this hardware." >&2
  fi
fi

if [[ -n "$SELECTED_WDT" ]]; then
  mkdir -p /etc/systemd/system.conf.d
  cat >/etc/systemd/system.conf.d/99-watchdog.conf <<EOF
[Manager]
RuntimeWatchdogSec=${SELECTED_TIMEOUT_SEC}s
RebootWatchdogSec=${REBOOT_WATCHDOG_SEC}
EOF

  WATCHDOG_USEC=$((SELECTED_TIMEOUT_SEC * 1000000))
  # Load the watchdog module without -b so Ubuntu's HWE blacklist doesn't block it,
  # then bounce RuntimeWatchdogUSec via D-Bus so systemd immediately opens & pets /dev/watchdog0.
  cat >/etc/systemd/system/load-watchdog.service <<EOF
[Unit]
Description=Load ${SELECTED_WDT} hardware watchdog and arm systemd watchdog
After=local-fs.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/modprobe ${SELECTED_WDT}
ExecStart=/usr/bin/busctl set-property org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager RuntimeWatchdogUSec t 0
ExecStart=/usr/bin/busctl set-property org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager RuntimeWatchdogUSec t ${WATCHDOG_USEC}

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable load-watchdog.service
  systemctl restart load-watchdog.service
  echo "    Hardware watchdog (${SELECTED_WDT}, timeout=${SELECTED_TIMEOUT_SEC}s) loaded and armed."
fi

echo "==> 3/5 Installing kdump-tools and rasdaemon"
export DEBIAN_FRONTEND=noninteractive
echo "kdump-tools kdump-tools/use_kdump boolean true" | debconf-set-selections
apt-get update || true
apt-get install -y kdump-tools rasdaemon
systemctl enable --now rasdaemon

echo "==> 4/5 Applying idle/power mitigations"
if [[ "$WIFI_POWERSAVE" == "off" ]]; then
  mkdir -p /etc/NetworkManager/conf.d
  cat >"$NM_WIFI_PS_CFG" <<'EOF'
# Disable Wi-Fi power saving to avoid iwlwifi/idle stalls (overrides default-wifi-powersave-on.conf)
[connection]
wifi.powersave = 2
EOF
  if systemctl is-active --quiet NetworkManager 2>/dev/null; then
    nmcli general reload conf 2>/dev/null || systemctl reload NetworkManager || true
  fi
  echo "    Disabled NetworkManager Wi-Fi power saving ($NM_WIFI_PS_CFG)."
elif [[ "$WIFI_POWERSAVE" == "default" ]]; then
  rm -f "$NM_WIFI_PS_CFG"
  if systemctl is-active --quiet NetworkManager 2>/dev/null; then
    nmcli general reload conf 2>/dev/null || systemctl reload NetworkManager || true
  fi
  echo "    Removed NetworkManager Wi-Fi power-save override."
else
  echo "    Wi-Fi power saving unchanged."
fi

echo "==> 5/5 Updating GRUB"
if [[ "$MAX_CSTATE" == "off" ]]; then
  rm -f "$GRUB_IDLE_CFG"
  echo "    Removed intel_idle.max_cstate override."
elif [[ -n "$MAX_CSTATE" ]]; then
  cat >"$GRUB_IDLE_CFG" <<EOF
GRUB_CMDLINE_LINUX_DEFAULT="\$GRUB_CMDLINE_LINUX_DEFAULT intel_idle.max_cstate=${MAX_CSTATE}"
EOF
  echo "    Set intel_idle.max_cstate=${MAX_CSTATE} in ${GRUB_IDLE_CFG} (reboot required)."
fi

if [[ "$UNPIN_KERNEL" == true ]]; then
  rm -f "$GRUB_PIN_CFG"
  echo "    Removed kernel pin."
elif [[ -n "$PIN_KERNEL" ]]; then
  cat >"$GRUB_PIN_CFG" <<EOF
GRUB_DEFAULT="Advanced options for Ubuntu>Ubuntu, with Linux ${PIN_KERNEL}"
EOF
  echo "    Pinned GRUB default to ${PIN_KERNEL}."
fi
update-grub

if [[ "$RUN_FWUPD" == true ]]; then
  echo "==> Refreshing and applying LVFS firmware updates (fwupdmgr)"
  fwupdmgr refresh --force || true
  fwupdmgr update || true
  echo "    Note: If Lenovo BIOS/EC capsule updates silently fail after reboot:"
  echo "      1) In BIOS Setup (F1) -> Security, enable 'Windows UEFI Firmware Update'"
  echo "      2) On ThinkStations, try adding '[uefi_capsule]\\nDisableCapsuleUpdateOnDisk=true'"
  echo "         to /etc/fwupd/fwupd.conf, restart fwupd, and re-run 'sudo fwupdmgr update'"
  echo "      3) Or flash directly via Lenovo's FAT32 USB Drive BIOS package."
fi

echo ""
verify_status
echo ""
echo "Done. Reboot if intel_idle.max_cstate, kdump crashkernel=, kernel pinning, or firmware updates were just changed."
