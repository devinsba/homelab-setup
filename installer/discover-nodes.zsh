#!/usr/bin/env zsh
# Find the machines installed from this installer that are on your network
# right now. Written for macOS (stock zsh, nc and ssh, no Homebrew), and also
# runs on Linux.
#
#   ./discover-nodes.zsh              scan the subnet of your default interface
#   ./discover-nodes.zsh --yaml       also print hosts.yml lines for Ansible
#   ./discover-nodes.zsh -s 192.168.1.0/24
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
emulate -R zsh
setopt err_exit no_unset pipe_fail

HERE=${0:A:h}

usage() {
	print -r -- 'Usage: discover-nodes.zsh [options]

  -s, --subnet CIDR     subnet to scan, e.g. 192.168.1.0/24
                        (default: the subnet of your default network interface)
  -u, --user NAME       user to log in as (default: ADMIN_USER from config.env)
  -i, --identity FILE   SSH private key to use (default: your agent / ~/.ssh keys)
  -y, --yaml            also print the nodes as Ansible inventory lines
  -v, --verbose         also list SSH hosts that aren'"'"'t nodes, and why
  -h, --help            this help'
}

die() { print -ru2 -- "error: $*"; exit 1 }
say() { print -ru2 -- "$*" }

# ADMIN_USER from the installer's settings (plain NAME=value lines).
settings_value() { # file name -> value
	[[ -f $1 ]] || return 0
	sed -n "s/^$2=//p" "$1" | tail -n 1
}
ADMIN_USER=brian
for f in $HERE/config.env $HERE/config.local.env; do
	v=$(settings_value "$f" ADMIN_USER)
	[[ -n $v ]] && ADMIN_USER=$v
done

user=$ADMIN_USER
subnet=
identity=
yaml=false
verbose=false
while (( $# )); do
	case $1 in
		-s|--subnet) subnet=${2:?}; shift ;;
		-u|--user) user=${2:?}; shift ;;
		-i|--identity) identity=${2:?}; shift ;;
		-y|--yaml) yaml=true ;;
		-v|--verbose) verbose=true ;;
		-h|--help) usage; exit 0 ;;
		*) print -ru2 -- "unknown option: $1"; usage >&2; exit 2 ;;
	esac
	shift
done

os=$(uname -s)

# --- Work out the subnet --------------------------------------------------------
ip2int() {
	local -a o=( ${(s:.:)1} )
	print -- $(( (o[1] << 24) | (o[2] << 16) | (o[3] << 8) | o[4] ))
}
int2ip() {
	print -- "$(( ($1 >> 24) & 255 )).$(( ($1 >> 16) & 255 )).$(( ($1 >> 8) & 255 )).$(( $1 & 255 ))"
}
mask2bits() { # 255.255.255.0 or 0xffffff00 -> 24
	local n bits=0
	if [[ $1 == 0x* ]]; then n=$(( $1 )); else n=$(ip2int "$1"); fi
	while (( n & 0x80000000 )); do
		(( bits++ )) || true
		n=$(( (n << 1) & 0xffffffff ))
	done
	print -- $bits
}

