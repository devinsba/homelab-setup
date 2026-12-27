#!/usr/bin/env bash
# Runs setup.zsh on Linux against stand-ins for the Mac programs it calls
# (test/fake-mac), in a scratch copy of the repo, answering its questions
# through a pseudo-terminal. Needs zsh, util-linux's script, ssh-keygen and
# ansible-core (for ansible-inventory and the preflight role).
#
#   test/setup-test.sh
# Conditions are passed as bash -c snippets, so single quotes are intended.
# shellcheck disable=SC2016,SC2059,SC2001,SC2317
set -uo pipefail
SRC=$(cd "$(dirname "$0")/.." && pwd)
REAL_ANSIBLE=$(command -v ansible) || { echo "needs ansible-core"; exit 2; }
export REAL_ANSIBLE
# The tests swap HOME; keep Python finding packages installed with pip --user.
PYTHONUSERBASE=${PYTHONUSERBASE:-$(python3 -m site --user-base)}
export PYTHONUSERBASE
# Scratch copies go under one temporary folder, left in place for a look
# afterwards (its path is printed at the end). A run that waits for an answer
# the test didn't give is stopped after a minute.
TOP=$(mktemp -d "${TMPDIR:-/tmp}/setup-test.XXXXXX")
fail=0

fresh() { # new scratch repo, home and fakes
	W=$(mktemp -d "$TOP/run.XXXXXX")
	mkdir -p "$W/repo" "$W/home/.ssh" "$W/fake/brewbin"
	(cd "$SRC" && git ls-files -z | xargs -0 cp --parents -t "$W/repo")
	cp "$SRC/setup.zsh" "$W/repo/setup.zsh"
	cp "$SRC/test/fake-mac/discover-nodes.zsh" "$W/repo/installer/discover-nodes.zsh"
	export FAKE=$W/fake HOME=$W/home REPO=$W/repo
	: > "$FAKE/log"
	ssh-keygen -q -t ed25519 -N '' -C brian@mac -f "$HOME/.ssh/id_ed25519"
	cp "$HOME/.ssh/id_ed25519.pub" "$FAKE/github.keys"
	ssh-keygen -q -t ed25519 -N '' -C node -f "$FAKE/hostkey"
	PATHDIRS=$SRC/test/fake-mac
}

no_kubectl() { # PATH of fakes without kubectl
	mkdir "$W/fake/bin"
	local f
	for f in "$SRC"/test/fake-mac/*; do [ "${f##*/}" = kubectl ] || ln -s "$f" "$W/fake/bin/"; done
	PATHDIRS=$W/fake/bin
}

run() { # answers [args...] -> $out
	local answers=$1
	shift
	out=$(printf "$answers" | PATH="$PATHDIRS:$FAKE/brewbin:$PATH" timeout 60 script -qec "zsh $REPO/setup.zsh $*" /dev/null 2>&1 | tr -d '\r' | sed 's/\x1b\[[0-9;]*m//g')
}
check() { # name condition...
	local name=$1
	shift
	if "$@"; then echo "PASS $name"; else echo "FAIL $name"; echo "$out" | sed 's/^/    /'; fail=1; fi
}
has() { grep -qF -- "$1" <<<"$out"; }
logged() { grep -qF -- "$1" "$FAKE/log"; }
group() { (cd "$REPO" && ansible "$1" --list-hosts 2>/dev/null | sed 1d | xargs); }

discovered() { # file name:ip ... -> discover-nodes --yaml style output
	local f=$1 e n
	shift
	{
		echo "HOSTNAME     IP             MAC                INSTALLED"
		for e; do
			n=${e%%:*}
			printf '%-12s %-14s 3c:ec:ef:%s  2026-12-26T03:11:40Z\n' "$n" "${e#*:}" "${n:5:2}:${n:7:2}:${n:9:2}"
		done
		echo
		echo "$# node(s) found on 192.168.1.0/24."
		echo
		echo "# For inventory/homelab/hosts.yml (put each under k3s_server or k3s_agent):"
		for e; do echo "        ${e%%:*}:"; echo "          ansible_host: ${e#*:}"; done
	} > "$FAKE/$f"
}
FOUR=(node-0e1f22:192.168.1.9 node-a4b5c6:192.168.1.21 node-b1b2b3:192.168.1.22 node-c1c2c3:192.168.1.23)

# --- status and the menu -----------------------------------------------------------
fresh
run '' status
check "status lists all ten steps" bash -c 'grep -q " 1  tools " <<<"$0" && grep -q "10  kubectl " <<<"$0"' "$out"
check "  tools show as done with every program there" bash -c 'grep -q "✓  1  tools" <<<"$0"' "$out"
check "  nothing else is done on a fresh copy" bash -c '! grep -q "✓  2" <<<"$0"' "$out"
run 'q\n'
check "the menu offers the next open step" has "Enter runs step 2 (image)"
check "  q quits without running anything" bash -c '! grep -q "docker" "$0"' "$FAKE/log"
run '' frobnicate
check "an unknown step is refused" has "no step called frobnicate"

