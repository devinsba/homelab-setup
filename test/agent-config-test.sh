#!/usr/bin/env bash
# Renders the k3s agent config with the k3s_agent role's variables, on this
# machine (its CPU and memory stand in for a node's), and checks:
#   1. an ordinary agent gets exactly the config it got before these settings
#      existed (the role as it is on BASE_REF, main by default)
#   2. the gaming PC's host_vars give the expected kubelet reservations
#   3. the pod CPU cap script sets the cap with either cgroup driver, and
#      leaves it alone when it's already right
# Needs ansible-core and git.
#
#   test/agent-config-test.sh
# pass and flunk always succeed, so "a && pass || flunk" is safe here.
# shellcheck disable=SC2015
set -uo pipefail
SRC=$(cd "$(dirname "$0")/.." && pwd)
BASE_REF=${BASE_REF:-main}
T=$(mktemp -d "${TMPDIR:-/tmp}/agent-config-test.XXXXXX")
fail=0
pass() { echo "ok   $*"; }
flunk() { echo "FAIL $*"; fail=1; }

cat > "$T/render.yml" <<'PLAY'
- name: Render the k3s agent config
  hosts: localhost
  connection: local
  vars_files:
    - "{{ role }}/defaults/main.yml"
    - "{{ role }}/vars/main.yml"
    - "{{ node_vars }}"
  vars:
    k3s_token: test-token
    k3s_api_endpoint: 192.168.1.10
    k3s_api_port: 6443
    k3s_version: v1.36.7+k3s1
    k3s_agent_extra_config: {}
  tasks:
    - name: Write config.yaml
      ansible.builtin.template:
        src: "{{ role }}/templates/config.yaml.j2"
        dest: "{{ out }}/config.yaml"
        mode: "0600"
    - name: Write the CPU cap script
      ansible.builtin.template:
        src: "{{ role }}/templates/k3s-pod-cpu-cap.sh.j2"
        dest: "{{ out }}/k3s-pod-cpu-cap"
        mode: "0755"
      when: k3s_agent_cpu_cap | default(false) | bool
PLAY

render() { # role node_vars out [extra -e]
	mkdir -p "$3"
	ANSIBLE_LOCALHOST_WARNING=false ANSIBLE_INVENTORY_UNPARSED_WARNING=false \
		ansible-playbook -i localhost, "$T/render.yml" \
		-e "role=$1" -e "node_vars=$2" -e "out=$3" "${@:4}" > "$3/log" 2>&1 ||
		{ cat "$3/log"; return 1; }
}

# --- 1. An ordinary agent is unchanged -----------------------------------------
mkdir -p "$T/old"
(cd "$SRC" && git archive "$BASE_REF" roles/k3s_agent) | tar -x -C "$T/old"
render "$T/old/roles/k3s_agent" "$SRC/inventory/homelab/group_vars/k3s_agent.yml" "$T/plain-old"
render "$SRC/roles/k3s_agent" "$SRC/inventory/homelab/group_vars/k3s_agent.yml" "$T/plain-new"
if cmp -s "$T/plain-old/config.yaml" "$T/plain-new/config.yaml"; then
	pass "ordinary agent's config.yaml is the same as on $BASE_REF"
else
	flunk "ordinary agent's config.yaml changed:"; diff "$T/plain-old/config.yaml" "$T/plain-new/config.yaml"
fi
[[ ! -e $T/plain-new/k3s-pod-cpu-cap ]] && pass "ordinary agent gets no CPU cap" || flunk "ordinary agent got a CPU cap"

# --- 2. The gaming PC ----------------------------------------------------------
vcpus=$(nproc)
mem_mb=$(( $(awk '/^MemTotal:/ { print $2 }' /proc/meminfo) / 1024 ))
cpu_limit=2.5 mem_limit=4096
render "$SRC/roles/k3s_agent" "$SRC/inventory/homelab/host_vars/gaming-pc.yml" "$T/pc" \
	-e "k3s_pod_cpu_limit=$cpu_limit" -e "k3s_pod_memory_limit_mb=$mem_limit"
cfg=$T/pc/config.yaml
want_cpu=$(awk -v v="$vcpus" -v l="$cpu_limit" 'BEGIN { printf "%d", (v - l) * 1000 }')
want_mem=$(( mem_mb - mem_limit ))
grep -qxF -- "- system-reserved=cpu=${want_cpu}m,memory=${want_mem}Mi" "$cfg" &&
	pass "system-reserved leaves pods $cpu_limit of $vcpus CPUs and $mem_limit of $mem_mb MiB" ||
	{ flunk "system-reserved isn't cpu=${want_cpu}m,memory=${want_mem}Mi:"; cat "$cfg"; }
grep -qxF -- "- fail-swap-on=false" "$cfg" && pass "kubelet accepts the PC's zram swap" || flunk "no fail-swap-on=false"
grep -qF -- "- eviction-hard=memory.available<2Gi," "$cfg" && pass "eviction threshold passed through" || flunk "no eviction-hard"
grep -qxF "selinux: true" "$cfg" && pass "SELinux on" || flunk "selinux not set"
grep -qxF -- "- homelab/part-time=true" "$cfg" && pass "part-time label set" || flunk "no part-time label"
grep -qxF -- "- node-role.homelab/worker=true" "$cfg" && pass "worker label set" || flunk "no worker label"
grep -qxF "node-taint: []" "$cfg" && pass "no taint: workloads needn't opt in" || flunk "the PC is tainted"
grep -qF "token: test-token" "$cfg" && pass "token still there" || flunk "token missing"

# --- 3. The CPU cap script -----------------------------------------------------
cap=$T/pc/k3s-pod-cpu-cap
if [[ ! -x $cap ]]; then
	flunk "no CPU cap script rendered"
else
	mkdir -p "$T/bin"
	# Stand-in for systemctl set-property: writes cpu.max as systemd would.
	cat > "$T/bin/systemctl" <<FAKE
#!/bin/sh
echo "\$*" >> "$T/systemctl.log"
pct=\${4#CPUQuota=}; pct=\${pct%\%}
echo "\$((pct * 1000)) 100000" > "$T/cg/kubepods.slice/cpu.max"
FAKE
	chmod +x "$T/bin/systemctl"
	sed "s#/sys/fs/cgroup#$T/cg#g" "$cap" > "$T/cap.sh"
	for driver in kubepods.slice kubepods; do
		rm -rf "$T/cg" "$T/systemctl.log"
		mkdir -p "$T/cg/$driver"
		echo "max 100000" > "$T/cg/$driver/cpu.max"
		PATH=$T/bin:$PATH sh "$T/cap.sh" > /dev/null
		got=$(cat "$T/cg/$driver/cpu.max")
		[[ $got == "250000 100000" ]] && pass "$driver: cap set to 2.5 CPUs" || flunk "$driver: cpu.max is '$got'"
		rm -f "$T/systemctl.log"
		PATH=$T/bin:$PATH sh "$T/cap.sh" > /dev/null
		[[ ! -e $T/systemctl.log ]] && pass "$driver: second run changes nothing" || flunk "$driver: second run called systemctl again"
	done
	rm -rf "$T/cg"
	PATH=$T/bin:$PATH sh "$T/cap.sh" > /dev/null 2>&1 && pass "no pods' cgroup yet: exits cleanly" || flunk "fails before k3s has started"
fi

echo
(( fail )) && echo "Some checks failed. Files are in $T" || { echo "All checks passed."; rm -rf "$T"; }
exit $fail