my_ip=
iface=
if [[ -z $subnet ]]; then
	if [[ $os == Darwin ]]; then
		iface=$(route -n get default 2>/dev/null | awk '/interface:/ { print $2; exit }')
		[[ -n $iface ]] || die "no default network interface; pass --subnet"
		my_ip=$(ipconfig getifaddr "$iface" 2>/dev/null || true)
		mask=$(ipconfig getoption "$iface" subnet_mask 2>/dev/null || true)
		if [[ -z $mask ]]; then
			mask=$(ifconfig "$iface" | awk '/inet / { for (i = 1; i < NF; i++) if ($i == "netmask") { print $(i + 1); exit } }')
		fi
		[[ -n $my_ip && -n $mask ]] || die "no IPv4 address on $iface; pass --subnet"
		subnet="$my_ip/$(mask2bits "$mask")"
	else
		iface=$(ip route show default 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')
		[[ -n $iface ]] || die "no default network interface; pass --subnet"
		subnet=$(ip -o -4 addr show dev "$iface" | awk '{ print $4; exit }')
		[[ -n $subnet ]] || die "no IPv4 address on $iface; pass --subnet"
		my_ip=${subnet%/*}
	fi
	where="on $iface"
else
	where="(given)"
fi

[[ $subnet =~ '^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$' ]] || die "subnet must look like 192.168.1.0/24"
bits=${subnet#*/}
(( bits >= 20 )) || die "/$bits is $(( 1 << (32 - bits) )) addresses, too many to scan; pass a smaller --subnet"
base=$(( $(ip2int "${subnet%/*}") & ((0xffffffff << (32 - bits)) & 0xffffffff) ))
size=$(( 1 << (32 - bits) ))
if (( size > 2 )); then
	first=$(( base + 1 )); last=$(( base + size - 2 ))
else
	first=$base; last=$(( base + size - 1 ))
fi
net_label="$(int2ip $base)/$bits"

# --- Step 1: which addresses answer on the SSH port ----------------------------
W=$(mktemp -d "${TMPDIR:-/tmp}/discover-nodes.XXXXXX")
trap 'rm -rf "$W"' EXIT
mkdir -p $W/open $W/ssh

probe() { # ip -> creates $W/open/ip if port 22 accepts a connection
	if [[ $os == Darwin ]]; then
		nc -z -G 2 -w 2 "$1" 22 >/dev/null 2>&1 && : > $W/open/$1
	else
		nc -z -w 2 "$1" 22 >/dev/null 2>&1 && : > $W/open/$1
	fi
	return 0
}

say "Looking for SSH on $net_label $where ($(( last - first + 1 )) addresses)..."
n=0
for (( i = first; i <= last; i++ )); do
	ip=$(int2ip $i)
	[[ $ip == "$my_ip" ]] && continue
	probe $ip &
	if (( ++n >= 64 )); then wait; n=0; fi
done
wait

# Open addresses, sorted numerically ((N) = no error if none, n = numeric sort
# doesn't work on dotted quads, so sort with sort(1)).
typeset -a open=( $W/open/*(N:t) )
if (( ${#open} )); then
	open=( ${(f)"$(print -rl -- $open | sort -t . -k1,1n -k2,2n -k3,3n -k4,4n)"} )
fi
say "${#open} address(es) have SSH open. Logging in as $user..."

# --- Step 2: log in and ask each one who it is ---------------------------------
typeset -a ssh_opts=(-n -o BatchMode=yes -o ConnectTimeout=5 -o PreferredAuthentications=publickey
	-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR
	-o ForwardAgent=no -o ClearAllForwardings=yes)
[[ -n $identity ]] && ssh_opts+=(-i "$identity" -o IdentitiesOnly=yes)

ask() { # ip -> $W/ssh/ip holds the exit code, then the remote output
	local out rc=0
	out=$(ssh $ssh_opts -l "$user" "$1" \
		'cat /etc/hostname; if [ -r /etc/homelab-build-info ]; then sed -n "s/^Built: *//p" /etc/homelab-build-info; else echo NO-BUILD-INFO; fi' \
		2>$W/ssh/$1.err) || rc=$?
	print -r -- "$rc"$'\n'"$out" > $W/ssh/$1
}

n=0
for ip in $open; do
	ask $ip &
	if (( ++n >= 8 )); then wait; n=0; fi
done
wait

mac_of() { # ip -> MAC from the ARP cache, zero-padded, or "-"
	local m p
	local -a parts
	# (no {n,m} in the regex: older macOS awk lacks it)
	m=$(arp -n "$1" 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) { f = $i; if (f ~ /^[0-9a-fA-F:]+$/ && gsub(/:/, ":", f) == 5) { print $i; exit } } }' || true)
	if [[ -z $m ]]; then
		m=$(ip neigh show "$1" 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if ($i == "lladdr") { print $(i + 1); exit } }' || true)
	fi
	if [[ -z $m ]]; then print -- -; return; fi
	for p in ${(s.:.)m}; do
		(( ${#p} == 1 )) && p=0$p
		parts+=($p)
	done
	print -- ${(L)${(j.:.)parts}}
}

typeset -a nodes others
for ip in $open; do
	f=$W/ssh/$ip
	rc=$(sed -n 1p $f)
	name=$(sed -n 2p $f)
	built=$(sed -n 3p $f)
	if [[ $rc != 0 ]]; then
		reason=$(grep -v '^$' $W/ssh/$ip.err | tail -n 1 || true)
		others+=("$ip	${reason:-ssh failed}")
	elif [[ $built == NO-BUILD-INFO || -z $name ]]; then
		others+=("$ip	logged in, but not installed by this installer (${name:-no hostname})")
	else
		nodes+=("$name	$ip	$(mac_of $ip)	$built")
	fi
done

# --- Report -------------------------------------------------------------------
if (( ${#nodes} == 0 )); then
	print -r -- "No nodes found on $net_label."
	if (( ${#others} )); then
		print "If a node should be there, check that your SSH key is loaded (ssh-add -l) or pass it with -i."
	fi
else
	nodes=( ${(o)nodes} )
	{
		print -r -- $'HOSTNAME\tIP\tMAC\tINSTALLED'
		print -rl -- $nodes
	} | awk -F '\t' '{ for (i = 1; i <= NF; i++) { c[NR, i] = $i; if (length($i) > w[i]) w[i] = length($i) } n = NR; f = NF }
		END { for (r = 1; r <= n; r++) { line = ""; for (i = 1; i <= f; i++) line = line sprintf(i < f ? "%-" w[i] + 2 "s" : "%s", c[r, i]); print line } }'
	print
	print -r -- "${#nodes} node(s) found on $net_label."
fi

if (( ${#others} )); then
	if [[ $verbose == true ]]; then
		print
		print "Other SSH hosts (not nodes):"
		print -rl -- ${others/#/  }
	else
		print -r -- "${#others} other SSH host(s) aren't nodes; -v lists them."
	fi
fi

if [[ $yaml == true ]] && (( ${#nodes} )); then
	print
	print "# For inventory/homelab/hosts.yml (put each under k3s_server or k3s_agent):"
	for line in $nodes; do
		cols=( "${(@ps:\t:)line}" )
		print -r -- "        ${cols[1]}:"
		print -r -- "          ansible_host: ${cols[2]}"
	done
fi