# --- tools ------------------------------------------------------------------------
fresh
no_kubectl
run 'y\n' tools
check "a missing kubectl is offered through brew" logged "brew install kubectl"
check "  and the step finishes once it's there" bash -c '! grep -q "didn.t finish" <<<"$0"' "$out"
check "the SSH key is checked against GitHub" has "is on github.com/devinsba"
fresh
no_kubectl
echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOtherKeyOtherKeyOtherKeyOtherKeyOtherKe other" > "$FAKE/github.keys"
run 'n\n' tools
check "declining the install installs nothing" bash -c '! grep -q "brew install" "$0"' "$FAKE/log"
check "  and the step stays open" has "didn't finish"
check "a key missing from GitHub is pointed out" has "None of this Mac's SSH keys is on github.com/devinsba"

# --- image -----------------------------------------------------------------------------
fresh
DOCKER_DOWN=1 run 'y\nn\n' image
check "a stopped Docker is reported" has "Docker isn't answering"
check "  and nothing is built" bash -c '! grep -q build-in-docker <<<"$0"' "$out"
mkdir -p "$REPO/installer/out"
touch "$REPO/installer/out/homelab-debian-13.3.0-amd64-netinst.iso"
run 'n\n' image
check "an up-to-date image needs no rebuild" bash -c '! grep -q build-in-docker <<<"$0" && ! grep -q "didn.t finish" <<<"$0"' "$out"
sleep 1
touch "$REPO/installer/config.env"
run '' status
check "status notices config.env changed after the build" bash -c 'grep -q "!  2  image .*older than your change to config.env" <<<"$0"' "$out"

# --- nodes ---------------------------------------------------------------------------
fresh
printf 'expected_nodes=4\ninstalled=2026-12-27 10:00\n' > "$REPO/.setup-state"
discovered discover.out "${FOUR[@]}"
run '2 4\n1 3 4\ny\n\n' nodes
check "an even number of servers is refused" has "Give an odd number"
check "the picked servers are servers, first pick first" test "$(group k3s_server)" = "node-0e1f22 node-b1b2b3 node-c1c2c3"
check "the rest are agents" test "$(group k3s_agent)" = "node-a4b5c6"
hv=$(cd "$REPO" && ansible-inventory --host node-b1b2b3 2>/dev/null)
check "addresses and user land in the inventory" bash -c 'grep -q "\"ansible_host\": \"192.168.1.22\"" <<<"$0" && grep -q "\"ansible_user\": \"brian\"" <<<"$0"' "$hv"
check "  with no CHANGE_ME left" bash -c '! grep -q CHANGE_ME "$0"' "$REPO/inventory/homelab/hosts.yml"
check "the old file is kept" test -f "$REPO/inventory/homelab/hosts.yml.bak"
check "MACs are listed for DHCP reservations" has "node-a4b5c6  192.168.1.21  3c:ec:ef:a4:b5:c6"
cp "$REPO/inventory/homelab/hosts.yml" "$W/hosts.before"
discovered discover.out node-0e1f22:192.168.1.9 node-a4b5c6:192.168.1.31 node-b1b2b3:192.168.1.22 node-c1c2c3:192.168.1.23
run '\nn\n' nodes
check "saying no leaves hosts.yml alone" cmp -s "$W/hosts.before" "$REPO/inventory/homelab/hosts.yml"

fresh
printf 'expected_nodes=4\n' > "$REPO/.setup-state"
discovered discover.1.out "${FOUR[@]:0:2}"
discovered discover.2.out "${FOUR[@]}"
run 'r\n\ny\n\n' nodes
check "finding fewer than expected offers to look again" has "Found 2 of the 4 machine(s)"
check "  and looking again finds them all" bash -c '[ "$(cat "$0/discover.count")" = 2 ] && [ "$1" = "node-0e1f22 node-a4b5c6 node-b1b2b3" ]' "$FAKE" "$(group k3s_server)"

fresh
discovered discover.out "${FOUR[@]:0:2}"
run '2\ny\n\n' nodes
check "two machines make one server and one agent" bash -c '[ "$0" = node-a4b5c6 ] && [ "$1" = node-0e1f22 ]' "$(group k3s_server)" "$(group k3s_agent)"

# Cluster already built: servers stay, new machines join as agents.
fresh
discovered discover.out "${FOUR[@]:0:3}"
run '\ny\n\n' nodes
printf 'cluster_built=2026-12-27 11:00\n' > "$REPO/.setup-state"
discovered discover.out "${FOUR[@]}"
run 'y\n\n' nodes
check "on a built cluster, a new machine is added as an agent" bash -c '[ "$0" = node-c1c2c3 ] && [ "$1" = "node-0e1f22 node-a4b5c6 node-b1b2b3" ]' "$(group k3s_agent)" "$(group k3s_server)"

