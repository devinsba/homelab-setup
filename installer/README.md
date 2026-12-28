# Unattended Debian installer for homelab nodes

Builds a Debian USB installer that needs no keyboard, no monitor and no
answers. Plug it into a machine, boot from it, walk away. When the machine
powers itself off, it's installed: pull the stick, power it back on, and it's
ready for the Ansible playbooks in this repo.

> **Booting this stick erases a disk without asking.** After a short countdown
> it wipes the first internal disk of whatever machine it's in. Label the
> stick, and don't leave it plugged into anything you care about.

## What you get on each machine

- **Debian stable** (whatever the current amd64 netinst is when you build),
  minimal: no desktop, no "standard system utilities", no recommended packages.
  On top of the base system it adds only `openssh-server`, `sudo`, `python3`
  (for Ansible), `nftables`, `apparmor`, `systemd-timesyncd`,
  `systemd-resolved`, `unattended-upgrades`, `avahi-daemon` (for `.local`
  names) and `firmware-realtek` (Realtek network cards, common in small PCs).
- **One user, `brian`**, with your public SSH keys from
  [github.com/devinsba.keys](https://github.com/devinsba.keys) in
  `~/.ssh/authorized_keys` and **passwordless sudo**. No password by default,
  so login is SSH keys only. Root has no password and can't log in.
- **Disk:** the whole disk, GPT, one ext4 `/` (plus the EFI or BIOS boot
  partition). **No swap**, since k3s wants it off.
- **Hostname** `node-xxxxxx`, the last 6 hex digits of the MAC address of the
  network card that has a connected link (cable plugged in and up). Bridges,
  VPN and other virtual interfaces don't count. If more than one card has a
  link, the one the installer got its network through wins. Machines
  installed from the same stick never clash, and you can
  match them to your router's DHCP leases. The console login screen shows the
  machine's IP address.
- **Never sleeps:** closing a laptop's lid does nothing (on battery, on
  power or docked), the sleep and hibernate keys do nothing, and suspend and
  hibernate are turned off and masked, so old laptops work as nodes. The
  power button still shuts down cleanly.
- **Bonjour name:** each node answers for `node-xxxxxx.local`, so from your
  Mac `ssh brian@node-xxxxxx.local` works with no DNS setup. Set `MDNS=false`
  to leave this out.
- **Network:** DHCP on every wired network card, whatever the card is called
  and whichever port the cable is in (systemd-networkd, with
  systemd-resolved for DNS). The node counts as online once any one card has
  an address, and it sends its hostname to the router. Give each machine
  a DHCP reservation in your router, then put those IPs in
  `inventory/homelab/hosts.yml` as each node's `ansible_host`, with
  `ansible_user: brian`.

### Hardening

- SSH: public keys only (`AuthenticationMethods publickey`), only `brian`
  (`AllowUsers`), no root login, no passwords or keyboard-interactive, 3 tries
  per connection, and no X11, agent or TCP forwarding or tunnels. If you want
  SSH port forwarding later, flip `AllowTcpForwarding` in
  `files/sshd-hardening.conf`.
- Root and `brian` passwords locked (unless you set a password, below).
- Inbound firewall (nftables), default drop. Open: SSH (rate-limited), the k3s
  cluster ports (6443 API, 2379-2380 etcd, 10250 kubelet, 8472/udp flannel
  VXLAN, 51820-51821/udp flannel WireGuard, 5001 embedded registry), mDNS
  (5353/udp, only when `MDNS=true`), ICMP, DHCP replies, and anything from the
  k3s pod and service networks (10.42.0.0/16, 10.43.0.0/16) or their
  interfaces. Forwarded traffic (pods, NodePorts, the k3s load balancer) isn't
  filtered here; k3s manages that.
  Rules are in `files/nftables.conf`; they replace only their own table, and
  stopping `nftables.service` removes only that table, so k3s's rules survive.
- Kernel settings (`files/sysctl-hardening.conf`): hide kernel pointers and
  dmesg from users, restrict ptrace, no magic SysRq, no unprivileged BPF,
  hardened BPF JIT, protected links/FIFOs, no core dumps of setuid programs,
  SYN cookies, ignore ICMP redirects and source routing. Nothing that conflicts
  with the IP forwarding and bridge settings the k3s role sets.
