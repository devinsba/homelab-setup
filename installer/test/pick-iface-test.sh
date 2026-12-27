#!/bin/sh
# Checks which network card files/pick-iface.sh chooses for the hostname,
# against fake /sys/class/net trees. Runs anywhere with a POSIX sh.
#
#   test/pick-iface-test.sh
#   SH="busybox sh" test/pick-iface-test.sh   # the installer's shell
set -eu
HERE=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/bin"
fail=0

# nic NAME MAC CARRIER [virtual]
nic() {
	d=$W/net/$1
	mkdir -p "$d"
	echo "$2" > "$d/address"
	[ "$3" = - ] || echo "$3" > "$d/carrier"
	[ "${4:-}" = virtual ] || mkdir -p "$d/device"
}

# default_route IFACE  (empty: no default route)
default_route() {
	if [ -n "$1" ]; then
		printf '#!/bin/sh\necho "default via 192.168.1.1 dev %s proto dhcp"\n' "$1" > "$W/bin/ip"
	else
		printf '#!/bin/sh\nexit 0\n' > "$W/bin/ip"
	fi
	chmod +x "$W/bin/ip"
}

expect() { # name wanted
	# shellcheck disable=SC2016 # $1 expands in the inner shell
	got=$(IP="$W/bin/ip" SYSFS_NET="$W/net" ${SH:-sh} -c '. "$1"; linked_iface' sh "$HERE/files/pick-iface.sh")
	if [ "$got" = "$2" ]; then echo "PASS $1 -> $got"; else echo "FAIL $1: wanted '$2', got '$got'"; fail=1; fi
	rm -rf "$W/net"
}

# Only the second card has a cable in.
nic lo 00:00:00:00:00:00 1 virtual; nic enp1s0 aa:aa:aa:00:00:01 0; nic enp2s0 aa:aa:aa:00:00:02 1
default_route enp2s0; expect "second card linked" enp2s0

# Linked card, but no default route yet.
nic enp1s0 aa:aa:aa:00:00:01 0; nic enp2s0 aa:aa:aa:00:00:02 1
default_route ""; expect "linked, no route" enp2s0

# Two linked cards: the one with the default route wins.
nic enp1s0 aa:aa:aa:00:00:01 1; nic enp2s0 aa:aa:aa:00:00:02 1
default_route enp2s0; expect "two linked, route on second" enp2s0

# Two linked cards, no route: first by name.
nic enp1s0 aa:aa:aa:00:00:01 1; nic enp2s0 aa:aa:aa:00:00:02 1
default_route ""; expect "two linked, no route" enp1s0

# A linked bridge or VPN interface doesn't count; the physical card does.
nic br0 aa:aa:aa:00:00:09 1 virtual; nic wg0 aa:aa:aa:00:00:08 1 virtual; nic enp1s0 aa:aa:aa:00:00:01 1
default_route br0; expect "virtual interfaces skipped" enp1s0

# Down card has no carrier file at all; the linked one is picked.
nic enp1s0 aa:aa:aa:00:00:01 -; nic enp2s0 aa:aa:aa:00:00:02 1
default_route ""; expect "unreadable carrier" enp2s0

# Nothing reports a link: fall back to the default-route card, then the first.
nic enp1s0 aa:aa:aa:00:00:01 0; nic enp2s0 aa:aa:aa:00:00:02 0
default_route enp2s0; expect "no link, route" enp2s0
nic enp1s0 aa:aa:aa:00:00:01 0; nic enp2s0 aa:aa:aa:00:00:02 0
default_route ""; expect "no link, no route" enp1s0

exit $fail
