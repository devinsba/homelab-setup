#!/usr/bin/env zsh
# Walks you through getting the homelab running, from a bare Mac to a working
# kubectl, one step at a time:
#
#    1  tools     the programs your Mac needs (Docker, Ansible, 1Password CLI, kubectl)
#    2  image     build the unattended Debian installer image
#    3  usb       write it to a USB stick
#    4  install   install Debian on each machine
#    5  nodes     find the machines and pick servers and agents (writes hosts.yml)
#    6  vip       choose the cluster's API address
#    7  op        set up 1Password for the cluster's join token
#    8  reach     check Ansible can log in to every node
#    9  cluster   build the k3s cluster (playbooks/site.yml)
#   10  kubectl   use the cluster from your Mac
#
#   ./setup.zsh               show where you are and carry on from there
#   ./setup.zsh status        just show where you are
#   ./setup.zsh nodes         run one step (by name or number)
#
# It's safe to run again: each step checks what's already done, and progress
# that can't be checked (like "the USB stick is written") is kept in
# .setup-state. Nothing is installed on your Mac, written to a drive or
# changed in 1Password without asking first. It uses the scripts in
# installer/ and the playbooks in playbooks/ for the real work.
emulate -R zsh
setopt no_unset pipe_fail extended_glob typeset_silent
autoload -Uz is-at-least
zmodload -F zsh/stat b:zstat

REPO=${0:A:h}
INSTALLER=$REPO/installer
INV=$REPO/inventory/homelab/hosts.yml
ALLVARS=$REPO/inventory/homelab/group_vars/all/main.yml
KCFG=$REPO/kubeconfig
STATE=$REPO/.setup-state

# Homebrew and pipx put programs here; a fresh shell may not have them yet.
typeset -U path
for d in /opt/homebrew/bin /usr/local/bin $HOME/.local/bin; do
	[[ -d $d ]] && path=($path $d)
done

if [[ -t 1 ]]; then
	B=$'\e[1m' D=$'\e[2m' G=$'\e[32m' Y=$'\e[33m' R=$'\e[31m' N=$'\e[0m'
else
	B= D= G= Y= R= N=
fi

# --- Talking to you --------------------------------------------------------------
say()   { print -r -- "$*" }
ok()    { print -r -- "  ${G}✓${N} $*" }
bad()   { print -r -- "  ${R}✗${N} $*" }
warn()  { print -r -- "  ${Y}!${N} $*" }
err()   { print -ru2 -- "${R}error:${N} $*" }
title() { print; print -r -- "${B}$*${N}"; print }

ask() { # varname prompt [default] -> sets varname; fails on end of input
	local __a __p=$2
	[[ -n ${3-} ]] && __p="$__p [$3]"
	read -r "__a?$__p " </dev/tty || { print; return 1 }
	[[ -z $__a ]] && __a=${3-}
	typeset -g "$1=$__a"
}

confirm() { # prompt [y|n default] -> 0 for yes
	local a d=${2:-n} hint='[y/N]'
	[[ $d == y ]] && hint='[Y/n]'
	while true; do
		read -r "a?$1 $hint " </dev/tty || { print; return 1 }
		a=${(L)a}
		[[ -z $a ]] && a=$d
		case $a in
			y|yes) return 0 ;;
			n|no) return 1 ;;
		esac
		say "Please answer y or n."
	done
}

pause() { read -r "?${1:-Press Enter to continue.} " </dev/tty || { print; return 1 } }

run() { # show a command, then run it
	print -r -- "${D}\$ ${(j: :)${(q-)@}}${N}"
	"$@"
}

# --- Progress kept between runs ------------------------------------------------
typeset -A ST
state_load() {
	ST=()
	[[ -f $STATE ]] || return 0
	local k v
	while IFS='=' read -r k v; do
		[[ -z $k || $k == \#* ]] && continue
		ST[$k]=$v
	done < $STATE
}
state_save() {
	local k
	{
		print "# Progress of setup.zsh. Delete a line to redo that step's check, or the file to start over."
		for k in ${(ko)ST}; do print -r -- "$k=${ST[$k]}"; done
	} > $STATE.tmp && mv $STATE.tmp $STATE
}
state_set()   { ST[$1]=${2:-$(date '+%Y-%m-%d %H:%M')}; state_save }
state_unset() { unset "ST[$1]"; state_save }
state_has()   { (( ${+ST[$1]} )) }

# --- Settings from the repo ------------------------------------------------------
installer_setting() { # NAME default -> value from installer/config.env, config.local.env
	local v= f x
	for f in $INSTALLER/config.env $INSTALLER/config.local.env; do
		[[ -f $f ]] || continue
		x=$(sed -n "s/^$1=//p" "$f" | tail -n 1)
		[[ -n $x ]] && v=$x
	done
	print -r -- "${v:-$2}"
}
ADMIN_USER=$(installer_setting ADMIN_USER brian)
GITHUB_KEYS_USER=$(installer_setting GITHUB_KEYS_USER devinsba)

yaml_get() { # file key -> value of a top-level "key: value" line, quotes and comment removed
	sed -n "s/^$2:[[:space:]]*//p" "$1" | head -n 1 | sed -e 's/[[:space:]]*#.*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/"
}
yaml_set() { # file key value -> replaces the first top-level "key:" line
	local f=$1 key=$2 val=$3
	grep -q "^$key:" "$f" || { err "no $key in ${f#$REPO/}"; return 1 }
	awk -v k="$key" -v v="$val" 'done != 1 && index($0, k ":") == 1 { print k ": " v; done = 1; next } { print }' "$f" > "$f.tmp" &&
		mv "$f.tmp" "$f"
}
yaml_quote() { # value -> "value", for strings YAML could misread
	print -r -- "\"${${1//\\/\\\\}//\"/\\\"}\""
}

last_line() { local -a l=( "${(@f)1}" ); print -r -- "${l[-1]-}" }

newest_iso() { local -a f=( $INSTALLER/out/homelab-*.iso(N.om) ); print -r -- "${f[1]-}" }

# Inventory reads go through Ansible, so hand edits are understood too.
inv_hosts() { # group -> host names, in inventory order
	(( $+commands[ansible] )) || return 0
	(cd $REPO && ansible "$1" --list-hosts 2>/dev/null) | sed 1d | awk 'NF { print $1 }'
}
inv_var() { # host var -> value
	(cd $REPO && ansible-inventory --host "$1" 2>/dev/null) |
		sed -n "s/^[[:space:]]*\"$2\": \"\\(.*\\)\",\{0,1\}\$/\\1/p" | head -n 1
}

ip_ok() { # dotted quad?
	[[ $1 =~ '^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$' ]] || return 1
	local o
	for o in $match; do (( o <= 255 )) || return 1; done
}
answers_ping() { # ip -> 0 if something answers
	if [[ $(uname -s) == Darwin ]]; then
		ping -c 1 -t 1 "$1" >/dev/null 2>&1
	else
		ping -c 1 -W 1 "$1" >/dev/null 2>&1
	fi
}

# --- Tools ---------------------------------------------------------------------
ansible_version() {
	(( $+commands[ansible-playbook] )) || return 0
	ansible-playbook --version 2>/dev/null | sed -n '1s/.*core \([0-9][0-9.]*\).*/\1/p'
}
op_version() { (( $+commands[op] )) && op --version 2>/dev/null | head -n 1 }

tool_ok() {
	local v
	case $1 in
		docker)  (( $+commands[docker] )) ;;
		ansible) v=$(ansible_version); [[ -n $v ]] && is-at-least 2.15 $v ;;
		op)      v=$(op_version); [[ $v == 2.* ]] ;;
		kubectl) (( $+commands[kubectl] )) ;;
	esac
}

