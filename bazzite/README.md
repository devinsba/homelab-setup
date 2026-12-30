# Bazzite gaming PC as a part-time k3s worker

A custom [Bazzite](https://bazzite.gg) image for the gaming PC, with a k3s
agent built in, so the PC can join the cluster as a worker that only gets part
of the machine. Games and the desktop keep the rest.

Bazzite is image-based: `/usr` is read-only and the whole OS is a container
image that the PC updates to as one piece. So k3s can't be installed the way
the Debian nodes get it. Instead it's baked into the image here, and Ansible
only writes its config and starts it.

## What's in the image

On top of the Bazzite image you choose (see below):

- **k3s** (`/usr/bin/k3s`), the same release as the cluster: the workflow reads
  `k3s_version` from `inventory/homelab/group_vars/all/main.yml`. The binary,
  its systemd unit (`k3s-agent.service`) and `k3s-killall.sh` come from the
  official install script for that release, which checks the download against
  the release's checksums.
- **k3s-selinux**, the SELinux policy k3s needs, since Bazzite runs SELinux
  enforcing. Same package the install script adds on Fedora CoreOS.
- `python3-libselinux`, which Ansible needs to write files on an SELinux
  system.
- A NetworkManager setting that leaves k3s's pod network interfaces alone,
  as the k3s docs recommend.
- **SSH on**, keys only, no root login
  (`/etc/ssh/sshd_config.d/40-homelab.conf`), so Ansible can log in.

The k3s agent stays off until Ansible has written
`/etc/rancher/k3s/config.yaml`, so the image is harmless on its own.

| File | What it does |
|---|---|
| `Containerfile` | the image: Bazzite plus `build.sh` |
| `build.sh` | runs during the build and adds the pieces above |
| `system_files/` | files copied into the image as they are |
| `build-iso.sh` | builds an installer ISO from the image, on a Linux machine |
| `../.github/workflows/bazzite-image.yml` | builds the image and pushes it to GitHub's container registry |

## Before you start: pick the right Bazzite

Bazzite comes in variants for the graphics card and the desktop, and the image
here must be built on the one that suits the PC. Set `BASE_IMAGE` near the
top of `.github/workflows/bazzite-image.yml`:

| PC | `BASE_IMAGE` |
|---|---|
| AMD or Intel graphics, KDE (the default) | `ghcr.io/ublue-os/bazzite:stable` |
| AMD or Intel graphics, GNOME | `ghcr.io/ublue-os/bazzite-gnome:stable` |
| NVIDIA RTX 20 series or newer, KDE | `ghcr.io/ublue-os/bazzite-nvidia-open:stable` |
| NVIDIA RTX 20 series or newer, GNOME | `ghcr.io/ublue-os/bazzite-gnome-nvidia-open:stable` |

For an older NVIDIA card, or if unsure, the download page on
[bazzite.gg](https://bazzite.gg) asks about your hardware and names the
variant. If the PC already runs Bazzite, `rpm-ostree status` shows which one
(the line under `●`): use that, since switching to another variant swaps the
desktop or the graphics drivers.

## 1. Build the image

Merge this into `main`. GitHub Actions then builds the image and pushes it as
`ghcr.io/devinsba/bazzite-k3s:latest` (plus a dated tag, like `:20261231`).

After that it builds again:

- when anything in `bazzite/` or the workflow changes on `main`
- when `k3s_version` changes, so the PC follows cluster upgrades
- once a day, but only if Bazzite has published a new base image. Unchanged
  days stop after a few seconds. This is how the PC keeps getting Bazzite's
  own updates.

Pull requests build the image, and the installer ISO from it, to check them,
without pushing or keeping anything. You can
also start a build from the repo's Actions tab ("Bazzite image", Run
workflow).

A build takes a while (the Bazzite image is several GB). The repo is private,
so these runs count against your GitHub Actions minutes.

To build on the PC itself instead (no GitHub involved), from a copy of this
repo there:

```sh
sudo podman build \
  --build-arg BASE_IMAGE=ghcr.io/ublue-os/bazzite:stable \
  --build-arg K3S_VERSION=v1.36.7+k3s1 \
  -t localhost/bazzite-k3s:latest -f bazzite/Containerfile bazzite
sudo bootc switch --transport containers-storage localhost/bazzite-k3s:latest
```

With a local build the PC doesn't update itself: rebuild and switch again for
Bazzite or k3s updates.

## 2. Install it on the PC

There are two ways onto a PC that doesn't run Bazzite yet. Both end with the
same system, updating from the image on ghcr.io.

- **A. Stock Bazzite, then switch** (what I'd do): install Bazzite from its
  own installer, then switch it to the homelab image with one command.
  Bazzite's installer sets up Secure Boot for you, and it's the path Bazzite
  tests.
- **B. Your own installer**: an installer USB with the homelab image already
  in it, built with `build-iso.sh`. One install, but Secure Boot needs a few
  extra steps afterwards, and you need an x86_64 Linux machine (one of the
  Debian nodes is fine) to build it.

Either way the installer erases whatever disk you install to. If the PC has
Windows on its only disk, that goes; Bazzite's docs cover installing
alongside it.

### A. Stock Bazzite, then switch

1. Download the installer ISO from [bazzite.gg](https://bazzite.gg), choosing
   the same variant as `BASE_IMAGE`.
2. Write it to a USB stick from your Mac with the repo's writer, which asks
   which drive, shows what's on it, and checks what it wrote:

   ```sh
   installer/write-usb.zsh ~/Downloads/<the Bazzite ISO>
   ```

   (Its last line, about the USB stick erasing a disk, is about the Debian
   installer. Bazzite's installer asks before it touches a disk.)
3. Boot the PC from the stick (the firmware's boot menu key is often F12, F11
   or Esc) and install. After the install, the PC shows a blue MokManager
   screen: choose **Enroll MOK** and type `universalblue` (nothing shows as
   you type). That lets Bazzite boot with Secure Boot on.
4. In Bazzite, let it download the private image (step 3 below), then
   switch:

   ```sh
   sudo rpm-ostree rebase ostree-unverified-registry:ghcr.io/devinsba/bazzite-k3s:latest
   systemctl reboot
   ```

   After the reboot, `k3s --version` should print the cluster's version. The
   switch keeps your games, Flatpaks, home folder and settings; only the OS
   image changes, and Bazzite's own updater follows the new one from now on.

This is also the way for a PC that already runs Bazzite: skip to step 4.

### B. Your own installer

1. Merge first, so the image is on ghcr.io.
2. On an x86_64 Linux machine with plenty of free disk space (the ISO alone
   is several GB), with podman (`sudo apt install podman` on Debian), log in
   to ghcr.io with the token from step 3 and build. From a Debian node, for
   example:

   ```sh
   scp bazzite/build-iso.sh brian@node-xxxxxx.local:
   ssh brian@node-xxxxxx.local
   sudo apt install podman
   sudo podman login ghcr.io -u devinsba    # the read:packages token
   sudo ./build-iso.sh                       # writes out/bazzite-k3s-install.iso
   ```

   It builds an Anaconda installer (the same kind Bazzite uses) with
   bootc-image-builder, and points the installed system at
   `ghcr.io/devinsba/bazzite-k3s:latest` for its updates.
3. Copy it to your Mac and write it to a USB stick (the writer checks the
   `.sha512` that comes with it):

   ```sh
   scp 'brian@node-xxxxxx.local:out/bazzite-k3s-install.iso*' ~/Downloads/
   installer/write-usb.zsh ~/Downloads/bazzite-k3s-install.iso
   ```

4. In the PC's firmware settings, turn **Secure Boot off** for now, then boot
   from the stick and install.
5. In the new system, let it download updates (step 3 below), then set up
   Secure Boot as Bazzite's docs describe: run `ujust enroll-secure-boot-key`
   and type `universalblue`, reboot, choose **Enroll MOK** on the blue screen
   and type it again, then turn Secure Boot back on in the firmware.

## 3. Let the PC download the image

The repo is private, so its image is private too, and the PC needs a token to
pull it. Create a GitHub personal access token (classic) with only the
`read:packages` scope, then on the PC:

```sh
sudo podman login --authfile /etc/ostree/auth.json ghcr.io -u devinsba
# paste the token as the password
```

The PC's updates read that file. If you'd rather not keep a token on the PC,
you can make the `bazzite-k3s` package public in its settings on GitHub
instead; the image holds no secrets (the join token is only written later, by
Ansible).

### Going back

The image isn't signed, hence `unverified`. `rpm-ostree rollback` returns to
the previous image, or switch back to stock Bazzite (with your variant's
name):

```sh
sudo rpm-ostree rebase ostree-image-signed:docker://ghcr.io/ublue-os/bazzite:stable
```

## 4. Get the PC ready for Ansible

On the PC:

1. **Name it.** The node joins under this name:
   `sudo hostnamectl set-hostname gaming-pc`
2. **Your SSH key.** The image only accepts keys. Add the same keys the Debian
   nodes get (`GITHUB_KEYS_USER` in `installer/config.env`):
   `curl -fsSL https://github.com/devinsba.keys >> ~/.ssh/authorized_keys`
3. **sudo.** The Debian nodes let Ansible use sudo without a password. On the
   PC, either add `-K` (`--ask-become-pass`) whenever a playbook includes it,
   or allow it the same way:
   `echo "$USER ALL=(ALL) NOPASSWD: ALL" | sudo tee /etc/sudoers.d/homelab-ansible`
   Without one of these, `site.yml` (and `./setup.zsh cluster`) stop at the PC.
4. **A fixed address.** Give the PC a DHCP reservation in your router, like
   the other nodes.

Check from your Mac: `ssh <user>@<pc-address> sudo true`.

## 5. Join the cluster

1. Add the PC under `k3s_agent` in `inventory/homelab/hosts.yml`, named
   `gaming-pc` so it picks up `host_vars/gaming-pc.yml`:

   ```yaml
       k3s_agent:
         hosts:
           gaming-pc:
             ansible_host: 192.168.1.40
   ```

   `./setup.zsh nodes` keeps it when it rewrites the file later.

2. Look over `inventory/homelab/host_vars/gaming-pc.yml`. It already says the
   PC's k3s comes from its image, and gives the cluster 4 CPUs and 8 GiB.
   Change the numbers to suit the machine (`nproc` and `free -m` on the PC
   show what it has). If your user on the PC isn't the `ansible_user` the
   other nodes use, set `ansible_user` there too.

3. Join it:

   ```sh
   ansible-playbook playbooks/agent.yml --limit gaming-pc
   ```

   Ansible checks k3s is in the image, opens the firewall ports k3s needs
   (firewalld: 10250/tcp and 8472/udp, and trusts the pod and service
   networks), writes the config, starts the agent and waits for the node to
   be Ready. It doesn't install packages or turn off the PC's zram swap.

## How the PC shares itself

The settings in `host_vars/gaming-pc.yml` (see the README's "Using only part
of a machine" for all of them):

- **CPU** (`k3s_pod_cpu_limit: 4`): the scheduler only places 4 CPUs' worth of
  pods here, and a small timer caps all pods together at 4 CPUs, even when
  nothing else is running. A busy pod can't take the CPU a game wants.
- **Memory** (`k3s_pod_memory_limit_mb: 8192`): pods together are capped at
  8 GiB. The scheduler offers a bit less, because the eviction threshold
  below comes out of it too.
- **Eviction** (`memory.available<2Gi`): if the whole PC gets down to 2 GiB
  free, for example because a game wants the memory, the kubelet evicts pods
  until it's back.
- **Only invited pods.** The PC is tainted `homelab/part-time=true:NoSchedule`
  and labelled `homelab/part-time=true`. Nothing runs here unless it has the
  toleration; add the nodeSelector as well to pin a workload here:

  ```yaml
  spec:
    tolerations:
      - key: homelab/part-time
        operator: Exists
        effect: NoSchedule
    nodeSelector:
      homelab/part-time: "true"
  ```

  It doesn't get the `node-role.homelab/worker=true` label the always-on
  agents have, so anything pinned to those stays off the PC.

Not shared or limited: the **GPU** (pods can't use it; that would need the
NVIDIA or AMD device plugin, and isn't set up), **disk and network
bandwidth** (no limits), and the PC's **power state**. When the PC sleeps or
is off, the node shows NotReady, and after about 5 minutes its pods are moved
to other nodes (if they tolerate those). Keep anything that must stay up off
the PC.

To give the cluster more or less, change the numbers and run the playbook
again; k3s restarts with the new limits, and running pods carry on unless
they no longer fit the smaller share. To stop
sharing altogether, see "Removing a node" in the main README; `reset.yml`
knows that the PC's k3s is in its image.

## Updates

- **Bazzite updates** arrive like before: Bazzite's updater downloads the new
  image in the background and the PC switches to it on the next reboot.
- **k3s upgrades**: change `k3s_version` and merge. The workflow rebuilds the
  image, and the PC picks it up with its next update and reboot (or
  `sudo rpm-ostree upgrade` and reboot now). Until then `site.yml` tells you
  the PC's k3s is behind and leaves it be; an agent a release or two older
  than the servers still works.

## Not tested yet

Nothing here has run on the PC yet. The image itself builds: GitHub Actions
built it on the pull request (Bazzite stable, k3s v1.36.7+k3s1, k3s-selinux
1.6), and `bootc container lint` passed. Pull requests also build the
installer ISO with `build-iso.sh`, so that much is checked, but no PC has
booted it. Also checked: `ansible-lint` (production profile),
`--syntax-check`, shellcheck on the scripts, and `test/agent-config-test.sh`
(the config each kind of node gets, and the CPU cap script against stand-in
cgroups). Not checked: pushing to ghcr.io (that only happens on `main`),
installing or switching the PC, k3s and SELinux running on it, firewalld, and
the CPU cap on a real kubelet.