- Unused network protocols and filesystems blocked from loading
  (`files/modprobe-blacklist.conf`: DCCP, RDS, TIPC, CAN, ATM, old amateur
  radio and Novell/AppleTalk stacks, cramfs, freevxfs, jffs2, hfs, hfsplus, udf,
  FireWire).
- mDNS (`files/avahi-daemon.conf`): answers only for the node's own
  `.local` name and addresses. No services are advertised (not even SSH), no
  machine details, no wide-area or reflector mode, and local programs can't
  publish through it. It only talks on the network card the node was installed
  through, never on the interfaces k3s creates. If you later move the cable to
  a different port, change `allow-interfaces` in `/etc/avahi/avahi-daemon.conf`
  (or reinstall). The server holding the k3s API virtual IP also announces
  that address under its own name while it holds it.
- Secure Boot: on UEFI machines the signed shim and GRUB are installed and
  used, with the shim also at the fallback path `EFI/BOOT/BOOTX64.EFI`, so the
  node boots with Secure Boot on. Nothing unsigned is added to the boot chain
  (no custom kernel or modules). The console status shows whether Secure Boot
  is on.
- AppArmor installed (Debian enables it by default).
- Security updates installed automatically by `unattended-upgrades` (Debian's
  default policy: security updates only, no automatic reboots).

## Build the image

Docker is the only requirement (works on macOS and Linux):

```sh
cd installer
./build-in-docker.zsh
```

Or natively on Debian/Ubuntu:

```sh
sudo apt install xorriso cpio curl openssl
cd installer
./build.sh
```

Either way, the result is `installer/out/homelab-debian-<version>-amd64-netinst.iso`
plus a `.sha512` next to it. The build:

1. fetches your SSH keys from GitHub (and fails if there are none, since the
   machine would be unreachable),
2. downloads the current Debian amd64 netinst image into `installer/cache/`
   and checks it against Debian's published SHA-512 sums,
3. adds the answers file and setup scripts to the installer, sets the boot
   menu to start the automated install after 10 seconds, in both BIOS and UEFI
   mode, and writes a new image that still boots from USB.

**Keys are baked in at build time**, not fetched during the install. That way
the install doesn't depend on reaching GitHub, every machine from one stick
gets exactly the keys you saw when you built it, and nobody who can tamper
with the network during the install can swap them. The catch: if you add or
remove a key on GitHub, rebuild the image.

## Write it to a USB stick

Any stick of 1 GB or more. Everything on it is erased.

**macOS:** plug in the stick and run

```sh
cd installer
./write-usb.zsh            # writes the newest image in out/; or give a .iso path
```