need_brew() {
	(( $+commands[brew] )) && return 0
	say "Installing this uses Homebrew (https://brew.sh), which isn't on your Mac yet."
	say "Its installer is a script from Homebrew's GitHub that asks for your Mac password."
	if confirm "Install Homebrew now?"; then
		run /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)" || return 1
		local b
		for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do
			[[ -x $b ]] && { eval "$($b shellenv)"; break }
		done
		rehash
		(( $+commands[brew] ))
	else
		say "Skipped. You can install it yourself from https://brew.sh and run this again."
		return 1
	fi
}

brew_install() { # description brew-args...
	local what=$1; shift
	need_brew || return 1
	confirm "Install $what with 'brew install $*'?" y || { say "Skipped."; return 1 }
	run brew install "$@" || return 1
	rehash
}

install_docker() {
	say "Docker is only needed to build the installer image (step 2), in a Debian container."
	say "Pick one to install:"
	say "  1) OrbStack       small and fast, free for personal use (brew install --cask orbstack)"
	say "  2) Colima         free and open source, command line only (brew install colima docker)"
	say "  3) Docker Desktop install it yourself from https://www.docker.com/products/docker-desktop/"
	say "  4) Skip"
	local c
	ask c "Which?" 4 || return 1
	case $c in
		1) brew_install "OrbStack" --cask orbstack && run open -a OrbStack ;;
		2) brew_install "Colima and the Docker command" colima docker ;;
		3) say "Install Docker Desktop, start it once, then run this again."; return 1 ;;
		*) say "Skipped."; return 1 ;;
	esac
}

install_ansible() {
	local v=$(ansible_version)
	if [[ -n $v ]]; then
		say "Ansible $v is installed, but this repo needs ansible-core 2.15 or newer."
		if (( $+commands[pipx] )) && pipx list 2>/dev/null | grep -q 'ansible-core'; then
			confirm "Upgrade it with 'pipx upgrade ansible-core'?" y && run pipx upgrade ansible-core
		else
			say "Upgrade it the way you installed it (for example 'brew upgrade ansible'), then run this again."
			return 1
		fi
	else
		say "Ansible runs the playbooks that build the cluster. It's installed with pipx, a Python app installer."
		if ! (( $+commands[pipx] )); then
			brew_install "pipx" pipx || return 1
		fi
		confirm "Install Ansible with 'pipx install ansible-core'?" y || { say "Skipped."; return 1 }
		run pipx install ansible-core || return 1
		path=($path $HOME/.local/bin)
		say "If 'ansible' isn't found in new terminal windows, run 'pipx ensurepath' once."
	fi
	rehash
}

install_op() {
	say "The 1Password CLI keeps the cluster's join token in 1Password instead of this repo."
	brew_install "the 1Password CLI" --cask 1password-cli || return 1
	if [[ ! -d /Applications/1Password.app ]]; then
		say "The CLI unlocks through the 1Password app, which isn't in /Applications."
		brew_install "the 1Password app" --cask 1password
	fi
}

install_kubectl() {
	say "kubectl is how you talk to the cluster once it's up."
	brew_install "kubectl" kubectl
}