# --- vip, then the repo's own preflight checks on what was written ------------------
echo 192.168.1.40 > "$FAKE/ping-answers"
sed -i '/^cluster_built=/d' "$REPO/.setup-state"
run '192.168.1.21\n192.168.1.40\n10.0.0.9\nn\n192.168.1.250\n' vip
check "a node's address is refused" has "192.168.1.21 is one of your nodes"
check "an address that answers is refused" has "Something already answers at 192.168.1.40"
check "another subnet asks first" has "isn't in the same /24"
check "the VIP is written" grep -qx 'k3s_api_vip: 192.168.1.250' "$REPO/inventory/homelab/group_vars/all/main.yml"
cat > "$W/preflight.yml" <<'P'
- name: Preflight only
  hosts: k3s_cluster
  gather_facts: false
  roles: [preflight]
P
out=$(cd "$REPO" && ansible-playbook "$W/preflight.yml" 2>&1)
check "the written inventory passes the repo's preflight checks" grep -q 'failed=0' <<<"$out"

# --- 1Password ------------------------------------------------------------------------
fresh
echo "my.1password.com       brian@example.com  ABCD   EFGH" > "$FAKE/op-accounts"
run 'c\ny\n' op
check "a missing vault can be created" bash -c 'grep -qx Homelab "$0/op-vaults" && grep -q "op vault create Homelab" "$0/log"' "$FAKE"
check "  and the step is done" grep -q '^op_ok=' "$REPO/.setup-state"
check "  the playbook will make the token item" has "the playbook creates it on its first run"
fresh
printf 'my.1password.com       brian@example.com  ABCD   EFGH\nwork.1password.com     brian@work.com     IJKL   MNOP\n' > "$FAKE/op-accounts"
echo Homelab > "$FAKE/op-vaults"
run '2\n' op
check "with two accounts, the picked one is written" grep -qx 'k3s_token_op_account: "work.1password.com"' "$REPO/inventory/homelab/group_vars/all/main.yml"
check "  and used for the vault check" logged "op --account work.1password.com vault get Homelab"
fresh
run '\n' op
check "no account connected explains the app setting" has "Integrate with 1Password CLI"

# --- reach -------------------------------------------------------------------------
fresh
discovered discover.out "${FOUR[@]:0:3}"
run '\ny\n\n' nodes
ssh-keygen -q -t ed25519 -N '' -C old -f "$FAKE/oldkey"
echo "192.168.1.22 $(cut -d' ' -f1,2 "$FAKE/oldkey.pub")" > "$HOME/.ssh/known_hosts"
run 'y\n' reach
check "new and changed host keys are found" bash -c 'grep -q "hasn.t seen its SSH host key" <<<"$0" && grep -q "host key changed" <<<"$0"' "$out"
check "  fingerprints are shown before trusting" has "SHA256:"
check "  the old key is removed and the new ones trusted" bash -c '! grep -qF "$(cut -d" " -f2 "$1")" "$0" && [ "$(grep -c ssh-ed25519 "$0")" = 3 ]' "$HOME/.ssh/known_hosts" "$FAKE/oldkey.pub"
check "  then Ansible pings with sudo" logged "ansible k3s_cluster -b -m ansible.builtin.ping"
check "  and the step is done" grep -q '^reach_ok=' "$REPO/.setup-state"
mv "$HOME/.ssh/known_hosts" "$HOME/.ssh/known_hosts.done"
sed -i '/^reach_ok=/d' "$REPO/.setup-state"
: > "$FAKE/log"
run 'n\n' reach
check "declining the keys changes nothing" bash -c '[ ! -f "$0/.ssh/known_hosts" ] && ! grep -q "ansible.builtin.ping" "$1/log"' "$HOME" "$FAKE"
echo 192.168.1.9 > "$FAKE/ssh-denied"
run '' reach
check "a refused login stops the step" has "Permission denied (publickey)"

# --- cluster and kubectl ---------------------------------------------------------------
run '' cluster
check "the cluster waits for the earlier steps" has "These steps come first: 6 (vip), 7 (op), 8 (reach)"
printf 'op_ok=x\nreach_ok=x\n' >> "$REPO/.setup-state"
sed -i 's/^k3s_api_vip: .*/k3s_api_vip: 192.168.1.250/' "$REPO/inventory/homelab/group_vars/all/main.yml"
run 'y\n' cluster
check "site.yml runs from the repo" logged "ansible-playbook playbooks/site.yml (in $REPO)"
check "  and the step is done" grep -q '^cluster_built=' "$REPO/.setup-state"
run '1\n' kubectl
check "kubectl reaches the cluster" has "node-0e1f22   Ready"
check "  and the kubeconfig is copied to ~/.kube/config" grep -q 'homelab-k3s.local' "$HOME/.kube/config"
KUBE_CONTEXTS=homelab run '1\ny\n' kubectl
check "an existing ~/.kube/config is backed up first" bash -c 'ls "$0"/.kube/config.bak-* >/dev/null 2>&1' "$HOME"
KUBE_RC=1 run '' kubectl
check "an unreachable API explains the Bonjour check" has "dns-sd -G v4 homelab-k3s.local"
run '' status
check "status shows the cluster steps done" bash -c 'grep -q "✓  9  cluster" <<<"$0" && grep -q "✓ 10  kubectl" <<<"$0"' "$out"

echo "Scratch copies are in $TOP."
exit $fail
