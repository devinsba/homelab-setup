#!/bin/sh
# Runs inside the Debian installer (busybox sh) as preseed/late_command, after
# packages are installed and before the boot loader. The new system is mounted
# at /target. Sets up SSH access, sudo and the hardening for a homelab node.
set -e

# TARGET_ROOT, HOMELAB_SRC and SYSFS_NET exist only so this can be tested outside the
# installer.
T=${TARGET_ROOT:-/target}
SRC=${HOMELAB_SRC:-/homelab}

# shellcheck disable=SC1091
. "$SRC/settings.env"

log() {
	logger -t homelab "$*" 2>/dev/null || true
	echo "homelab: $*" >&2
}

# in-target sends a command's output to the installer log, so read values with
# a plain chroot and run actions with in-target (it sets up /proc and friends).
target_out() { chroot "$T" "$@"; }

install_file() { # mode src dest
	mkdir -p "$(dirname "$T$3")"
	cp "$2" "$T$3"
	chmod "$1" "$T$3"
	chown 0:0 "$T$3"
}

# --- SSH keys for the admin user ---------------------------------------------
home=$(target_out getent passwd "$ADMIN_USER" | cut -d: -f6)
[ -n "$home" ] || { log "user $ADMIN_USER missing"; exit 1; }
mkdir -p "$T$home/.ssh"
cp "$SRC/authorized_keys" "$T$home/.ssh/authorized_keys"
chmod 700 "$T$home/.ssh"
chmod 600 "$T$home/.ssh/authorized_keys"
in-target chown -R "$ADMIN_USER:$ADMIN_USER" "$home/.ssh"
log "installed $(grep -c . "$SRC/authorized_keys") SSH key(s) for $ADMIN_USER"

# --- Passwordless sudo ---------------------------------------------------------
printf '%s ALL=(ALL:ALL) NOPASSWD: ALL\n' "$ADMIN_USER" > "$T/etc/sudoers.d/90-$ADMIN_USER"
chmod 440 "$T/etc/sudoers.d/90-$ADMIN_USER"
in-target visudo -cqf "/etc/sudoers.d/90-$ADMIN_USER" || log "WARNING: visudo rejected the sudoers drop-in"

# No password given at build time: lock it. Login is SSH keys only.
if [ "$LOCK_PASSWORD" = true ]; then
	in-target passwd -q -l "$ADMIN_USER" >/dev/null
	log "password for $ADMIN_USER locked (key-only)"
fi
# Root never gets a password (passwd/root-login false); make that explicit.
in-target passwd -q -l root >/dev/null

# --- SSH daemon ----------------------------------------------------------------
sed "s/@@ADMIN_USER@@/$ADMIN_USER/g" "$SRC/sshd-hardening.conf" > "$SRC/sshd.conf.rendered"
install_file 644 "$SRC/sshd.conf.rendered" /etc/ssh/sshd_config.d/10-homelab.conf
mkdir -p "$T/run/sshd"
# A broken drop-in would leave the machine unreachable, so if sshd rejects it,
# fall back to Debian's defaults (the password is locked either way).
if ! in-target sshd -t; then
	log "WARNING: sshd rejected the hardening drop-in; removing it"
	rm -f "$T/etc/ssh/sshd_config.d/10-homelab.conf"
fi

# --- Kernel and module hardening -----------------------------------------------
install_file 644 "$SRC/sysctl-hardening.conf" /etc/sysctl.d/80-homelab-hardening.conf
install_file 644 "$SRC/modprobe-blacklist.conf" /etc/modprobe.d/homelab-blacklist.conf