check_ssh_keys() {
	local -a mine gh
	local line k found=
	if ssh-add -L >/dev/null 2>&1; then mine=( ${(f)"$(ssh-add -L)"} ); fi
	for k in $HOME/.ssh/*.pub(N); do mine+=( "$(<$k)" ); done
	if (( ! ${#mine} )); then
		bad "No SSH key on this Mac. The nodes only accept SSH keys, from github.com/$GITHUB_KEYS_USER."
		if confirm "Make one now with 'ssh-keygen -t ed25519'? It asks for an optional passphrase." y; then
			run ssh-keygen -t ed25519 -f $HOME/.ssh/id_ed25519 || return 1
			say "Now add it to GitHub so the installer can bake it in:"
			say "  pbcopy < ~/.ssh/id_ed25519.pub     (copies it)"
			say "  then paste it at https://github.com/settings/ssh/new"
			pause "Press Enter once it's on GitHub."
			mine=( "$(<$HOME/.ssh/id_ed25519.pub)" )
		else
			return 1
		fi
	fi
	gh=( ${(f)"$(curl -fsSL --max-time 10 "https://github.com/$GITHUB_KEYS_USER.keys" 2>/dev/null)"} )
	if (( ! ${#gh} )); then
		warn "Couldn't read your keys from github.com/$GITHUB_KEYS_USER.keys, so I can't check them."
		return 0
	fi
	for line in $mine; do
		k=${(j: :)${${(z)line}[1,2]}}
		[[ -n $k ]] && (( ${gh[(I)${(b)k}*]} )) && { found=$line; break }
	done
	if [[ -n $found ]]; then
		ok "Your SSH key (${${(z)found}[3]:-${${(z)found}[1]}}) is on github.com/$GITHUB_KEYS_USER, so the nodes will let you in."
	else
		warn "None of this Mac's SSH keys is on github.com/$GITHUB_KEYS_USER, and the nodes only accept those."
		warn "Add one at https://github.com/settings/ssh/new before you build the image."
	fi
}

step_tools_done() {
	tool_ok ansible && tool_ok op && tool_ok kubectl && { tool_ok docker || [[ -n $(newest_iso) ]] }
}
step_tools_detail() {
	local -a miss=()
	local t
	for t in docker ansible op kubectl; do tool_ok $t || miss+=($t); done
	(( ${#miss} )) && print -r -- "missing: ${(j:, :)miss}"
}
step_tools() {
	say "Checking what's installed:"
	local t v
	tool_ok docker  && ok "Docker $(docker --version 2>/dev/null | sed -n 's/^Docker version \([^,]*\).*/\1/p')" || bad "Docker (builds the installer image)"
	tool_ok ansible && ok "Ansible $(ansible_version)" || bad "Ansible 2.15 or newer (runs the playbooks)"
	tool_ok op      && ok "1Password CLI $(op_version)" || bad "1Password CLI, version 2 (holds the join token)"
	tool_ok kubectl && ok "kubectl" || bad "kubectl (talks to the cluster)"
	print
	for t in docker ansible op kubectl; do
		tool_ok $t && continue
		print -r -- "${B}$t${N}"
		install_$t
		print
	done
	check_ssh_keys
	print
	step_tools_done
}