It checks the image against its `.sha512`, lists only external, writable
drives (never your Mac's own disk or the one it booted from), asks you to pick
one by number, shows what's on it, and writes only after you type the drive's
name (e.g. `disk4`) back. sudo asks for your Mac password for the write. Then
it reads the drive back to check it matches the image (`--no-verify` skips
that) and ejects it. If macOS pops up "The disk you inserted was not
readable" during the write, click Ignore; that's normal for an installer
stick.

**macOS by hand**, if you'd rather:

```sh
diskutil list external        # find the stick, e.g. /dev/disk4
diskutil unmountDisk /dev/disk4
sudo dd if=out/homelab-debian-*-netinst.iso of=/dev/rdisk4 bs=4m
diskutil eject /dev/disk4
```

**Linux:**

```sh
lsblk                                 # find the stick, e.g. /dev/sdb
sudo dd if=out/homelab-debian-*-netinst.iso of=/dev/sdb bs=4M status=progress conv=fsync
```

Or use balenaEtcher or Raspberry Pi Imager ("Use custom"), or Rufus in DD mode
on Windows. Double-check the device name: `dd` to the wrong disk erases it.

## Install a machine

1. Plug in the stick and a network cable (the installer downloads packages, so
   it needs internet; Wi-Fi isn't set up).
2. Boot from the stick (often F12, F11 or Esc at power-on). Secure Boot can
   stay on.
3. Walk away.
4. When it **powers off**, it's done. Remove the stick and power it on.

It powers off instead of rebooting on purpose: a reboot with the stick still
in could start the install again. Set `FINISH=reboot` if you'd rather it
reboot.

Which disk: set nothing and it picks the first **internal** disk that is at
least 8 GiB, NVMe before SATA, never the stick it booted from and never a
removable drive. If it can't find one, the installer stops and asks instead of
guessing. To force a disk, set `TARGET_DISK=/dev/sda` and rebuild.

### If a node doesn't answer

Plug a monitor into it. You don't need to log in: above the login prompt it
shows its hostname, each network card with its link state, MAC and IPv4
address, whether Secure Boot is on, whether SSH, the firewall and mDNS are
running, and any network card firmware errors. It refreshes every minute; press Enter to redraw it.

- **No login prompt at all,** "No bootable device", or a Secure Boot
  violation: the installed system didn't boot. Images built before the Secure
  Boot fix put an unsigned boot loader on the disk, which Secure Boot
  firmware refuses; reinstall from a new image (or turn Secure Boot off).
  Otherwise check the firmware's boot list for the "debian" entry and, on
  Dell OptiPlex models, that SATA Operation is set to AHCI rather than RAID.
- **A card shows `up` but "no IPv4 address":** DHCP isn't answering on it.
- **All cards `down`:** the cable, or a card that needs firmware (look for the
  firmware line).
- **Everything looks right:** compare the IPv4 address with the one you're
  connecting to; your router's client list can show an old address from the
  install.

The login prompt only lets you in if you built the image with a console
password (`ADMIN_PASSWORD_HASH`).

## Find the installed machines

Once a machine has been installed and powered back on, run this on your Mac
(or any Linux box) on the same network:

```sh
cd installer
./discover-nodes.zsh            # or: ./discover-nodes.zsh --yaml
```

It needs nothing beyond what macOS ships with, and your SSH key loaded (as
for any SSH login). It prints something like:

```
Looking for SSH on 192.168.1.0/24 on en0 (254 addresses)...
5 address(es) have SSH open. Logging in as brian...
HOSTNAME     IP             MAC                INSTALLED
node-0e1f22  192.168.1.9    3c:ec:ef:0e:1f:22  2026-12-26T03:11:40Z
node-a4b5c6  192.168.1.21   3c:ec:ef:a4:b5:c6  2026-12-26T03:11:40Z

2 node(s) found on 192.168.1.0/24.
3 other SSH host(s) aren't nodes; -v lists them.
```

`--yaml` adds `ansible_host` lines to paste into
`inventory/homelab/hosts.yml`. `-s 192.168.1.0/24` scans a different subnet,
`-i ~/.ssh/key` picks the SSH key, and `-v` lists the other SSH devices and
why they were left out.

How it tells nodes apart: it tries every address on your subnet for an open
SSH port, logs in to each as `brian` with your key, and lists only the ones
that let you in and have `/etc/homelab-build-info`, which this installer
writes. So a NAS or router with SSH doesn't show up. It reads the hostname and
that file, and changes nothing. It doesn't check or save host keys, because
every reinstall gives a node a new one.

Once you know a node's name, you can also reach it by its Bonjour name, e.g.
`ssh brian@node-a4b5c6.local` (see `MDNS` in Settings).

## Settings

Defaults are in [`config.env`](config.env). To change one, either create
`installer/config.local.env` (git-ignored) with the lines you want to override,
or set it when you build, e.g. `HOSTNAME_PREFIX=k3s ./build-in-docker.zsh`.

Nothing needs filling in: the user (`brian`) and GitHub account (`devinsba`)
are already set. Things you might want to change:

| Setting | Default | What it does |
|---|---|---|
| `ADMIN_PASSWORD_HASH` | empty (password locked) | A console password for `brian`, as a hash from `openssl passwd -6`. Handy if SSH ever breaks and you're at the keyboard. Keep it in `config.local.env`. |
| `EXTRA_AUTHORIZED_KEYS_FILE` | empty | A file of extra public keys to add after the GitHub ones. |
| `HOSTNAME_PREFIX` | `node` | Hostname prefix. Empty keeps the DHCP name. |
| `DOMAIN` | `home.arpa` | DNS domain (`home.arpa` is the standard name for home networks). |
| `TARGET_DISK` | empty (auto) | Force the install disk. |
| `TIMEZONE`, `LOCALE`, `KEYMAP` | `America/New_York`, `en_US.UTF-8`, `us` | |
| `APT_PROXY` | empty | An apt cache like `http://apt-cache:3142`, to speed up many installs. |
| `FIREWALL` | `true` | `false` installs without the nftables rules. |
| `MDNS` | `true` | Bonjour: nodes answer for `node-xxxxxx.local`. `false` leaves out avahi-daemon and keeps 5353/udp closed. |
| `FINISH` | `poweroff` | Or `reboot`. |
| `BOOT_TIMEOUT` | `10` | Seconds before the boot menu starts the install. |
| `DEBIAN_ISO` | empty (download) | Use a Debian amd64 netinst `.iso` you already have. |

## How it works

The scripts you run on your Mac (`build-in-docker.zsh`, `write-usb.zsh`,
`discover-nodes.zsh`) are zsh, the macOS default shell. `build.sh` and
everything under `files/` stay bash or POSIX sh, because they run inside the
Debian build container or the Debian installer.


| File | Role |
|---|---|
| `build.sh` | Fetches keys and the Debian image, fills in the templates, appends them to the installer's initrd, writes the new ISO with `xorriso -boot_image any replay` so BIOS, UEFI and USB booting carry over. |
| `templates/preseed.cfg.in` | The installer's answers file. It sits in the initrd, so it's read before the first question. |
| `templates/isolinux.cfg.in`, `templates/grub.cfg.in` | BIOS and UEFI boot menus: one entry, automated install, after a countdown. |
| `files/partman-early.sh` | Runs just before partitioning: picks the disk and the EFI or BIOS layout. |
| `files/late.sh` | Runs at the end of the install: SSH keys, sudo, locks passwords, SSH/kernel/firewall hardening, hostname. |
| `files/pick-iface.sh` | Picks the network card the hostname (and mDNS) use. |
| `files/avahi-daemon.conf` | mDNS settings: the node's own name only. |
| `files/avahi-interfaces.sh` | Points mDNS at the physical network cards at every start. |
| `files/networkd-wired.network` | DHCP on every wired network card. |
| `files/console-status.sh` | Network status on the console login screen. |
| `files/logind-no-sleep.conf`, `files/sleep-disabled.conf` | Lid switch ignored, no suspend or hibernate. |
| `build-in-docker.zsh` | Runs `build.sh` in a Debian container, from your Mac. |
| `write-usb.zsh` | Writes the image to a flash drive on macOS, after asking which one. |
| `discover-nodes.zsh` | Finds installed nodes on your network (runs on your Mac, not on the nodes). |
| `test/` | Smoke tests (see below). |

The installed machine keeps a note of how it was built in
`/etc/homelab-build-info`.

## Tests

`test/make-stand-in-iso.sh` builds a small fake "Debian" image with Debian's
exact file layout and boot setup, but a test program in place of the real
installer. `test/qemu-smoke.sh` boots `build.sh`'s output from it as a USB
stick in QEMU, in BIOS and in UEFI mode, next to an NVMe disk, a virtio disk
and a too-small disk, and checks that the boot menu passes the right options,
the answers file and scripts are in place, and the disk picker chooses the
right disk and never the stick. `test/write-usb-test.sh` runs `write-usb.zsh` on Linux against stand-ins
for `diskutil`, `dd` and `sudo` (in `test/fake-macos/`) and fake drives.
`test/pick-iface-test.sh` checks which network card
the hostname comes from, against fake network setups (one card linked, two
linked, bridges and VPNs, nothing linked). These don't need Debian's servers
and don't run a real install.

The full test is a real install into a VM, e.g. with QEMU:

```sh
qemu-img create -f qcow2 disk.qcow2 20G
# Drop the -bios line to test BIOS mode; the OVMF path varies by distro.
qemu-system-x86_64 -enable-kvm -m 2048 -machine q35 \
  -bios /usr/share/ovmf/OVMF.fd \
  -drive file=disk.qcow2,if=virtio \
  -drive file=out/homelab-debian-*-netinst.iso,if=none,id=usb,format=raw \
  -device qemu-xhci -device usb-storage,drive=usb \
  -nic user,hostfwd=tcp::2222-:22
# when it powers off, start it again without the usb lines, then:
ssh -p 2222 brian@localhost
```

## Not covered

- Only amd64 PCs. Raspberry Pis and other ARM boards install differently.
- Static IPs: use DHCP reservations instead.
- Disk encryption: an unattended reboot can't type a passphrase, so it's off.
- The Debian image's checksum list is fetched over HTTPS but its GPG signature
  isn't checked.
