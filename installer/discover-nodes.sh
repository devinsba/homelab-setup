#!/usr/bin/env bash
# Find the machines installed from this installer that are on your network
# right now. Written for macOS (works with the stock bash 3.2, nc and ssh, no
# Homebrew), and also runs on Linux.
#
#   ./discover-nodes.sh              scan the subnet of your default interface
#   ./discover-nodes.sh --yaml       also print hosts.yml lines for Ansible
#   ./discover-nodes.sh -s 192.168.1.0/24
#
# How it works: it checks every address on the subnet for an open SSH port,
# then logs in to each one as the installer's user with your SSH key and
# reads its hostname and /etc/homelab-build-info. Only machines that let you
# in and carry that file are listed, so other SSH devices on the network
# (a NAS, a router) don't show up as nodes. It changes nothing on them.
#
# Host keys aren't checked or saved: this only reads the hostname, and a
# reinstalled node gets a new key every time, which would otherwise make ssh
# refuse to connect.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage() {
	cat <<'EOF'
Usage: discover-nodes.sh [options]

  -s, --subnet CIDR     subnet to scan, e.g. 192.168.1.0/24
                        (default: the subnet of your default network interface)
  -u, --user NAME       user to log in as (default: ADMIN_USER from config.env)
  -i, --identity FILE   SSH private key to use (default: your agent / ~/.ssh keys)
  -y, --yaml            also print the nodes as Ansible inventory lines
  -v, --verbose         also list SSH hosts that aren't nodes, and why
  -h, --help            this help
EOF
}

# Defaults from the installer's settings, same as build.sh reads them.
ADMIN_USER=brian
# shellcheck disable=SC1091
[ -f "$HERE/config.env" ] && . "$HERE/config.env"
# shellcheck disable=SC1091
[ -f "$HERE/config.local.env" ] && . "$HERE/config.local.env"

user=$ADMIN_USER
subnet=
identity=
yaml=false
verbose=false
while [ $# -gt 0 ]; do
	case $1 in
		-s|--subnet) subnet=${2:?}; shift ;;
		-u|--user) user=${2:?}; shift ;;
		-i|--identity) identity=${2:?}; shift ;;
		-y|--yaml) yaml=true ;;
		-v|--verbose) verbose=true ;;
		-h|--help) usage; exit 0 ;;
		*) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
	esac
	shift
done

die() { echo "error: $*" >&2; exit 1; }
say() { echo "$*" >&2; }

os=$(uname -s)

# --- Work out the subnet --------------------------------------------------------
ip2int() {
	local IFS=. a b c d
	read -r a b c d <<<"$1"
	echo $(((a << 24) | (b << 16) | (c << 8) | d))
}
int2ip() {
	echo "$((($1 >> 24) & 255)).$((($1 >> 16) & 255)).$((($1 >> 8) & 255)).$(($1 & 255))"
}
mask2bits() { # 255.255.255.0 or 0xffffff00 -> 24
	local m=$1 n bits=0
	case $m in
		0x*) n=$((m)) ;;
		*) n=$(ip2int "$m") ;;
	esac
	while [ $((n & 0x80000000)) -ne 0 ]; do
		bits=$((bits + 1))
		n=$(((n << 1) & 0xffffffff))
	done
	echo "$bits"
}

my_ip=
if [ -z "$subnet" ]; then
	if [ "$os" = Darwin ]; then
		iface=$(route -n get default 2>/dev/null | awk '/interface:/ { print $2; exit }')
		[ -n "$iface" ] || die "no default network interface; pass --subnet"
		my_ip=$(ipconfig getifaddr "$iface" 2>/dev/null || true)
		mask=$(ipconfig getoption "$iface" subnet_mask 2>/dev/null || true)
		if [ -z "$mask" ]; then
			mask=$(ifconfig "$iface" | awk '/inet / { for (i = 1; i < NF; i++) if ($i == "netmask") { print $(i + 1); exit } }')
		fi
		if [ -z "$my_ip" ] || [ -z "$mask" ]; then die "no IPv4 address on $iface; pass --subnet"; fi
		subnet="$my_ip/$(mask2bits "$mask")"
	else
		iface=$(ip route show default 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')
		[ -n "$iface" ] || die "no default network interface; pass --subnet"
		subnet=$(ip -o -4 addr show dev "$iface" | awk '{ print $4; exit }')
		[ -n "$subnet" ] || die "no IPv4 address on $iface; pass --subnet"
		my_ip=${subnet%/*}
	fi
	where="on $iface"
else
	where="(given)"
fi

[[ $subnet =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]] || die "subnet must look like 192.168.1.0/24"
bits=${subnet#*/}
[ "$bits" -ge 20 ] || die "/$bits is $((1 << (32 - bits))) addresses, too many to scan; pass a smaller --subnet"
base=$(( $(ip2int "${subnet%/*}") & ((0xffffffff << (32 - bits)) & 0xffffffff) ))
size=$((1 << (32 - bits)))
if [ "$size" -gt 2 ]; then
	first=$((base + 1)); last=$((base + size - 2))
else
	first=$base; last=$((base + size - 1))
fi
net_label="$(int2ip "$base")/$bits"

# --- Step 1: which addresses answer on the SSH port ----------------------------
W=$(mktemp -d "${TMPDIR:-/tmp}/discover-nodes.XXXXXX")
trap 'rm -rf "$W"' EXIT

probe() { # ip -> touch $W/open/ip if port 22 accepts a connection
	if [ "$os" = Darwin ]; then
		nc -z -G 2 -w 2 "$1" 22 >/dev/null 2>&1 && : > "$W/open/$1"
	else
		nc -z -w 2 "$1" 22 >/dev/null 2>&1 && : > "$W/open/$1"
	fi
	return 0
}

mkdir -p "$W/open" "$W/ssh"
say "Looking for SSH on $net_label $where ($((last - first + 1)) addresses)..."
batch=64
n=0
i=$first
while [ "$i" -le "$last" ]; do
	ip=$(int2ip "$i")
	if [ "$ip" != "$my_ip" ]; then
		probe "$ip" &
		n=$((n + 1))
		if [ "$n" -ge "$batch" ]; then wait; n=0; fi
	fi
	i=$((i + 1))
done
wait

open=()
for f in "$W"/open/*; do
	[ -e "$f" ] && open+=("${f##*/}")
