#!/bin/sh
# Sourced by late.sh (and test/pick-iface-test.sh): which network card the
# hostname is taken from. linked_iface prints its name.
# SYSFS_NET and IP exist only so this can be tested against a fake
# /sys/class/net and routing table.
NET=${SYSFS_NET:-/sys/class/net}

default_iface() {
	${IP:-ip} route show default 2>/dev/null |
		awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }'
}

linked_iface() {
	def=$(default_iface)
	first_linked=
	first_physical=
	for n in "$NET"/*; do
		name=${n##*/}
		[ -e "$n/device" ] || continue
		[ -n "$first_physical" ] || first_physical=$name
		[ "$(cat "$n/carrier" 2>/dev/null)" = 1 ] || continue
		[ "$name" = "$def" ] && { echo "$name"; return 0; }
		[ -n "$first_linked" ] || first_linked=$name
	done
	if [ -n "$first_linked" ]; then
		echo "$first_linked"
	elif [ -n "$def" ]; then
		echo "$def"
	else
		echo "$first_physical"
	fi
}