# --- Installer image -------------------------------------------------------------
iso_stale() { # iso -> prints the first input that's newer than it
	local f
	for f in $INSTALLER/{config.env,config.local.env,build.sh}(N) $INSTALLER/templates/*(N) $INSTALLER/files/*(N); do
		[[ $f -nt $1 ]] && { print -r -- "${f#$INSTALLER/}"; return 0 }
	done
	return 1
}

docker_up() {
	docker info >/dev/null 2>&1 && return 0
	say "Docker is installed but not running."
	local -a start=()
	if [[ -d /Applications/OrbStack.app ]]; then start=(open -a OrbStack)
	elif [[ -d /Applications/Docker.app ]]; then start=(open -a Docker)
	elif (( $+commands[colima] )); then start=(colima start)
	fi
	if (( ${#start} )) && confirm "Start it with '${start[*]}'?" y; then
		run $start || return 1
		local i
		print -n "Waiting for Docker"
		for (( i = 0; i < 60; i++ )); do
			docker info >/dev/null 2>&1 && { print " ready."; return 0 }
			print -n .; sleep 2
		done
		print
	fi
	err "Docker isn't answering. Start Docker (or OrbStack, or 'colima start') and try again."
	return 1
}

step_image_done() { [[ -n $(newest_iso) ]] }
step_image_detail() {
	local iso=$(newest_iso) s
	[[ -n $iso ]] || return 0
	print -rn -- "${iso:t}"
	s=$(iso_stale $iso) && print -rn -- ", older than your change to $s"
	print
}
step_image() {
	local iso=$(newest_iso) s
	if [[ -n $iso ]]; then
		say "You already have ${iso:t}, built $(zstat -F '%b %e at %H:%M' +mtime -- $iso 2>/dev/null)."
		if s=$(iso_stale $iso); then
			warn "$s changed after it was built, so it doesn't have that change."
			confirm "Rebuild it?" y || return 0
		else
			say "Rebuild it if you've added or removed an SSH key on GitHub since, since keys are baked in."
			confirm "Rebuild it?" n || return 0
		fi
	else
		say "This builds a Debian installer that sets up a machine with no keyboard or answers:"
		say "user $ADMIN_USER, your SSH keys from github.com/$GITHUB_KEYS_USER, passwordless sudo,"
		say "hostname node-xxxxxx from its MAC address. See installer/README.md for the details."
		say "The first build downloads the Debian netinst image (about 750 MB) into installer/cache."
		confirm "Build it now?" y || return 1
	fi
	tool_ok docker || { err "Docker isn't installed; run step 1 (tools) first."; return 1 }
	docker_up || return 1
	run $INSTALLER/build-in-docker.zsh || { err "The build failed; its output above says why."; return 1 }
	iso=$(newest_iso)
	[[ -n $iso ]] || { err "The build finished but no image is in installer/out."; return 1 }
	ok "Built ${iso:t}."
	state_unset usb_written  # the stick has the old image now
}

# --- USB stick -------------------------------------------------------------------
step_usb_done() { state_has usb_written }
step_usb_detail() { state_has usb_written && print -r -- "written ${ST[usb_written]}" }
step_usb() {
	local iso=$(newest_iso)
	[[ -n $iso ]] || { err "No image yet; run step 2 (image) first."; return 1 }
	say "Plug in a USB stick of 1 GB or more. Everything on it is erased."
	say "One stick installs every machine: you move it from one to the next."
	say "write-usb.zsh lists only external drives and asks you to type the drive's name before it writes."
	confirm "Write ${iso:t} to a stick now?" y || return 1
	run $INSTALLER/write-usb.zsh "$iso" || return 1
	state_set usb_written
}

# --- Installing the machines -----------------------------------------------------
step_install_done() { state_has installed }
step_install_detail() { state_has installed && print -r -- "${ST[expected_nodes]:-?} machine(s), ${ST[installed]}" }
step_install() {
	say "${R}Booting the stick erases the first internal disk of that machine, without asking.${N}"
	say "For each machine:"
	say "  1. Plug in the stick and a network cable (it needs internet; Wi-Fi isn't set up)."
	say "  2. Turn it on and boot from the stick (often F12, F11 or Esc at power-on)."
	say "     Secure Boot can stay on. After 10 seconds the install starts by itself."
	say "  3. Walk away. When it powers itself off (10 to 20 minutes), it's done."
	say "  4. Pull the stick out and turn the machine back on."
	say "You can do them one after another with the same stick."
	print
	local n
	while true; do
		ask n "How many machines are you installing?" "${ST[expected_nodes]-}" || return 1
		[[ $n == <1-> ]] && break
		say "Please give a number."
	done
	ST[expected_nodes]=$n
	state_save
	print
	pause "Press Enter once all $n have been installed and turned back on."
	state_set installed
}

# --- Finding the nodes and writing the inventory ---------------------------------
typeset -a F_NAMES F_IPS F_MACS PICKS  # what discovery found, and the picks

discover() { # [extra discover-nodes args] -> fills F_*; output shown as it runs
	local tmp=$(mktemp "${TMPDIR:-/tmp}/setup-discover.XXXXXX") rc=0 cur= l
	F_NAMES=() F_IPS=() F_MACS=()
	run $INSTALLER/discover-nodes.zsh --yaml "$@" | tee $tmp || rc=$?
	while IFS= read -r l; do
		if [[ $l =~ '^        ([A-Za-z0-9][A-Za-z0-9.-]*):$' ]]; then
			cur=$match[1]
		elif [[ -n $cur && $l =~ '^          ansible_host: ([^ ]+)$' ]]; then
			F_NAMES+=($cur) F_IPS+=($match[1])
			F_MACS+=("$(awk -v n=$cur '$1 == n { print $3; exit }' $tmp)")
			cur=
		fi
	done < $tmp
	rm -f $tmp
	return $rc
}

write_inventory() { # user servers... -- agents... (each "name ip")
	local user=$1; shift
	local -a servers=() agents=()
	while (( $# )) && [[ $1 != -- ]]; do servers+=("$1"); shift; done
	[[ ${1-} == -- ]] && shift
	agents=("$@")
	local e
	{
		print -r -- '---'
		print -r -- '# Homelab inventory, written by setup.zsh (step 5). Edit it by hand if you like;'
		print -r -- '# setup.zsh reads it back through Ansible.'
		print -r -- '#'
		print -r -- '#   k3s_server  control-plane nodes. Keep an odd number (1, 3 or 5) for etcd'
		print -r -- '#               quorum. The FIRST one listed bootstraps the cluster: if you'
		print -r -- '#               ever rebuild it, move it to the end first.'
		print -r -- '#   k3s_agent   worker nodes. Add more any time (README, "Adding an agent node").'
		print -r -- 'k3s_cluster:'
		print -r -- '  vars:'
		print -r -- "    ansible_user: $user"
		print -r -- '  children:'
		print -r -- '    k3s_server:'
		print -r -- '      hosts:'
		for e in $servers; do
			print -r -- "        ${e%% *}:"
			print -r -- "          ansible_host: ${e#* }"
		done
		print -r -- '    k3s_agent:'
		if (( ${#agents} )); then
			print -r -- '      hosts:'
			for e in $agents; do
				print -r -- "        ${e%% *}:"
				print -r -- "          ansible_host: ${e#* }"
			done
		else
			print -r -- '      hosts: {}'
		fi
	}
}

parse_picks() { # count answer -> sets PICKS (unique numbers in 1..count, in order) or fails
	local n=$1 w
	PICKS=()
	for w in ${=2//,/ }; do
		[[ $w == <1-> ]] && (( w <= n )) || return 1
		(( ${PICKS[(Ie)$w]} )) && return 1
		PICKS+=($w)
	done
	(( ${#PICKS} ))
}

step_nodes_done() { [[ -f $INV ]] && ! grep -q CHANGE_ME $INV }
step_nodes_detail() {
	step_nodes_done || return 0
	local -a s=( $(inv_hosts k3s_server) ) a=( $(inv_hosts k3s_agent) )
	print -r -- "${#s} server(s), ${#a} agent(s) in hosts.yml"
}
step_nodes() {
	local -a extra=() old_servers=() old_agents=()
	local c i built=false
	state_has cluster_built && built=true
	if step_nodes_done; then
		old_servers=( $(inv_hosts k3s_server) ) old_agents=( $(inv_hosts k3s_agent) )
		say "hosts.yml already lists:"
		say "  servers: ${(j:, :)old_servers:-none}"
		say "  agents:  ${(j:, :)old_agents:-none}"
		print
	fi
	say "Looking for installed machines on your network. This logs in to each one with your SSH key"
	say "and reads its name; it changes nothing on them."
	print
	while true; do
		discover $extra
		print
		local want=${ST[expected_nodes]:-0}
		if (( ${#F_NAMES} == 0 )); then
			say "No nodes found. A machine can take a minute or two after power-on before SSH answers."
			say "  r) look again   s) look on a different subnet   q) stop here"
			ask c "Choose:" r || return 1
		elif (( want > ${#F_NAMES} )); then
			say "Found ${#F_NAMES} of the $want machine(s) you installed."
			say "  r) look again   s) look on a different subnet   c) carry on with these   q) stop here"
			ask c "Choose:" r || return 1
		else
			break
		fi
		case $c in
			r) ;;
			s) local sn; ask sn "Subnet to look on, e.g. 192.168.1.0/24:" || return 1; extra=(-s $sn) ;;
			c) (( ${#F_NAMES} )) && break ;;
			*) return 1 ;;
		esac
	done

	local -a servers=() agents=()
	if [[ $built == true ]]; then
		# The cluster exists: its servers stay as they are, new machines become agents.
		say "The cluster is already built, so its servers stay as they are."
		local -a new=()
		local h
		for (( i = 1; i <= ${#F_NAMES}; i++ )); do
			(( ${old_servers[(Ie)${F_NAMES[i]}]} + ${old_agents[(Ie)${F_NAMES[i]}]} )) || new+=($i)
		done
		if (( ! ${#new} )); then
			ok "Every machine found is already in hosts.yml."
			return 0
		fi
		say "New machines:"
		for i in $new; do say "  ${F_NAMES[i]}  ${F_IPS[i]}"; done
		confirm "Add them to hosts.yml as agents?" y || return 1
		for h in $old_servers; do servers+=("$h $(inv_var $h ansible_host)"); done
		for h in $old_agents; do agents+=("$h $(inv_var $h ansible_host)"); done
		for i in $new; do agents+=("${F_NAMES[i]} ${F_IPS[i]}"); done
	else
		local n=${#F_NAMES} def
		say "Servers run the control plane and etcd; agents only run workloads (servers run them too)."
		say "Three servers keep the cluster up when any one of them is down."
		print
		for (( i = 1; i <= n; i++ )); do
			say "  $i) ${F_NAMES[i]}  ${F_IPS[i]}  ${F_MACS[i]:--}"
		done
		print
		if (( n == 1 )); then
			say "With one machine it's a single server, not highly available. You can add agents later."
			PICKS=(1)
		elif (( n == 2 )); then
			say "With two machines: one server and one agent (two servers can't keep etcd quorum)."
			while true; do
				ask c "Which one is the server?" 1 || return 1
				parse_picks $n $c && (( ${#PICKS} == 1 )) && break
				say "Give one number from the list."
			done
		else
			def="1 2 3"
			while true; do
				ask c "Which should be servers? Numbers, an odd count; the first one bootstraps the cluster:" $def || return 1
				if parse_picks $n $c && (( ${#PICKS} % 2 == 1 )); then
					(( ${#PICKS} == 1 )) && warn "One server isn't highly available."
					break
				fi
				say "Give an odd number (1, 3 or 5) of different numbers from the list."
			done
		fi
		for i in $PICKS; do servers+=("${F_NAMES[i]} ${F_IPS[i]}"); done
		for (( i = 1; i <= n; i++ )); do
			(( ${PICKS[(Ie)$i]} )) || agents+=("${F_NAMES[i]} ${F_IPS[i]}")
		done
	fi

	local new_inv=$(write_inventory $ADMIN_USER $servers -- $agents)
	print
	say "This goes in inventory/homelab/hosts.yml:"
	print -r -- "$new_inv" | sed 's/^/    /'
	print
	if [[ -f $INV ]] && [[ $new_inv == "$(<$INV)" ]]; then
		ok "hosts.yml already says exactly this."
	else
		confirm "Write it? (the current file is kept as hosts.yml.bak)" y || return 1
		[[ -f $INV ]] && cp $INV $INV.bak
		print -r -- "$new_inv" > $INV
		state_unset reach_ok
		ok "Wrote hosts.yml."
	fi
	print
	say "Give each of these a DHCP reservation in your router, so its address never changes"
	say "(etcd and the inventory both expect the same IPs after a reboot):"
	for (( i = 1; i <= ${#F_NAMES}; i++ )); do
		say "  ${F_NAMES[i]}  ${F_IPS[i]}  ${F_MACS[i]:--}"
	done
	pause "Press Enter to go on (you can do the reservations later, before the next reboot)."
}

# --- The API virtual IP ----------------------------------------------------------
step_vip_done() { [[ -n $(yaml_get $ALLVARS k3s_api_vip) && $(yaml_get $ALLVARS k3s_api_vip) != CHANGE_ME ]] }
step_vip_detail() { step_vip_done && print -r -- "$(yaml_get $ALLVARS k3s_api_vip)" }
step_vip() {
	local cur=$(yaml_get $ALLVARS k3s_api_vip) vip h ip
	[[ $cur == CHANGE_ME ]] && cur=
	local -a sips=()
	for h in $(inv_hosts k3s_server); do
		ip=$(inv_var $h ansible_host)
		[[ -n $ip && $ip != CHANGE_ME ]] && sips+=($ip)
	done
	(( ${#sips} )) || { err "No servers in hosts.yml yet; run step 5 (nodes) first."; return 1 }
	local -a nodeips=( $sips )
	for h in $(inv_hosts k3s_agent); do nodeips+=( "$(inv_var $h ansible_host)" ); done
	say "The Kubernetes API gets one extra IP address that moves to a healthy server if one goes down."
	say "Your Mac and every node use it. Pick an address that:"
	say "  - is on the same network as the servers (${(j:, :)sips})"
	say "  - nothing uses now, and"
	say "  - is outside your router's DHCP range, so it never hands it out."
	say "Your Mac reaches it as $(yaml_get $ALLVARS k3s_api_mdns_name) too (Bonjour)."
	print
	while true; do
		ask vip "API address:" "$cur" || return 1
		if ! ip_ok "$vip"; then say "That isn't an IPv4 address like 192.168.1.250."; continue; fi
		if (( ${nodeips[(Ie)$vip]} )); then
			say "$vip is one of your nodes. Pick an unused address."; continue
		fi
		if [[ ${vip%.*} != ${sips[1]%.*} ]]; then
			warn "$vip isn't in the same /24 as ${sips[1]}."
			confirm "Use it anyway? (fine if your network is bigger than a /24)" n || continue
		fi
		if ! { state_has cluster_built && [[ $vip == $cur ]] } && answers_ping $vip; then
			say "Something already answers at $vip. Pick an unused address."; continue
		fi
		break
	done
	if [[ $vip == $cur ]]; then
		ok "k3s_api_vip is already $vip."
		return 0
	fi
	if state_has cluster_built; then
		warn "The cluster is already built with $cur. Changing it means re-running step 9,"
		warn "and the API certificate only gets the new address after k3s restarts."
		confirm "Change it to $vip anyway?" n || return 1
	fi
	yaml_set $ALLVARS k3s_api_vip $vip || return 1
	ok "Set k3s_api_vip: $vip in group_vars/all/main.yml."
}

# --- 1Password -----------------------------------------------------------------
op_acct_args() { # -> --account X when one is set
	local a=$(yaml_get $ALLVARS k3s_token_op_account)
	[[ -n $a ]] && print -r -- "--account"$'\n'"$a"
}

step_op_done() { state_has op_ok }
step_op_detail() { state_has op_ok && print -r -- "vault $(yaml_get $ALLVARS k3s_token_op_vault)" }
step_op() {
	tool_ok op || { err "The 1Password CLI isn't installed; run step 1 (tools) first."; return 1 }
	say "Every node joins the cluster with one shared secret token. Ansible keeps it in 1Password:"
	say "it creates a Password item named $(yaml_get $ALLVARS k3s_token_op_item) on the first run and reads it after."
	say "1Password may ask you to approve the CLI each time it's used."
	print

	# Signed in, through the app?
	local -a accts=()
	local c
	while true; do
		accts=( ${(f)"$(op account list 2>/dev/null | sed 1d | awk 'NF')"} )
		(( ${#accts} )) && break
		bad "The 1Password CLI isn't connected to an account yet."
		say "In the 1Password app: Settings > Developer > turn on 'Integrate with 1Password CLI'."
		say "(Or run 'op account add' to sign in without the app.)"
		[[ -d /Applications/1Password.app ]] && confirm "Open 1Password now?" y && run open -a 1Password
		pause "Press Enter once that's on." || return 1
		accts=( ${(f)"$(op account list 2>/dev/null | sed 1d | awk 'NF')"} )
		(( ${#accts} )) && break
		confirm "Still not connected. Try again?" y || return 1
	done

	if (( ${#accts} > 1 )); then
		say "The CLI is signed in to more than one 1Password account:"
		local i cur=$(yaml_get $ALLVARS k3s_token_op_account) def=1
		for (( i = 1; i <= ${#accts}; i++ )); do
			say "  $i) ${accts[i]}"
			[[ -n $cur && ${${(z)accts[i]}[1]} == $cur ]] && def=$i
		done
		while true; do
			ask c "Which one holds the token?" $def || return 1
			[[ $c == <1-> ]] && (( c <= ${#accts} )) && break
		done
		local url=${${(z)accts[c]}[1]}
		if [[ $url != $cur ]]; then
			yaml_set $ALLVARS k3s_token_op_account "$(yaml_quote $url)" || return 1
			ok "Set k3s_token_op_account to $url."
		fi
	else
		ok "1Password CLI is connected (${${(z)accts[1]}[2]:-${accts[1]}})."
	fi

	local vault=$(yaml_get $ALLVARS k3s_token_op_vault) out
	local -a acct=( ${(f)"$(op_acct_args)"} )
	while true; do
		say "Checking the \"$vault\" vault (1Password may ask you to approve)..."
		if out=$(op $acct vault get "$vault" 2>&1); then
			ok "The \"$vault\" vault is there."
			break
		fi
		bad "Couldn't open the \"$vault\" vault: $(last_line "${out:-no reason given}")"
		say "Your vaults:"
		op $acct vault list 2>/dev/null | sed 's/^/    /'
		say "  c) create a vault named \"$vault\"   o) use another vault   r) check again   q) stop here"
		ask c "Choose:" c || return 1
		case $c in
			c)
				confirm "Create a 1Password vault named \"$vault\"?" y || continue
				run op $acct vault create "$vault" || continue
				;;
			o)
				local nv
				ask nv "Vault name (no / in it):" || return 1
				[[ -n $nv && $nv != */* ]] || { say "That name won't work."; continue }
				vault=$nv
				yaml_set $ALLVARS k3s_token_op_vault "$(yaml_quote $vault)" || return 1
				ok "Set k3s_token_op_vault to $vault."
				;;
			r) ;;
			*) return 1 ;;
		esac
	done

	local item=$(yaml_get $ALLVARS k3s_token_op_item)
	if op $acct item get "$item" --vault "$vault" --format json >/dev/null 2>&1; then
		ok "\"$item\" is already in that vault; the playbook will use it."
	else
		ok "No \"$item\" item yet; the playbook creates it on its first run."
	fi
	state_set op_ok
}