done
# Sort by address, numerically.
if [ ${#open[@]} -gt 0 ]; then
	sorted=$(printf '%s\n' "${open[@]}" | sort -t . -k1,1n -k2,2n -k3,3n -k4,4n)
	open=()
	while read -r ip; do open+=("$ip"); done <<<"$sorted"
fi
say "${#open[@]} address(es) have SSH open. Logging in as $user..."

# --- Step 2: log in and ask each one who it is ---------------------------------
ssh_opts=(-n -o BatchMode=yes -o ConnectTimeout=5 -o PreferredAuthentications=publickey
	-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR
	-o ForwardAgent=no -o ClearAllForwardings=yes)
[ -n "$identity" ] && ssh_opts+=(-i "$identity" -o IdentitiesOnly=yes)

ask() { # ip -> $W/ssh/ip holds "rc" then the remote output
	local out rc=0
	out=$(ssh "${ssh_opts[@]}" -l "$user" "$1" \
		'cat /etc/hostname; if [ -r /etc/homelab-build-info ]; then sed -n "s/^Built: *//p" /etc/homelab-build-info; else echo NO-BUILD-INFO; fi' \
		2>"$W/ssh/$1.err") || rc=$?
	printf '%s\n%s\n' "$rc" "$out" > "$W/ssh/$1"
}

n=0
for ip in ${open[@]+"${open[@]}"}; do
	ask "$ip" &
	n=$((n + 1))
	if [ "$n" -ge 8 ]; then wait; n=0; fi
done
wait

mac_of() { # ip -> MAC from the ARP cache, zero-padded, or "-"
	local m
	# (no {n,m} in the regex: older macOS awk lacks it)
	m=$(arp -n "$1" 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) { f = $i; if (f ~ /^[0-9a-fA-F:]+$/ && gsub(/:/, ":", f) == 5) { print $i; exit } } }')
	[ -n "$m" ] || m=$(ip neigh show "$1" 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if ($i == "lladdr") { print $(i + 1); exit } }')
	if [ -z "$m" ]; then echo -; return; fi
	local IFS=: p out=
	for p in $m; do
		[ ${#p} -eq 1 ] && p=0$p
		out=${out:+$out:}$p
	done
	echo "$out" | tr 'A-F' 'a-f'
}

nodes=()
others=()
for ip in ${open[@]+"${open[@]}"}; do
	f=$W/ssh/$ip
	rc=$(sed -n 1p "$f")
	name=$(sed -n 2p "$f")
	built=$(sed -n 3p "$f")
	if [ "$rc" != 0 ]; then
		reason=$(grep -v '^$' "$W/ssh/$ip.err" | tail -n 1)
		others+=("$ip	${reason:-ssh failed}")
	elif [ "$built" = NO-BUILD-INFO ] || [ -z "$name" ]; then
		others+=("$ip	logged in, but not installed by this installer (${name:-no hostname})")
	else
		nodes+=("$name	$ip	$(mac_of "$ip")	$built")
	fi
done

# --- Report -------------------------------------------------------------------
if [ ${#nodes[@]} -eq 0 ]; then
	echo "No nodes found on $net_label."
	if [ ${#others[@]} -gt 0 ]; then
		echo "If a node should be there, check that your SSH key is loaded (ssh-add -l) or pass it with -i."
	fi
else
	sorted=$(printf '%s\n' "${nodes[@]}" | sort)
	{
		printf 'HOSTNAME\tIP\tMAC\tINSTALLED\n'
		printf '%s\n' "$sorted"
	} | awk -F '\t' '{ for (i = 1; i <= NF; i++) { c[NR, i] = $i; if (length($i) > w[i]) w[i] = length($i) } n = NR; f = NF }
		END { for (r = 1; r <= n; r++) { line = ""; for (i = 1; i <= f; i++) line = line sprintf(i < f ? "%-" w[i] + 2 "s" : "%s", c[r, i]); print line } }'
	echo
	echo "${#nodes[@]} node(s) found on $net_label."
fi

if [ ${#others[@]} -gt 0 ]; then
	if [ "$verbose" = true ]; then
		echo
		echo "Other SSH hosts (not nodes):"
		printf '  %s\n' "${others[@]}"
	else
		echo "${#others[@]} other SSH host(s) aren't nodes; -v lists them."
	fi
fi

if [ "$yaml" = true ] && [ ${#nodes[@]} -gt 0 ]; then
	echo
	echo "# For inventory/homelab/hosts.yml (put each under k3s_server or k3s_agent):"
	printf '%s\n' "$sorted" | while IFS="$(printf '\t')" read -r name ip _ _; do
		printf '        %s:\n          ansible_host: %s\n' "$name" "$ip"
	done
fi