# --- Firewall ------------------------------------------------------------------
if [ "$FIREWALL" = true ]; then
	# The ruleset is syntax-checked at build time (the installer's kernel may
	# lack nf_tables). If it ever fails to load at boot, the service fails and
	# traffic is not blocked, so SSH still works.
	if [ "$MDNS" = true ]; then
		cp "$SRC/nftables.conf" "$SRC/nftables.conf.rendered"
	else
		grep -v '# mdns$' "$SRC/nftables.conf" > "$SRC/nftables.conf.rendered"
	fi
	install_file 755 "$SRC/nftables.conf.rendered" /etc/nftables.conf
	install_file 644 "$SRC/nftables-override.conf" /etc/systemd/system/nftables.service.d/homelab.conf
	in-target systemctl enable nftables.service
	log "nftables firewall enabled"
else
	in-target systemctl disable nftables.service || true
fi

# --- Hostname from the MAC of the interface with a connected link --------------
# Candidates are physical network cards (they have a device behind them, so
# lo, bridges and VPN interfaces are skipped) whose link is up (carrier = 1).
# If more than one has a link, the one carrying the default route wins, then
# the first by name. If none reports a link, fall back to the default-route
# interface, then to the first physical card.
# shellcheck disable=SC1091
. "$SRC/pick-iface.sh"

iface=$(linked_iface)
if [ -z "$iface" ] || [ ! -r "$NET/$iface/address" ]; then
	log "WARNING: no network card found"
	iface=
fi

if [ -n "$HOSTNAME_PREFIX" ] && [ -n "$iface" ]; then
	mac=$(tr -d ':' < "$NET/$iface/address")
	suffix=$(echo "$mac" | tail -c 7)
	name="$HOSTNAME_PREFIX-$suffix"
	echo "$name" > "$T/etc/hostname"
	if grep -q '^127\.0\.1\.1' "$T/etc/hosts"; then
		sed -i "s/^127\.0\.1\.1.*/127.0.1.1\t$name.$DOMAIN\t$name/" "$T/etc/hosts"
	else
		printf '127.0.1.1\t%s.%s\t%s\n' "$name" "$DOMAIN" "$name" >> "$T/etc/hosts"
	fi
	log "hostname set to $name (from $iface)"
elif [ -n "$HOSTNAME_PREFIX" ]; then
	log "keeping the installer's hostname"
fi

# --- Secure Boot: signed boot chain on UEFI machines ---------------------------
# The signed GRUB, the shim that Secure Boot firmware trusts, and efibootmgr
# (which writes the firmware's boot entry) only come in as recommended
# packages, and this image installs none of those. Without them the
# installer puts an unsigned GRUB on the disk: it boots with Secure Boot off,
# but firmware with Secure Boot on refuses it. So install them, then reinstall
# the boot loader through the shim, also at the fallback path
# EFI/BOOT/BOOTX64.EFI that firmware tries when it has no boot entry.
EFI_FW=${EFI_FW_DIR:-/sys/firmware/efi}
if [ -d "$EFI_FW" ]; then
	if in-target sh -c 'DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends shim-signed grub-efi-amd64-signed efibootmgr'; then
		in-target sh -c 'echo "grub-efi-amd64 grub2/force_efi_extra_removable boolean true" | debconf-set-selections'
		gi="in-target grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=debian --uefi-secure-boot"
		# --force-extra-removable is a Debian addition; if this grub-install
		# doesn't know it, the debconf setting above still has the package
		# scripts keep the fallback copy.
		if { $gi --force-extra-removable || $gi; } && in-target update-grub; then
			for f in EFI/debian/shimx64.efi EFI/debian/grubx64.efi EFI/BOOT/BOOTX64.EFI; do
				[ -f "$T/boot/efi/$f" ] || log "WARNING: $f missing on the EFI partition"
			done
			log "boot loader: signed shim and GRUB installed (Secure Boot ready)"
		else
			log "WARNING: reinstalling GRUB through the shim failed; Secure Boot may refuse to boot"
		fi
	else
		log "WARNING: could not install the signed boot loader; turn Secure Boot off to boot"
	fi
fi

