#!/bin/sh
# Managed by homelab-setup (roles/node_base). Runs once at boot, only while
# a node is being switched to systemd-networkd.
#
# If no default route shows up within FALLBACK_SECONDS, put the installer's
# old ifupdown setup back and bring it up, so the node stays reachable over
# SSH. Leaves /var/lib/homelab/network-fallback-used so Ansible can tell.
set -u
wait=${1:-180}
i=0
while [ "$i" -lt "$wait" ]; do
	if ip route show default | grep -q .; then
		exit 0
	fi
	sleep 5
	i=$((i + 5))
done

echo "homelab: no network after ${wait}s with systemd-networkd; restoring the installer's setup" >&2
mkdir -p /var/lib/homelab
date > /var/lib/homelab/network-fallback-used
if [ -f /etc/network/interfaces.installer ]; then
	cp /etc/network/interfaces.installer /etc/network/interfaces
fi
systemctl disable --now systemd-networkd.service systemd-networkd.socket 2>/dev/null || true
systemctl restart networking.service
