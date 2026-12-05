#!/bin/bash
# Install the Tailscale watchdog. Run with: sudo ./tailscale-watchdog/install.sh (from the dotfiles checkout)
# Does not restart tailscaled, so the current SSH session stays up.
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "run with sudo" >&2; exit 1; }
src=$(cd "$(dirname "$0")" && pwd)

install -m 0755 "$src/tailscale-watchdog" /usr/local/sbin/tailscale-watchdog
install -m 0644 "$src/tailscale-watchdog.service" /etc/systemd/system/tailscale-watchdog.service
install -m 0644 "$src/tailscale-watchdog.timer" /etc/systemd/system/tailscale-watchdog.timer
install -d /etc/systemd/system/tailscaled.service.d
install -m 0644 "$src/tailscaled-restart.conf" /etc/systemd/system/tailscaled.service.d/10-restart-always.conf

systemctl daemon-reload
systemctl enable --now tailscale-watchdog.timer
systemctl start tailscale-watchdog.service

echo "Installed. Timer:"
systemctl list-timers tailscale-watchdog.timer --no-pager | head -3
echo "tailscaled restart policy: $(systemctl show tailscaled -p Restart --value)"
echo "Last check result: $(systemctl show tailscale-watchdog.service -p Result --value)"