# --- Reaching the nodes ----------------------------------------------------------
ssh_check() { # user addr -> prints ok|unknown|changed|other:<reason>
	local err rc=0
	err=$(ssh -n -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=5 \
		-o PreferredAuthentications=publickey -o LogLevel=ERROR -l "$1" "$2" true 2>&1 >/dev/null) || rc=$?
	if (( rc == 0 )); then print ok
	elif [[ $err == *"IDENTIFICATION HAS CHANGED"* ]]; then print changed
	elif [[ $err == *"Host key verification failed"* || $err == *"host key is known"* ]]; then print unknown
	else print -r -- "other:$(last_line "${err:-ssh failed}")"
	fi
}

step_reach_done() { state_has reach_ok }
step_reach_detail() { state_has reach_ok && print -r -- "checked ${ST[reach_ok]}" }
step_reach() {
	step_nodes_done || { err "hosts.yml isn't filled in yet; run step 5 (nodes) first."; return 1 }
	local -a hosts=( $(inv_hosts k3s_cluster) )
	(( ${#hosts} )) || { err "Ansible can't read any hosts from hosts.yml."; return 1 }
	local h addr user st
	local -a unknown=() changed=() broken=()
	say "Checking each node's SSH login:"
	for h in $hosts; do
		addr=$(inv_var $h ansible_host); user=$(inv_var $h ansible_user)
		st=$(ssh_check ${user:-$ADMIN_USER} ${addr:-$h})
		case $st in
			ok)      ok "$h ($addr)" ;;
			unknown) warn "$h ($addr): this Mac hasn't seen its SSH host key before"; unknown+=($addr) ;;
			changed) warn "$h ($addr): its SSH host key changed (normal after a reinstall)"; changed+=($addr) ;;
			*)       bad "$h ($addr): ${st#other:}"; broken+=($h) ;;
		esac
	done
	if (( ${#broken} )); then
		print
		say "Fix those first: is the machine on, is the address right in hosts.yml, and is your SSH key"
		say "loaded (ssh-add -l)? Then run this step again."
		return 1
	fi
	if (( ${#unknown} + ${#changed} )); then
		local tmp=$(mktemp "${TMPDIR:-/tmp}/setup-keys.XXXXXX") a keys
		print
		say "Their host keys, read over your network just now:"
		for a in $unknown $changed; do
			keys=$(ssh-keyscan -T 5 "$a" 2>/dev/null)
			[[ -n $keys ]] || { bad "$a didn't send a host key."; rm -f $tmp; return 1 }
			print -r -- "$keys" >> $tmp
			print -r -- "$keys" > $tmp.one
			ssh-keygen -lf $tmp.one 2>/dev/null | awk -v a="$a" '/ED25519/ { print "    " a "  " $2 }'
		done
		rm -f $tmp.one
		say "Ansible won't connect until this Mac trusts them. They're the machines you just installed,"
		say "on your own network, so trusting them as read here is normally fine."
		(( ${#changed} )) && say "For ${(j:, :)changed}, the old keys are removed first (ssh-keygen -R keeps a .old copy)."
		if ! confirm "Add these keys to ~/.ssh/known_hosts?" y; then rm -f $tmp; return 1; fi
		for a in $changed; do ssh-keygen -f $HOME/.ssh/known_hosts -R "$a" >/dev/null 2>&1; done
		mkdir -p $HOME/.ssh && chmod 700 $HOME/.ssh
		cat $tmp >> $HOME/.ssh/known_hosts
		chmod 600 $HOME/.ssh/known_hosts
		rm -f $tmp
		ok "Saved."
	fi
	print
	say "Checking Ansible can log in and use sudo everywhere:"
	(cd $REPO && run ansible k3s_cluster -b -m ansible.builtin.ping) || {
		err "Ansible couldn't reach every node; its output above says which and why."
		return 1
	}
	state_set reach_ok
}

# --- Building the cluster --------------------------------------------------------
step_cluster_done() { state_has cluster_built && [[ -f $KCFG ]] }
step_cluster_detail() { state_has cluster_built && print -r -- "built ${ST[cluster_built]}" }
step_cluster() {
	local -a need=()
	step_nodes_done || need+=("5 (nodes)")
	step_vip_done || need+=("6 (vip)")
	step_op_done || need+=("7 (op)")
	step_reach_done || need+=("8 (reach)")
	if (( ${#need} )); then
		err "These steps come first: ${(j:, :)need}."
		return 1
	fi
	say "This runs playbooks/site.yml. In order, it:"
	say "  - reads the join token from 1Password (making it the first time; approve in 1Password if asked)"
	say "  - prepares every node (packages, kernel modules, swap off)"
	say "  - installs the servers one at a time; the first starts the cluster and kube-vip's address"
	say "  - advertises $(yaml_get $ALLVARS k3s_api_mdns_name) over Bonjour from whichever server holds that address"
	say "  - joins the agents, and saves an admin kubeconfig to ./kubeconfig"
	say "It's safe to run again later; it only changes what's different."
	state_has cluster_built && say "The cluster was built ${ST[cluster_built]}; running it again picks up new nodes and changed settings."
	print
	confirm "Run it now?" y || return 1
	(cd $REPO && run ansible-playbook playbooks/site.yml) || {
		err "The playbook stopped; the failed task above says why. Fix that and run this step again."
		return 1
	}
	[[ -f $KCFG ]] || { err "The playbook finished but didn't write ./kubeconfig."; return 1 }
	state_set cluster_built
	state_unset kubectl_ok
}

# --- kubectl -------------------------------------------------------------------
step_kubectl_done() { state_has kubectl_ok }
step_kubectl_detail() { state_has kubectl_ok && print -r -- "${ST[kubectl_ok]}" }
step_kubectl() {
	[[ -f $KCFG ]] || { err "No ./kubeconfig yet; run step 9 (cluster) first."; return 1 }
	tool_ok kubectl || { err "kubectl isn't installed; run step 1 (tools) first."; return 1 }
	local server=$(sed -n 's/^[[:space:]]*server:[[:space:]]*//p' $KCFG | head -n 1)
	local ctx=$(sed -n 's/^current-context:[[:space:]]*//p' $KCFG | head -n 1)
	say "Talking to the cluster at $server:"
	if ! (KUBECONFIG=$KCFG run kubectl get nodes -o wide); then
		print
		local host=${${server#https://}%:*}
		bad "kubectl couldn't reach the API."
		if [[ $host == *.local ]]; then
			say "Check your Mac resolves $host: 'dns-sd -G v4 $host' (Ctrl-C to stop) should show"
			say "the API address. If it doesn't, check the servers are up and on the same network as this Mac."
		fi
		return 1
	fi
	print
	say "How would you like to use it from now on?"
	say "  1) Add it to ~/.kube/config as context \"$ctx\" and switch to it (your current file is backed up)"
	say "  2) Leave ~/.kube/config alone; I'll show the line to point kubectl at ./kubeconfig"
	local c
	ask c "Choose:" 1 || return 1
	if [[ $c == 1 ]]; then
		local kc=$HOME/.kube/config
		if [[ -f $kc ]]; then
			if KUBECONFIG=$kc kubectl config get-contexts -o name 2>/dev/null | grep -qx -- "$ctx"; then
				warn "~/.kube/config already has a \"$ctx\" context; it's replaced with this cluster's."
				confirm "Go ahead?" y || return 1
			fi
			local bak=$kc.bak-$(date +%Y%m%d-%H%M%S)
			cp $kc $bak
			# The first file wins where both have an entry of the same name.
			KUBECONFIG=$KCFG:$bak kubectl config view --flatten > $kc.tmp || { rm -f $kc.tmp; return 1 }
			mv $kc.tmp $kc
			chmod 600 $kc
			ok "Added to ~/.kube/config (the old one is ${bak/#$HOME/~})."
		else
			mkdir -p $HOME/.kube
			cp $KCFG $kc && chmod 600 $kc
			ok "Copied to ~/.kube/config."
		fi
		KUBECONFIG=$kc kubectl config use-context "$ctx" >/dev/null && ok "kubectl now uses \"$ctx\" by default."
		say "Switch back and forth with 'kubectl config use-context <name>'."
	else
		say "Run this in each terminal you want kubectl to use the cluster in:"
		say "  export KUBECONFIG=$KCFG"
	fi
	state_set kubectl_ok
}

# --- Steps and the menu ------------------------------------------------------------
STEPS=(tools image usb install nodes vip op reach cluster kubectl)
typeset -A TITLES=(
	tools   "Get the tools your Mac needs"
	image   "Build the installer image"
	usb     "Write the image to a USB stick"
	install "Install Debian on each machine"
	nodes   "Find the machines, pick servers and agents"
	vip     "Choose the cluster's API address"
	op      "Set up 1Password for the join token"
	reach   "Check Ansible can reach every node"
	cluster "Build the k3s cluster"
	kubectl "Use the cluster from your Mac"
)

step_index() { # name or number -> number
	local s=$1
	if [[ $s == <1-> ]] && (( s <= ${#STEPS} )); then print $s; return 0; fi
	local i=${STEPS[(Ie)$s]}
	(( i )) && { print $i; return 0 }
	return 1
}

first_open() {
	local i
	for (( i = 1; i <= ${#STEPS}; i++ )); do
		step_${STEPS[i]}_done || { print $i; return 0 }
	done
	print 0
}

show_status() {
	local i s d mark
	print
	print -r -- "${B}Homelab setup${N}"
	for (( i = 1; i <= ${#STEPS}; i++ )); do
		s=${STEPS[i]}
		if ! step_${s}_done; then mark="${D}·${N}"
		elif [[ $s == image ]] && iso_stale $(newest_iso) >/dev/null; then mark="${Y}!${N}"
		else mark="${G}✓${N}"
		fi
		d=$(step_${s}_detail 2>/dev/null)
		printf '  %s %2d  %-8s %s%s\n' "$mark" $i $s "${TITLES[$s]}" "${d:+  ${D}($d)${N}}"
	done
}

run_step() { # number -> step's status
	local i=$1 s=${STEPS[$1]}
	title "Step $i of ${#STEPS}: ${TITLES[$s]}"
	if step_$s; then
		state_load
		return 0
	fi
	state_load
	print
	warn "Step $i ($s) didn't finish. Run ./setup.zsh again when you're ready; it picks up here."
	return 1
}

usage() {
	print -r -- 'Usage: ./setup.zsh [status | STEP]

  (nothing)   show where you are, then walk through the next steps
  status      only show where you are
  STEP        run one step, by number or name:'
	local i
	for (( i = 1; i <= ${#STEPS}; i++ )); do
		printf '                %2d %-8s %s\n' $i ${STEPS[i]} "${TITLES[${STEPS[i]}]}"
	done
	print -r -- '
Progress is kept in .setup-state (delete it to start the checks over).'
}

main() {
	case ${1-} in
		-h|--help|help) usage; return 0 ;;
	esac
	if ! { : </dev/tty } 2>/dev/null; then
		err "run this in a terminal; it asks questions as it goes."
		return 2
	fi
	[[ $(uname -s) == Darwin ]] || warn "This is written for macOS; on $(uname -s) some steps (like writing the USB stick) won't work."
	state_load
	if [[ ${1-} == status ]]; then
		show_status
		return 0
	fi
	if [[ -n ${1-} ]]; then
		local i
		i=$(step_index $1) || { err "no step called $1"; usage >&2; return 2 }
		run_step $i
		return
	fi

	local next c
	while true; do
		show_status
		next=$(first_open)
		print
		if (( next == 0 )); then
			say "Everything's done. Your cluster is up."
			ask c "Enter to quit, or a step number to run again:" || return 0
			[[ -z $c ]] && return 0
		else
			ask c "Enter runs step $next (${STEPS[next]}), a number runs another, q quits:" || return 0
			[[ -z $c ]] && c=$next
		fi
		[[ $c == q || $c == quit ]] && return 0
		local i
		if ! i=$(step_index $c); then
			say "No step $c."
			continue
		fi
		run_step $i || {
			confirm "Back to the list?" y || return 1
		}
	done
}

[[ $ZSH_EVAL_CONTEXT == toplevel ]] && main "$@"
