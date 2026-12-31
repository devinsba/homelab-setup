# homelab-setup

Ansible for standing up the homelab: a highly available [k3s](https://k3s.io)
cluster that the rest of the self-hosted software factory runs on.

> **Forked this repo? Change who it lets in first.** It's set up for its
> owner: every node, and the Bazzite gaming PC image, accepts SSH from the
> public keys of the GitHub account in `installer/config.env`
> (`GITHUB_KEYS_USER`), for the system user `ADMIN_USER`. Left as they are,
> they let the original owner log in to your machines. Set both to your own
> GitHub account and user name, and set `INSTALLED_IMAGE` in
> `bazzite/config.env` to `ghcr.io/<your account>/bazzite-k3s:latest`, the
> image your PC should update from.

## Start here: `./setup.zsh`

On your Mac, from the repo folder:

```sh
./setup.zsh
```

It walks you through everything, from a bare Mac to `kubectl get nodes`
answering, one step at a time, and uses the scripts in `installer/` and the
playbooks below for the real work:

| # | Step | What it does |
|---|---|---|
| 1 | `tools` | Checks for Docker, Ansible, the 1Password CLI and kubectl, and offers to install what's missing with Homebrew. Checks your SSH key is on GitHub, since that's the key the nodes accept. |
| 2 | `image` | Builds the unattended Debian installer (`installer/build-in-docker.zsh`), or tells you when the one you have is older than a settings change. |
| 3 | `usb` | Writes it to a USB stick (`installer/write-usb.zsh`, which asks you to type the drive's name first). |
| 4 | `install` | Tells you how to install each machine, and asks how many you're installing. |
| 5 | `nodes` | Finds them on your network (`installer/discover-nodes.zsh`), asks which are servers, and writes `inventory/homelab/hosts.yml`. On a cluster that's already built, it adds new machines as agents and leaves the servers alone. |
| 6 | `vip` | Asks for the API's virtual IP, checks nothing answers there, and sets `k3s_api_vip`. |
| 7 | `op` | Gets the 1Password CLI connected, picks the account if you have several, and checks for (or creates) the `Homelab` vault. |
| 8 | `reach` | Checks SSH to every node, shows the fingerprints of host keys your Mac hasn't seen (or that changed after a reinstall) and trusts them if you say so, then runs an Ansible ping with sudo. |
| 9 | `cluster` | Runs `playbooks/site.yml`. |
| 10 | `kubectl` | Checks `kubectl get nodes` works, then adds the cluster to `~/.kube/config` (backing it up first) or shows the `export KUBECONFIG` line. |

Run it again any time: it shows what's done and carries on from the first
step that isn't. `./setup.zsh status` only shows the list, and
`./setup.zsh nodes` (or `./setup.zsh 5`) runs one step, for example to add a
new machine later. It asks before it installs anything on your Mac, writes a
drive, changes 1Password, `~/.ssh/known_hosts` or `~/.kube/config`, or runs
the playbook. Progress it can't check for itself (like "the stick is
written") is kept in `.setup-state`; delete that file to start the checks
over.

Step 5 writes your nodes' addresses into `hosts.yml`, which is tracked in
git; commit it or not, as you like. The rest of this README explains what
each part does, if you'd rather do it by hand.

## What you get

- **3 k3s servers** (control plane) running **embedded etcd**, so the cluster
  survives losing any one server.
- **kube-vip** giving the Kubernetes API a single **virtual IP** that moves to
  a healthy server if one goes down. Servers, agents and your kubeconfig all
  talk to that VIP, never to one specific server.
- **Any number of k3s agents** (worker / non-master nodes), with a separate
  playbook for adding one later.
- Optionally, a **gaming PC as a part-time agent**: a custom
  [Bazzite](https://bazzite.gg) image with k3s built in, giving the cluster
  only the share of the machine you choose, and an installer USB for it
  ([bazzite/README.md](bazzite/README.md)).
- A **Bonjour (mDNS) name**, `homelab-k3s.local` by default, advertised for the VIP
  by whichever server holds it, so your Mac reaches the API by name.
- An admin **kubeconfig** written to `./kubeconfig`, pointed at that name.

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
setup.zsh                         walks you through the whole setup (see above)
ansible.cfg                       points at inventory/homelab by default
inventory/homelab/
  hosts.yml                       your nodes (k3s_server and k3s_agent groups)
  group_vars/all/main.yml         cluster-wide settings (version, VIP, ...)
  group_vars/k3s_agent.yml        settings for every agent node
  host_vars/k3s-agent-1.yml       example per-node settings
  host_vars/gaming-pc.yml         the Bazzite gaming PC: k3s from its image, a share of the machine
playbooks/
  site.yml                        whole cluster: servers, then agents
  update-nodes.yml                bring nodes from an older USB image up to date
  agent.yml                       agent (non-master) nodes only
  reset.yml                       uninstall k3s (destructive, needs confirmation)
roles/
  preflight/                      stops early if anything is still CHANGE_ME
  node_base/                      the current installer's setup, for nodes installed earlier
  k3s_token/                      gets the join token from 1Password, creating it on the first run
  prereq/                         packages, kernel modules, sysctl, swap off
  k3s_server/                     server install, kube-vip, kubeconfig fetch
  k3s_agent/                      agent install and join
  k3s_vip_mdns/                   Avahi + watcher that advertises the VIP's Bonjour name
bazzite/                          the gaming PC's Bazzite image with k3s built in (its own README)
.github/workflows/
  bazzite-image.yml               builds that image and pushes it to ghcr.io
test/                             checks for setup.zsh and the agent config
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
4. Each server gets Avahi and a small watcher that advertises the Bonjour
   name while that server holds the VIP.
5. Agents join through the VIP, and the playbook waits for each to be Ready.
6. The admin kubeconfig is copied to `./kubeconfig` with the Bonjour name
   (or the VIP, if the name is off) as its server address and `homelab` as
   the context name.

## Updating nodes installed from an older USB image

`playbooks/update-nodes.yml` gives a node installed from an older image what
the current installer sets up, so it doesn't need a reinstall. It uses the
installer's own files (`installer/files`), so the two stay in step.

- **Secure Boot:** on UEFI machines, installs the signed shim and GRUB and
  boots through them, also from the fallback path `EFI/BOOT/BOOTX64.EFI`.
  After this, Secure Boot can be on.
- **Network:** DHCP on every wired card via systemd-networkd, whatever the
  card is called. This needs one reboot, which the playbook does, one node at
  a time. Before it changes anything it checks that the card SSH uses will be
  covered. After the reboot, if the node has no network within 3 minutes, it
  puts its old network setup back by itself so you can still reach it, and
  the playbook stops and says so.
- **No sleep:** a laptop's lid switch is ignored and suspend and hibernate
  are turned off, so laptops keep running with the lid closed. Applies
  straight away, no reboot.
- Network card firmware (`firmware-realtek`), the Bonjour interface fix and
  the network status on the console login screen.

```sh
ansible-playbook playbooks/update-nodes.yml                 # every node
ansible-playbook playbooks/update-nodes.yml --limit node-0e1f22
```

A node that's already up to date is left alone, so it's safe to run again.
`site.yml` runs the same role first, one node at a time. Turn parts off with
`node_base_secure_boot`, `node_base_network`, `node_base_reboot` or `node_base_no_sleep` (see
`roles/node_base/defaults/main.yml`).

For a node that only boots with Secure Boot off: leave it off, run the
playbook for that node, then turn Secure Boot back on in the firmware
settings.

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

## Using only part of a machine

By default pods may use all of a node. For a machine that has other work to
do, like the gaming PC, these per-host settings (in
`host_vars/<host>.yml`) give the cluster only a share of it. They're all off
unless you set them, so the other nodes are unchanged.

| Setting | What it does |
|---|---|
| `k3s_pod_cpu_limit` | CPUs all pods together may use, e.g. `4` or `2.5`. The rest is reserved for the machine (kubelet `system-reserved`), so the scheduler only places this much here. |
| `k3s_pod_cpu_hard_cap` | `true` (default): a small timer (`k3s-pod-cpu-cap`) also caps the pods' cgroup at that many CPUs, even when the machine is otherwise idle. `false`: the limit only steers scheduling, and pods may use spare CPU. |
| `k3s_pod_memory_limit_mb` | Memory all pods together may use, in MiB. The rest is reserved for the machine, and the kubelet caps the pods' cgroup at this. |
| `k3s_kubelet_eviction_hard` | The kubelet's hard-eviction list, e.g. `memory.available<2Gi,...`. Replaces the kubelet's whole default list. Free memory counts the whole machine, so this evicts pods when something else needs the memory. |
| `k3s_max_pods` | Most pods on the node (kubelet default 110). |
| `k3s_kubelet_args` | Any other kubelet flags, without `--`. |
| `k3s_agent_install_method` | `script` (default): the install script. `image`: k3s is already in the OS image (the Bazzite PC), so Ansible only configures it. |

`host_vars/gaming-pc.yml` lets any workload run on the gaming PC and labels
it `homelab/part-time=true`, so workloads that shouldn't be interrupted can
avoid it. To make pods opt in instead, give it a taint (`k3s_node_taints`).
The limits apply to
agents only. When firewalld is running on an agent, the playbook opens the
ports k3s needs there (`k3s_agent_firewalld`); the Debian nodes don't run it.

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

## Reaching the API by name (Bonjour)

kube-vip moves the API address between servers. On each server, a watcher
service (`k3s-vip-mdns`) checks every 2 seconds whether that server holds the
VIP. Only the server holding it advertises `homelab-k3s.local`, so the name always
answers from the right machine. When the VIP moves, the old holder withdraws
the name and the new one picks it up within a few seconds.

While a server holds the VIP, the watcher:

- adds a `homelab-k3s.local` line to `/etc/avahi/hosts` and reloads Avahi. Avahi
  publishes that itself, so it works with the installer's Avahi config,
  which doesn't let other programs publish anything.
- marks the VIP "deprecated" on the interface. It still takes traffic and
  answers ARP, but Avahi stops listing it as one of the node's own
  addresses, so `node-xxxxxx.local` keeps pointing only at the node. It
  also stops the node from using the VIP as the source of its own outgoing
  connections.

- `homelab-k3s.local` is added to the API certificate (`tls-san`), so `kubectl` and
  browsers accept it.
- Macs resolve `.local` names with no setup. Check it with
  `dns-sd -G v4 homelab-k3s.local` (Ctrl-C to stop) or `ping homelab-k3s.local`.
- Nodes still join by the VIP address, because Debian doesn't resolve
  `.local` names unless you add `libnss-mdns`.
- On nodes built with the Debian USB installer, its Avahi config is left as
  it is; the playbook only checks it listens on the VIP's interface. On other
  nodes the playbook installs Avahi and limits it to that interface, so it
  stays off the flannel and pod interfaces k3s creates.
- If a node runs the nftables firewall from the Debian USB installer
  (table `inet homelab`) without its own mDNS rule, a small service adds one
  rule letting mDNS (UDP 5353) in. It doesn't edit `/etc/nftables.conf`, and it re-adds the
  rule whenever nftables restarts. Turn it off with
  `k3s_vip_mdns_open_firewall: false`.
- mDNS only works on the local network segment. For anything that has to
  work across subnets or over a VPN, add a DNS entry on your router for the
  VIP as well.

| Setting | Default |
|---|---|
| `k3s_api_mdns_name` | `homelab-k3s.local`; set to `""` to turn it off and remove the watcher |
| `k3s_kubeconfig_host` | the Bonjour name when it's on, otherwise the VIP |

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
| API name | `homelab-k3s.local` over Bonjour, from the VIP holder | `k3s_api_mdns_name` |
| Kubeconfig | `./kubeconfig`, context `homelab`, server `https://homelab-k3s.local:6443` | `k3s_kubeconfig_dest`, `k3s_cluster_name`, `k3s_kubeconfig_host` |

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
| 5353 | UDP | your Mac → servers | Bonjour (mDNS) for the API name |

## Things to know

- **Rebuilding the first server.** It carries `cluster-init`, so a wiped
  first server would start a brand-new cluster. Before rebuilding it, move
  it to the end of the `k3s_server` list so it joins the existing cluster.
- **Removing a node.** `kubectl drain` and `kubectl delete node` it, then
  `ansible-playbook playbooks/reset.yml -e confirm_reset=yes --limit <host>`.
  On the Bazzite PC this stops k3s and deletes its data, but k3s stays in the
  image; rebase back to stock Bazzite to drop it.
- **reset.yml** without `--limit` wipes the whole cluster and its data.
- Validated with `ansible-lint` (production profile) and `--syntax-check`.
  It hasn't been run against real machines yet.
- `test/setup-test.sh` runs `setup.zsh` on Linux against stand-ins for the
  Mac programs it calls (`test/fake-mac/`), in a scratch copy of the repo,
  and checks each step: what it writes, what it refuses, and that saying no
  changes nothing. It needs zsh, ssh-keygen and ansible-core.
- `test/agent-config-test.sh` renders the agent config and checks that an
  ordinary agent's is the same as on `main`, that the gaming PC's settings
  give the right reservations, and that the CPU cap script works with either
  cgroup driver. It needs ansible-core and git.
