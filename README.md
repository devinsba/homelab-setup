# homelab-setup

Ansible for standing up the homelab: a highly available [k3s](https://k3s.io)
cluster that the rest of the self-hosted software factory runs on.

## What you get

- **3 k3s servers** (control plane) running **embedded etcd**, so the cluster
  survives losing any one server.
- **kube-vip** giving the Kubernetes API a single **virtual IP** that moves to
  a healthy server if one goes down. Servers, agents and your kubeconfig all
  talk to that VIP, never to one specific server.
- **Any number of k3s agents** (worker / non-master nodes), with a separate
  playbook for adding one later.
- An admin **kubeconfig** written to `./kubeconfig`, pointed at the VIP.

```
                 k3s_api_vip:6443  (kube-vip, ARP)
                         │
      ┌──────────────────┼──────────────────┐
 k3s-server-1       k3s-server-2       k3s-server-3     control plane + etcd
      └──────────────────┼──────────────────┘
                         │
            k3s-agent-1 … k3s-agent-N                   workloads
```

## Layout

```
ansible.cfg                       points at inventory/homelab by default
inventory/homelab/
  hosts.yml                       your nodes (k3s_server and k3s_agent groups)
  group_vars/all/main.yml         cluster-wide settings (version, VIP, ...)
  group_vars/k3s_agent.yml        settings for every agent node
  host_vars/k3s-agent-1.yml       example per-node settings
playbooks/
  site.yml                        whole cluster: servers, then agents
  agent.yml                       agent (non-master) nodes only
  reset.yml                       uninstall k3s (destructive, needs confirmation)
roles/
  preflight/                      stops early if anything is still CHANGE_ME
  k3s_token/                      gets the join token from 1Password, creating it on the first run
  prereq/                         packages, kernel modules, sysctl, swap off
  k3s_server/                     server install, kube-vip, kubeconfig fetch
  k3s_agent/                      agent install and join
```

No Ansible Galaxy collections are needed; everything uses `ansible.builtin`
and the 1Password CLI.

## Requirements

- On your machine: `ansible-core` 2.15 or newer (`pipx install ansible-core`)
  and the [1Password CLI](https://developer.1password.com/docs/cli/get-started/)
  (`op`, version 2), with the 1Password app integration turned on so `op`
  unlocks with the app.
- On each node: a systemd Linux distro (written for Debian/Ubuntu; RHEL-family
  hosts with SELinux also need the `container-selinux` package),
  SSH access as a user with passwordless sudo, and internet access to
  download k3s and the kube-vip image.
- All servers on the same layer-2 network (same subnet), because kube-vip
  announces the VIP with ARP.
- Raspberry Pi nodes also need `cgroup_memory=1 cgroup_enable=memory` in
  `/boot/firmware/cmdline.txt`; this repo doesn't change that for you.

## Before the first run: what to fill in

Everything you must change is marked `CHANGE_ME`. The preflight checks refuse
to run while any are left.

1. **Nodes**, in `inventory/homelab/hosts.yml`:
   - `ansible_user`: the SSH user on your nodes.
   - `ansible_host` for each server and agent: its IP or DNS name.
   - Rename the hosts if you like. Keep 3 (or 5) servers. The **first server
     listed bootstraps the cluster**.
2. **API virtual IP**, `k3s_api_vip` in `inventory/homelab/group_vars/all/main.yml`:
   an unused IP on the servers' subnet, outside your DHCP range.
3. **1Password vault** for the join token. Create a vault named `Homelab`
   in 1Password, or set `k3s_token_op_vault` to one you already have.
   That's all: you don't make the token yourself (see below).

Optional: if your servers have more than one NIC, set `kube_vip_interface`
(and `k3s_node_ip` per host) so the VIP and node traffic use the right one.

## Running it

```sh
# Check SSH and sudo work everywhere
ansible all -m ansible.builtin.ping

# Check 1Password is ready (should print the vault's details)
op vault get Homelab

# Build the cluster
ansible-playbook playbooks/site.yml

# Use it
export KUBECONFIG=$PWD/kubeconfig
kubectl get nodes -o wide
```

`site.yml` is safe to re-run. It only reinstalls k3s when the installed
version differs from `k3s_version`, and only restarts k3s when its config
changed.

### What happens, in order

1. Preflight checks the inventory on your machine, then the join token is
   read from 1Password (created on the first run, see below).
2. Every node gets base packages, the `overlay` and `br_netfilter` kernel
   modules, IP forwarding sysctls, and swap turned off.
3. Servers are installed **one at a time**. The first one starts the etcd
   cluster (`cluster-init`) and deploys kube-vip; the playbook waits for the
   VIP to answer, then the other servers join through it.
4. Agents join through the VIP, and the playbook waits for each to be Ready.
5. The admin kubeconfig is copied to `./kubeconfig` with the VIP as its
   server address and `homelab` as the context name.

## Adding an agent (non-master) node

1. Add the host under `k3s_agent` in `inventory/homelab/hosts.yml`:

   ```yaml
       k3s_agent:
         hosts:
           k3s-agent-1:
             ansible_host: 192.168.1.31
           k3s-agent-2:              # new
             ansible_host: 192.168.1.32
   ```

2. Optionally give it its own settings in
   `inventory/homelab/host_vars/k3s-agent-2.yml` (labels, taints, node IP,
   see `host_vars/k3s-agent-1.yml` for the keys).
3. Join just that node:

   ```sh
   ansible-playbook playbooks/agent.yml --limit k3s-agent-2
   ```

Settings shared by every agent live in `inventory/homelab/group_vars/k3s_agent.yml`.
Agents get the label `node-role.homelab/worker=true` by default.

## The join token and 1Password

Every server and agent joins the cluster with one shared token. It lives in
1Password, not in this repo, and Ansible reads it with the `op` CLI at the
start of each run. 1Password may ask you to approve that the first time.

On the **first run**, if the item isn't there yet, Ansible creates it:

- a Password item named `k3s-cluster-token`, tagged `homelab` and `k3s`,
  in the `Homelab` vault, with the token in its `password` field
- a new random 64-character token, unless k3s is already running on the
  first server, in which case it saves that server's existing token instead
  so the cluster keeps working

Later runs just read it. Don't change or delete the item while the cluster
exists: nodes can't join with a different token. If it does get deleted, the
next run saves the first server's token back.

| Setting | Default |
|---|---|
| `k3s_token_op_vault` | `Homelab` (must already exist) |
| `k3s_token_op_item` | `k3s-cluster-token` |
| `k3s_token_op_field` | `password` |
| `k3s_token_op_account` | empty: the CLI's default account. Set it if `op` is signed in to more than one |

Use names without `/` in them, since the token is read with an
`op://vault/item/field` reference.

## Upgrading k3s

Change `k3s_version` in `group_vars/all/main.yml` and re-run `site.yml`.
Servers upgrade one at a time. Agents upgrade in parallel by default; add
`--forks 1` to do them one at a time. The playbook doesn't drain nodes first,
so drain anything sensitive yourself.

## Defaults I picked (all changeable)

| Setting | Default | Where |
|---|---|---|
| k3s version | `v1.36.7+k3s1` (newest 1.36 patch, Dec 2, 2026) | `k3s_version` |
| Datastore | embedded etcd, 3 servers | `hosts.yml` |
| API HA | kube-vip `v1.2.3`, ARP mode, control plane only | `kube_vip_*` |
| VIP interface | first server's default-route NIC | `kube_vip_interface` |
| Built-in add-ons | all kept (Traefik, ServiceLB, local-path, metrics-server) | `k3s_disable` |
| Workloads on servers | allowed (no taint) | `k3s_server_taint` |
| CNI | k3s default (flannel, VXLAN) | `k3s_server_extra_config` |
| Swap | turned off | `prereq_disable_swap` |
| Install method | official `get.k3s.io` script, pinned version | `k3s_install_script_url` |
| Join token | 64 random characters, created in 1Password on the first run | `k3s_token_*` |
| Kubeconfig | `./kubeconfig`, context `homelab` | `k3s_kubeconfig_dest`, `k3s_cluster_name` |

Any other k3s flag can go in `k3s_server_extra_config` or
`k3s_agent_extra_config` (flag name without `--`), for example:

```yaml
k3s_server_extra_config:
  flannel-backend: wireguard-native
  secrets-encryption: true
```

## Firewall

If a host firewall is on, open these between nodes (see the
[k3s networking requirements](https://docs.k3s.io/installation/requirements#networking)):

| Port | Protocol | Between | Purpose |
|---|---|---|---|
| 6443 | TCP | everyone → servers and VIP | Kubernetes API / join |
| 2379-2380 | TCP | servers ↔ servers | etcd |
| 8472 | UDP | all nodes | flannel VXLAN |
| 10250 | TCP | all nodes | kubelet metrics |

## Things to know

- **Rebuilding the first server.** It carries `cluster-init`, so a wiped
  first server would start a brand-new cluster. Before rebuilding it, move
  it to the end of the `k3s_server` list so it joins the existing cluster.
- **Removing a node.** `kubectl drain` and `kubectl delete node` it, then
  `ansible-playbook playbooks/reset.yml -e confirm_reset=yes --limit <host>`.
- **reset.yml** without `--limit` wipes the whole cluster and its data.
- Validated with `ansible-lint` (production profile) and `--syntax-check`.
  It hasn't been run against real machines yet.
