#!/bin/sh
# Managed by homelab-setup/installer.
#
# Writes the network state to /etc/issue.d/, which the console login screen
# shows above the login prompt. With only a monitor (no login needed), you can
# see each network card, its link and address, and whether SSH, the firewall
# and mDNS are running. Refreshed every minute; press Enter at the login
# prompt to redraw it.
set -u
OUT=${ISSUE_OUT:-/etc/issue.d/homelab-status.issue}
mkdir -p "$(dirname "$OUT")"
tmp=$OUT.tmp
{
	echo "homelab network status ($(date '+%Y-%m-%d %H:%M'))"
	ip -o link show 2>/dev/null | awk -F': ' '{ print $2 }' | cut -d@ -f1 | while read -r ifn; do
		[ -e "/sys/class/net/$ifn/device" ] || continue
		state=$(cat "/sys/class/net/$ifn/operstate" 2>/dev/null || echo ?)
		mac=$(cat "/sys/class/net/$ifn/address" 2>/dev/null || echo ?)
		addr=$(ip -o -4 addr show dev "$ifn" 2>/dev/null | awk '{ print $4 }' | tr '\n' ' ')
		printf '  %-10s %-5s %s  %s\n' "$ifn" "$state" "$mac" "${addr:-no IPv4 address}"
	done
	sb="not UEFI"
	if [ -d /sys/firmware/efi ]; then
		sb=off
		v=$(od -An -tu1 /sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d0-aa0d-00a0c90cff8c 2>/dev/null | awk '{ print $NF }')
		[ "$v" = 1 ] && sb=on
	fi
	printf '  secure boot: %s\n' "$sb"
	printf '  ssh: %s  firewall: %s  mdns: %s\n' \
		"$(systemctl is-active ssh 2>/dev/null)" \
		"$(systemctl is-active nftables 2>/dev/null)" \
		"$(systemctl is-active avahi-daemon 2>/dev/null)"
	fw=$(journalctl -k -b --no-pager 2>/dev/null | grep -iE 'firmware.*(fail|error)' | tail -n 2)
	[ -z "$fw" ] || printf '  firmware problem: %s\n' "$fw"
	echo
} | sed 's/[\\]//g' > "$tmp" # agetty treats backslashes as escapes
mv "$tmp" "$OUT"