# --- Networking: DHCP on every wired card -----------------------------------------
# The installer configures only the card it used, under the name that card had
# in the installer (in /etc/network/interfaces). If the installed system names
# it differently, the node comes up with no network. So hand networking to
# systemd-networkd with DHCP on every wired card instead, whatever its name.
# systemd-resolved is needed for DNS from DHCP. If it can't be installed, keep
# the installer's own setup rather than leave the node with no DNS.
if in-target sh -c 'DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends systemd-resolved'; then
	install_file 644 "$SRC/networkd-wired.network" /etc/systemd/network/20-homelab-wired.network
	install_file 644 "$SRC/networkd-wait-online-any.conf" /etc/systemd/system/systemd-networkd-wait-online.service.d/homelab.conf
	install_file 644 "$SRC/resolved-homelab.conf" /etc/systemd/resolved.conf.d/homelab.conf
	if [ -f "$T/etc/network/interfaces" ]; then
		cp "$T/etc/network/interfaces" "$T/etc/network/interfaces.installer"
	fi
	printf '%s\n' '# Managed by homelab-setup/installer. Wired cards are set up by' \
		'# systemd-networkd (/etc/systemd/network/20-homelab-wired.network).' \
		'# The installer'"'"'s original file is interfaces.installer.' \
		'auto lo' 'iface lo inet loopback' > "$T/etc/network/interfaces"
	in-target systemctl enable systemd-networkd.service systemd-resolved.service
	log "networking: DHCP on every wired card via systemd-networkd"
else
	log "WARNING: could not install systemd-resolved; keeping the installer's network setup"
fi

# --- Never sleep: laptops keep running with the lid closed ---------------------
install_file 644 "$SRC/logind-no-sleep.conf" /etc/systemd/logind.conf.d/homelab-no-sleep.conf
install_file 644 "$SRC/sleep-disabled.conf" /etc/systemd/sleep.conf.d/homelab-no-sleep.conf
in-target systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target
log "sleep: lid switch ignored, suspend and hibernate off"

# --- Console status: network state on the login screen --------------------------
install_file 755 "$SRC/console-status.sh" /usr/local/libexec/homelab-console-status
install_file 644 "$SRC/console-status.service" /etc/systemd/system/homelab-console-status.service
install_file 644 "$SRC/console-status.timer" /etc/systemd/system/homelab-console-status.timer
in-target systemctl enable homelab-console-status.timer

# --- mDNS (Bonjour), so <hostname>.local resolves from a Mac --------------------
# avahi-daemon answers for this machine's own name and nothing else: no
# services are advertised, nothing about the machine is published beyond its
# addresses, and it only talks on physical network cards, never on the
# interfaces k3s creates. The card list is worked out again at every start
# (homelab-avahi-interfaces), so a renamed card or a moved cable still works.
if [ "$MDNS" = true ]; then
	if [ -n "$iface" ]; then
		allow="allow-interfaces=$iface"
	else
		allow="# allow-interfaces: no network card found at install time"
	fi
	sed "s|@@ALLOW_INTERFACES@@|$allow|" "$SRC/avahi-daemon.conf" > "$SRC/avahi-daemon.conf.rendered"
	install_file 644 "$SRC/avahi-daemon.conf.rendered" /etc/avahi/avahi-daemon.conf
	# Advertise no services (Debian ships none here, but make sure).
	rm -f "$T"/etc/avahi/services/*.service
	install_file 755 "$SRC/avahi-interfaces.sh" /usr/local/libexec/homelab-avahi-interfaces
	install_file 644 "$SRC/avahi-interfaces.conf" /etc/systemd/system/avahi-daemon.service.d/homelab-interfaces.conf
	in-target systemctl enable avahi-daemon.service
	log "mDNS enabled on the physical network cards"
fi

# Show the IP address on the console login screen, so a monitor is enough to
# find the machine.
if ! grep -q '\\4' "$T/etc/issue"; then
	printf 'IPv4: \\4\n\n' >> "$T/etc/issue"
fi

# Record how this machine was built.
install_file 644 "$SRC/build-info.txt" /etc/homelab-build-info

log "late command finished"
