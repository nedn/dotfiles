#!/usr/bin/env bash
# Harden a Debian/Ubuntu Linux machine against silent hangs and capture crash diagnostics:
#   1. Auto-reboot on kernel panic, oops, soft/hard CPU lockup, and hung tasks (sysctl)
#   2. Hardware watchdog (e.g. Intel iTCO_wdt) + systemd RuntimeWatchdogSec=60s petting
#   3. Crash dumps (kdump-tools) and hardware/MCE error logging (rasdaemon)
#   4. Optional: pin/unpin a GRUB kernel version (--pin-kernel / --unpin-kernel)
#   5. Optional: refresh & apply LVFS firmware/BIOS updates (--fwupd; run locally at console)
#
# Re-running is safe and idempotent.
#
# Usage:
#   sudo ./setup_linux_recovery.sh
#   sudo ./setup_linux_recovery.sh --pin-kernel 6.17.0-19-generic
#   sudo ./setup_linux_recovery.sh --unpin-kernel
#   sudo ./setup_linux_recovery.sh --fwupd
#   ./setup_linux_recovery.sh --verify
set -euo pipefail

WATCHDOG_MODULE="iTCO_wdt"
RUNTIME_WATCHDOG_SEC=60
REBOOT_WATCHDOG_SEC="2min"
PIN_KERNEL=""
UNPIN_KERNEL=false
RUN_FWUPD=false
VERIFY_ONLY=false

usage() {
  cat <<'EOF'
Usage: setup_linux_recovery.sh [options]

Options:
  --watchdog-module <mod>  Kernel watchdog module to load (default: iTCO_wdt; use "none" to skip)
  --pin-kernel <ver>       Pin GRUB default to Ubuntu kernel <ver> (e.g. 6.17.0-19-generic)
  --unpin-kernel           Remove GRUB kernel pin (/etc/default/grub.d/99-pin-kernel.cfg)
  --fwupd                  Also run fwupdmgr refresh & update (recommended at physical console)
  --verify                 Print current recovery/watchdog/kdump status without making changes
  -h, --help               Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --watchdog-module)
      [[ $# -ge 2 ]] || { echo "Missing value for --watchdog-module" >&2; exit 2; }
      WATCHDOG_MODULE="$2"
      shift 2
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

verify_status() {
  echo "==> Kernel"
  uname -r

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
  systemctl show -p RuntimeWatchdogUSec -p RebootWatchdogUSec -p WatchdogLastPingTimestamp
  if systemctl list-unit-files load-watchdog.service >/dev/null 2>&1; then
    echo "load-watchdog.service: enabled=$(systemctl is-enabled load-watchdog.service 2>/dev/null || echo no) active=$(systemctl is-active load-watchdog.service 2>/dev/null || echo inactive)"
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

echo "==> 1/4 Configuring auto-reboot sysctls (/etc/sysctl.d/99-autoreboot.conf)"
cat >/etc/sysctl.d/99-autoreboot.conf <<'EOF'
# Reboot automatically on kernel panics, oopses, lockups, and hung tasks
kernel.panic = 10
kernel.panic_on_oops = 1
kernel.hardlockup_panic = 1
kernel.softlockup_panic = 1
kernel.hung_task_panic = 1
EOF
sysctl --system >/dev/null

echo "==> 2/4 Configuring systemd hardware watchdog"
mkdir -p /etc/systemd/system.conf.d
cat >/etc/systemd/system.conf.d/99-watchdog.conf <<EOF
[Manager]
RuntimeWatchdogSec=${RUNTIME_WATCHDOG_SEC}s
RebootWatchdogSec=${REBOOT_WATCHDOG_SEC}
EOF

# Remove legacy blacklist-blocked entries if present (Ubuntu HWE kernels blacklist
# watchdog modules in /usr/lib/modprobe.d/, and both systemd-modules-load and
# initramfs-tools pass -b to modprobe).
rm -f /etc/modules-load.d/watchdog.conf
if [[ -f /etc/initramfs-tools/modules && "$WATCHDOG_MODULE" != "none" ]]; then
  sed -i "/^${WATCHDOG_MODULE}$/d" /etc/initramfs-tools/modules
fi

if [[ "$WATCHDOG_MODULE" != "none" ]]; then
  WATCHDOG_USEC=$((RUNTIME_WATCHDOG_SEC * 1000000))
  # Load the watchdog module without -b so Ubuntu's HWE blacklist doesn't block it,
  # then bounce RuntimeWatchdogUSec via D-Bus so systemd immediately opens & pets /dev/watchdog0.
  cat >/etc/systemd/system/load-watchdog.service <<EOF
[Unit]
Description=Load ${WATCHDOG_MODULE} hardware watchdog and arm systemd watchdog
After=local-fs.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/modprobe ${WATCHDOG_MODULE}
ExecStart=/usr/bin/busctl set-property org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager RuntimeWatchdogUSec t 0
ExecStart=/usr/bin/busctl set-property org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager RuntimeWatchdogUSec t ${WATCHDOG_USEC}

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  if /usr/sbin/modinfo "$WATCHDOG_MODULE" >/dev/null 2>&1 && systemctl enable --now load-watchdog.service; then
    echo "    Hardware watchdog (${WATCHDOG_MODULE}) loaded and armed."
  else
    echo "    Warning: could not load/arm ${WATCHDOG_MODULE} on this hardware; disabling load-watchdog.service." >&2
    systemctl disable load-watchdog.service >/dev/null 2>&1 || true
  fi
fi

echo "==> 3/4 Installing kdump-tools and rasdaemon"
export DEBIAN_FRONTEND=noninteractive
echo "kdump-tools kdump-tools/use_kdump boolean true" | debconf-set-selections
apt-get update || true
apt-get install -y kdump-tools rasdaemon
systemctl enable --now rasdaemon

echo "==> 4/4 Updating GRUB"
if [[ "$UNPIN_KERNEL" == true ]]; then
  rm -f /etc/default/grub.d/99-pin-kernel.cfg
  echo "    Removed kernel pin."
elif [[ -n "$PIN_KERNEL" ]]; then
  cat >/etc/default/grub.d/99-pin-kernel.cfg <<EOF
GRUB_DEFAULT="Advanced options for Ubuntu>Ubuntu, with Linux ${PIN_KERNEL}"
EOF
  echo "    Pinned GRUB default to ${PIN_KERNEL}."
fi
update-grub

if [[ "$RUN_FWUPD" == true ]]; then
  echo "==> Refreshing and applying LVFS firmware updates (fwupdmgr)"
  fwupdmgr refresh --force || true
  fwupdmgr update || true
fi

echo ""
verify_status
echo ""
echo "Done. Reboot if kdump crashkernel=, kernel pinning, or firmware updates were just applied."
