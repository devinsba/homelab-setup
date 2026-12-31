# Bazzite gaming PC as a part-time k3s worker

A custom [Bazzite](https://bazzite.gg) image for the gaming PC, with a k3s
agent built in, so the PC can join the cluster as a worker that only gets part
of the machine. Games and the desktop keep the rest.

Bazzite is image-based: `/usr` is read-only and the whole OS is a container
image that the PC updates to as one piece. So k3s can't be installed the way
the Debian nodes get it. Instead it's baked into the image here, and Ansible
only writes its config and starts it.

## What's in the image

On top of the Bazzite variant you choose (see below):

- **k3s** (`/usr/bin/k3s`), the same release as the cluster (`k3s_version`
  in `inventory/homelab/group_vars/all/main.yml`). The binary, its systemd
  unit (`k3s-agent.service`) and `k3s-killall.sh` come from the official
  install script for that release, which checks the download against the
  release's checksums.
- **k3s-selinux**, the SELinux policy k3s needs, since Bazzite runs SELinux
  enforcing. Same package the install script adds on Fedora CoreOS.
- **Your SSH keys.** The public keys of the GitHub account in
  `installer/config.env` (`GITHUB_KEYS_USER`, devinsba) are fetched when the
  image is built and accepted for the user `ADMIN_USER` (brian), as on the
  Debian nodes. Nothing to copy after installing. SSH is on, keys only, no
  root login (`/etc/ssh/sshd_config.d/40-homelab.conf`); keys in
  `~/.ssh/authorized_keys` work too. A key you add on GitHub reaches the PC
  with the next image.
- `python3-libselinux`, which Ansible needs to write files on an SELinux
  system, and a NetworkManager setting that leaves k3s's pod network
  interfaces alone, as the k3s docs recommend.

The k3s agent stays off until Ansible has written
`/etc/rancher/k3s/config.yaml`, so the image is harmless on its own.

| File | What it does |
|---|---|
| `config.env` | which Bazzite variant, and where the PC gets updates |
| `Containerfile`, `build.sh`, `system_files/` | the image: Bazzite plus the pieces above |
| `build-iso.zsh` | on your Mac: builds the image and an installer ISO, then writes a USB stick |
| `iso-in-podman.sh`, `build-iso.sh` | the Linux side of that, run in a container |
| `../.github/workflows/bazzite-image.yml` | builds the image and pushes it to ghcr.io, where the PC gets updates |

## Before you start: pick the Bazzite variant

Set `BASE_IMAGE` in `bazzite/config.env`. The variant decides the graphics
drivers and what the PC starts into:

| PC | `BASE_IMAGE` |
|---|---|
| AMD or Intel graphics, KDE desktop (the default) | `ghcr.io/ublue-os/bazzite:stable` |
| AMD or Intel graphics, GNOME desktop | `ghcr.io/ublue-os/bazzite-gnome:stable` |
| NVIDIA RTX 20 series or newer, KDE | `ghcr.io/ublue-os/bazzite-nvidia-open:stable` |
| NVIDIA RTX 20 series or newer, GNOME | `ghcr.io/ublue-os/bazzite-gnome-nvidia-open:stable` |
| AMD or Intel, starts in Steam Gaming Mode | `ghcr.io/ublue-os/bazzite-deck:stable` |
| NVIDIA, starts in Steam Gaming Mode | `ghcr.io/ublue-os/bazzite-deck-nvidia:stable` |

The `-deck` variants are what Bazzite suggests for a living-room PC on a TV
(HTPC) or a handheld: they start in Steam's full-screen Gaming Mode, with the
desktop one menu away. The others start at the desktop. For an older NVIDIA
card, or if unsure, the download page on [bazzite.gg](https://bazzite.gg)
asks about your hardware and names the variant.

## 1. Build the installer on your Mac

```sh
bazzite/build-iso.zsh
```

It builds the image (Bazzite plus everything above) and an installer ISO from
it, `bazzite/out/bazzite-k3s-install.iso`, then offers to write it to a USB
stick with `installer/write-usb.zsh`, which asks which drive, shows what's on
it, and checks what it wrote. `--no-usb` only builds; write it later with
`installer/write-usb.zsh bazzite/out/bazzite-k3s-install.iso`.

The ISO is a complete, offline installer, about 6 GB, so it needs a USB
stick of 8 GB or more. The install itself needs no network. It's built with bootc-image-builder and installs with Anaconda,
Bazzite's own installer program.

What it needs:

- **Docker** (Docker Desktop, OrbStack or Colima), and about 50 GB free in
  Docker's disk (Docker Desktop: Settings, Resources). Everything runs in a
  Linux container, with podman inside it. The Bazzite base image stays in the
  Docker volume `homelab-bazzite-podman`, so a second build skips that
  download; `docker volume rm homelab-bazzite-podman` gives the space back.
- **Time.** The image and the builder are x86_64, so on an Apple Silicon Mac
  they run emulated. Turn on Docker Desktop's "Use Rosetta for x86_64/amd64
  emulation on Apple Silicon" (Settings, General), which runs them at a fair
  fraction of native speed; without it, QEMU emulation is many times slower.
  On GitHub's x86_64 machines the whole build takes about 30 minutes, most
  of it the installer step. Emulated on the Mac, expect several times that,
  a couple of hours or so; I haven't timed it there.
- Internet, for the Bazzite base image, k3s, the k3s SELinux package, your
  GitHub keys, and Fedora's packages for the installer itself.

On an x86_64 Linux machine (a Debian node, say), `sudo bazzite/build-iso.sh`
does the installer step from the public image on ghcr.io instead, without
emulation; see the top of that script.

## 2. Install it on the PC

The installer erases whatever disk you install to. If the PC has Windows on
its only disk, that goes; Bazzite's docs cover installing alongside it.

1. In the PC's firmware settings, turn **Secure Boot off** for now. Bazzite's
   kernel is signed with Universal Blue's key, which the PC doesn't know yet.
2. Boot from the stick (the boot menu key is often F12, F11 or Esc) and
   install. **Name the user `brian`** (`ADMIN_USER`): that's the user your
   SSH keys are for, and the one Ansible logs in as.
3. After the first boot, set up Secure Boot as Bazzite's docs describe: run
   `ujust enroll-secure-boot-key` and type `universalblue` (nothing shows as
   you type), reboot, choose **Enroll MOK** on the blue screen and type it
   again, then turn Secure Boot back on in the firmware. (Or leave Secure Boot
   off.)
4. `k3s --version` should print the cluster's version.

### A PC that already runs Bazzite

No installer needed: switch it to the image on ghcr.io (once it's public,
step 3 below, and with `BASE_IMAGE` set to the variant it runs now, which
`rpm-ostree status` shows):

```sh
sudo rpm-ostree rebase ostree-unverified-registry:ghcr.io/devinsba/bazzite-k3s:latest
systemctl reboot
```

Games, Flatpaks, the home folder and settings stay; only the OS image
changes. Your user there must be `brian` for the built-in SSH keys, or add
your key to `~/.ssh/authorized_keys`.

## 3. Updates: GitHub builds the image, the PC pulls it

The installed PC updates from `ghcr.io/devinsba/bazzite-k3s:latest`
(`INSTALLED_IMAGE` in `config.env`), which the GitHub workflow builds once
this is merged into `main`. It builds again:

- when anything in `bazzite/`, `installer/config.env` or the workflow
  changes on `main`
- when `k3s_version` changes, so the PC follows cluster upgrades
- once a day, but only if Bazzite has published a new base image or your
  GitHub keys changed. Unchanged days stop after a few seconds.

Pull requests build the image and the installer ISO to check them, without
pushing or keeping anything. A build takes a while, and the repo is private,
so these runs count against your GitHub Actions minutes. You can also start
one from the Actions tab ("Bazzite image", Run workflow).

**Make the image public, once.** The first push creates the `bazzite-k3s`
package as private, like the repo, and GitHub has no way for the workflow to
change that. After the first build on `main`, open the package on GitHub
(your profile, Packages, `bazzite-k3s`), then Package settings, Change
visibility, Public. Then the PC downloads updates with no token or login.
The image holds nothing secret: your public SSH keys and the user name are
in it, and the cluster's join token is only written later, by Ansible.

Bazzite's updater downloads new images in the background, and the PC
switches on the next reboot.

### Going back

The image isn't signed, hence `unverified`. `rpm-ostree rollback` returns to
the previous image, or switch to stock Bazzite (with your variant's name):

```sh
sudo rpm-ostree rebase ostree-image-signed:docker://ghcr.io/ublue-os/bazzite:stable
```

## 4. Get the PC ready for Ansible

On the PC:

1. **Name it.** The node joins under this name:
   `sudo hostnamectl set-hostname gaming-pc`
2. **sudo.** The Debian nodes let Ansible use sudo without a password. On the
   PC, either add `-K` (`--ask-become-pass`) whenever a playbook includes it,
   or allow it the same way:
   `echo "brian ALL=(ALL) NOPASSWD: ALL" | sudo tee /etc/sudoers.d/homelab-ansible`
   Without one of these, `site.yml` (and `./setup.zsh cluster`) stop at the PC.
3. **A fixed address.** Give the PC a DHCP reservation in your router, like
   the other nodes.

Check from your Mac: `ssh brian@<pc-address> sudo true`. The SSH keys are
already there.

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
   PC's k3s comes from its image, gives the cluster 4 CPUs and 8 GiB, and
   lets any workload run there.
   Change the numbers to suit the machine (`nproc` and `free -m` on the PC
   show what it has).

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
- **Any workload, while it's up.** The PC has no taint, so pods schedule
  here like on the other workers, without opting in. It has the same
  `node-role.homelab/worker=true` label, plus `homelab/part-time=true`, which
  a workload that shouldn't be interrupted can use to stay off it:

  ```yaml
  spec:
    affinity:
      nodeAffinity:
        requiredDuringSchedulingIgnoredDuringExecution:
          nodeSelectorTerms:
            - matchExpressions:
                - key: homelab/part-time
                  operator: DoesNotExist
  ```

Not shared or limited: the **GPU** (pods can't use it; that would need the
NVIDIA or AMD device plugin, and isn't set up), **disk and network
bandwidth** (no limits), and the PC's **power state**. When the PC sleeps or
is off, the node shows NotReady, and after about 5 minutes its pods are moved
to other nodes. Keep anything that must stay up off the PC with the affinity
above.

To give the cluster more or less, change the numbers and run the playbook
again; k3s restarts with the new limits, and running pods carry on unless
they no longer fit the smaller share. To stop
sharing altogether, see "Removing a node" in the main README; `reset.yml`
knows that the PC's k3s is in its image.

## Upgrading k3s

Change `k3s_version` and merge. The workflow rebuilds the image, and the PC
picks it up with its next update and reboot (or `sudo rpm-ostree upgrade`
and reboot now). Until then `site.yml` says the PC's k3s is behind and leaves
it be; an agent a release or two older than the servers still works.

## Not tested yet

Nothing here has run on the PC, or on a Mac. GitHub Actions builds the image
on the pull request (Bazzite stable, k3s v1.36.7+k3s1, k3s-selinux 1.6) and
`bootc container lint` passes; it also builds the installer ISO the same way
`build-iso.zsh` does (Docker with podman inside), natively on x86_64: 6 GB,
about 30 minutes. Also
checked: `ansible-lint` (production profile), `--syntax-check`, shellcheck
on the scripts, `build-iso.zsh` against a stand-in Docker, and
`test/agent-config-test.sh` (the config each kind of node gets, and the CPU
cap script against stand-in cgroups). Not checked: the build under Rosetta
on a Mac, booting and installing from the ISO, SSH with the built-in keys,
pushing to ghcr.io (that only happens on `main`), k3s and SELinux running on
the PC, firewalld, and the CPU cap on a real kubelet.
