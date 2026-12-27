#!/bin/sh
# Managed by homelab-setup/installer. Runs before avahi-daemon starts.
#
# Sets allow-interfaces in /etc/avahi/avahi-daemon.conf to this machine's
# physical network cards, as they are named on this boot. Physical cards have
# a device behind them in /sys; the interfaces k3s and flannel create (cni0,
# flannel.1, veth*) don't, so avahi never announces on pod networks. Working
# this out at every start means a card that gets a different name, or a cable
# moved to another port, doesn't silence mDNS.
set -eu
CONF=${AVAHI_CONF:-/etc/avahi/avahi-daemon.conf}
NET=${SYSFS_NET:-/sys/class/net}

list=
for n in "$NET"/*; do
	name=${n##*/}
	[ -e "$n/device" ] || continue
	[ -d "$n/wireless" ] && continue
	list=${list:+$list,}$name
done

if [ -n "$list" ]; then
	line="allow-interfaces=$list"
else
	line="# allow-interfaces: no wired network card found"
fi
sed -i "s|^#* *allow-interfaces[ =:].*|$line|" "$CONF"
