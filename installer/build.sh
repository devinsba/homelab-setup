#!/usr/bin/env bash
# Build an unattended Debian installer ISO for homelab nodes.
#
#   ./build.sh            -> out/homelab-debian-<version>-amd64.iso
#
# Needs: bash, curl, xorriso, cpio, gzip, openssl, and sha512sum or shasum.
# On macOS or anywhere without those, use ./build-in-docker.zsh instead.
# See README.md for what the image does and how to write it to a USB stick.
set -euo pipefail
shopt -u patsub_replacement 2>/dev/null || true # bash 5.2: keep '&' literal in ${x//a/b}

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$HERE"

die() { echo "error: $*" >&2; exit 1; }
info() { echo "==> $*" >&2; }

# --- Settings: config.env, then config.local.env, then the environment --------
# Anything already set in the environment wins over both files.
env_overrides=$(export -p)
# shellcheck disable=SC1091
. ./config.env
# shellcheck disable=SC1091
[ -f ./config.local.env ] && . ./config.local.env
eval "$env_overrides"

for tool in curl xorriso cpio gzip openssl; do
	command -v "$tool" >/dev/null || die "$tool is not installed (or run ./build-in-docker.zsh)"
done
if command -v sha512sum >/dev/null; then
	sha512() { sha512sum "$@"; }
elif command -v shasum >/dev/null; then
	sha512() { shasum -a 512 "$@"; }
else
	die "need sha512sum or shasum"
fi

[[ $ADMIN_USER =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "ADMIN_USER '$ADMIN_USER' is not a valid Linux user name"
[[ -z $HOSTNAME_PREFIX || $HOSTNAME_PREFIX =~ ^[a-z0-9]([a-z0-9-]{0,48}[a-z0-9])?$ ]] ||
	die "HOSTNAME_PREFIX must be lower-case letters, digits and dashes"
[[ $DOMAIN =~ ^[A-Za-z0-9.-]+$ ]] || die "DOMAIN '$DOMAIN' looks wrong"
[[ -z $TARGET_DISK || $TARGET_DISK =~ ^/dev/[A-Za-z0-9/_-]+$ ]] || die "TARGET_DISK must look like /dev/sda"
[[ $FIREWALL == true || $FIREWALL == false ]] || die "FIREWALL must be true or false"
[[ $FINISH == poweroff || $FINISH == reboot ]] || die "FINISH must be poweroff or reboot"
[[ $MDNS == true || $MDNS == false ]] || die "MDNS must be true or false"
[[ $BOOT_TIMEOUT =~ ^[0-9]+$ && $BOOT_TIMEOUT -ge 1 ]] || die "BOOT_TIMEOUT must be a whole number of seconds, 1 or more"
for v in LOCALE KEYMAP TIMEZONE MIRROR_HOST MIRROR_DIR APT_PROXY; do
	[[ ${!v} != *[[:space:]]* ]] || die "$v must not contain spaces"
done

CACHE=$HERE/cache
WORK=$(mktemp -d "${TMPDIR:-/tmp}/homelab-iso.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$CACHE" "$HERE/out"

# --- SSH keys -----------------------------------------------------------------
# Fetched now and baked into the image, so the install doesn't depend on
# reaching GitHub, and the keys can't change underneath you mid-install.
# Rebuild the image to pick up new keys.
keys=$WORK/authorized_keys
: > "$keys"
if [ -n "$GITHUB_KEYS_USER" ]; then
	info "fetching SSH keys for GitHub user $GITHUB_KEYS_USER"
	curl -fsSL --retry 3 "https://github.com/$GITHUB_KEYS_USER.keys" >> "$keys" ||
		die "could not fetch https://github.com/$GITHUB_KEYS_USER.keys"
	echo >> "$keys"
fi
if [ -n "$EXTRA_AUTHORIZED_KEYS_FILE" ]; then
	[ -f "$EXTRA_AUTHORIZED_KEYS_FILE" ] || die "EXTRA_AUTHORIZED_KEYS_FILE $EXTRA_AUTHORIZED_KEYS_FILE not found"
	cat "$EXTRA_AUTHORIZED_KEYS_FILE" >> "$keys"
	echo >> "$keys"
fi
# Drop blank lines and comments; keep only lines that look like public keys.
grep -E '^(ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com) [A-Za-z0-9+/=]+( .*)?$' "$keys" > "$keys.clean" || true
bad=$(grep -vcE '^[[:space:]]*(#.*)?$' "$keys" || true)
good=$(grep -c . "$keys.clean" || true)
[ "$good" -gt 0 ] || die "no SSH public keys found; the installed machine would be unreachable"
[ "$good" -eq "$bad" ] || die "$((bad - good)) line(s) in the key sources don't look like SSH public keys"
mv "$keys.clean" "$keys"
info "baking in $good SSH key(s)"

# --- Password -----------------------------------------------------------------
if [ -n "$ADMIN_PASSWORD_HASH" ]; then
	[[ $ADMIN_PASSWORD_HASH == \$6\$* || $ADMIN_PASSWORD_HASH == \$y\$* ]] ||
		die "ADMIN_PASSWORD_HASH must be a crypt hash from 'openssl passwd -6'"
	password_hash=$ADMIN_PASSWORD_HASH
	lock_password=false
else
	# The installer insists on some password. Give it a random one nobody
	# ever sees; late.sh then locks the account's password entirely.
	password_hash=$(openssl rand -base64 33 | openssl passwd -6 -stdin)
	lock_password=true
fi

# --- Base ISO -----------------------------------------------------------------
if [ -n "$DEBIAN_ISO" ]; then
	[ -f "$DEBIAN_ISO" ] || die "DEBIAN_ISO $DEBIAN_ISO not found"
	base_iso=$DEBIAN_ISO
	info "using local base image $base_iso (not checksum-verified)"
else
	info "looking up the current Debian netinst image"
	curl -fsSL --retry 3 "$DEBIAN_ISO_BASE_URL/SHA512SUMS" -o "$CACHE/SHA512SUMS"
	iso_name=$(awk '$2 ~ /^debian-[0-9.]+-amd64-netinst\.iso$/ { print $2; exit }' "$CACHE/SHA512SUMS")
	[ -n "$iso_name" ] || die "no netinst image listed in $DEBIAN_ISO_BASE_URL/SHA512SUMS"
	base_iso=$CACHE/$iso_name
	grep " $iso_name\$" "$CACHE/SHA512SUMS" > "$CACHE/$iso_name.sha512"
	if [ -f "$base_iso" ] && (cd "$CACHE" && sha512 -c --quiet "$iso_name.sha512" >/dev/null 2>&1); then
		info "cached $iso_name is current"
	else
		info "downloading $iso_name"
		curl -fL --retry 3 -o "$base_iso.part" "$DEBIAN_ISO_BASE_URL/$iso_name"
		mv "$base_iso.part" "$base_iso"
		(cd "$CACHE" && sha512 -c "$iso_name.sha512") || die "checksum mismatch for $iso_name"
	fi
fi
iso_label=$(basename "$base_iso" .iso)

# Check the layout this script edits is really there.
xorriso -indev "$base_iso" -find / -type f 2>/dev/null > "$WORK/listing" || true
for f in /install.amd/vmlinuz /install.amd/initrd.gz /isolinux/isolinux.cfg /boot/grub/grub.cfg; do
	grep -qx "'$f'" "$WORK/listing" || die "$base_iso has no $f; is it a Debian amd64 netinst image?"
done

# --- Render templates ---------------------------------------------------------
render() { # template -> stdout, replacing @@NAME@@ with values
	local text
	text=$(<"$1")
	local name
	for name in ADMIN_USER ADMIN_PASSWORD_HASH DOMAIN TIMEZONE LOCALE KEYMAP \
		MIRROR_HOST MIRROR_DIR APT_PROXY BOOT_TIMEOUT BOOT_TIMEOUT_TENTHS KERNEL_ARGS FINISH_LINE MDNS_PACKAGES; do
		text=${text//@@$name@@/${!name}}
	done
	if [[ $text == *@@*@@* ]]; then
		die "unreplaced placeholder in $1: $(grep -o '@@[A-Z_]*@@' <<<"$text" | head -n 1)"
	fi
	printf '%s\n' "$text"
}

# These are read indirectly by render().
# shellcheck disable=SC2034
ADMIN_PASSWORD_HASH=$password_hash
# shellcheck disable=SC2034
BOOT_TIMEOUT_TENTHS=$((BOOT_TIMEOUT * 10))
# shellcheck disable=SC2034
KERNEL_ARGS="priority=critical"
# shellcheck disable=SC2034
if [ "$MDNS" = true ]; then MDNS_PACKAGES=" avahi-daemon"; else MDNS_PACKAGES=""; fi
# shellcheck disable=SC2034
if [ "$FINISH" = poweroff ]; then
	FINISH_LINE="d-i debian-installer/exit/poweroff boolean true"
else
	FINISH_LINE="# Reboot when done (FINISH=reboot)."
fi

extra=$WORK/initrd-extra
mkdir -p "$extra/homelab"
render templates/preseed.cfg.in > "$extra/preseed.cfg"
render templates/isolinux.cfg.in > "$WORK/isolinux.cfg"
render templates/grub.cfg.in > "$WORK/grub.cfg"

cp files/partman-early.sh files/late.sh files/sshd-hardening.conf files/sysctl-hardening.conf \
	files/modprobe-blacklist.conf files/nftables.conf files/nftables-override.conf \
	files/pick-iface.sh files/avahi-daemon.conf files/avahi-interfaces.sh files/avahi-interfaces.conf \
	files/networkd-wired.network files/networkd-wait-online-any.conf files/resolved-homelab.conf \
	files/console-status.sh files/console-status.service files/console-status.timer \
	files/logind-no-sleep.conf files/sleep-disabled.conf "$extra/homelab/"
cp "$keys" "$extra/homelab/authorized_keys"

shq() { printf "'%s'" "${1//\'/\'\\\'\'}"; } # single-quote for /bin/sh
{
	echo "# Generated by build.sh"
	echo "ADMIN_USER=$(shq "$ADMIN_USER")"
	echo "HOSTNAME_PREFIX=$(shq "$HOSTNAME_PREFIX")"
	echo "DOMAIN=$(shq "$DOMAIN")"
	echo "TARGET_DISK=$(shq "$TARGET_DISK")"
	echo "FIREWALL=$(shq "$FIREWALL")"
	echo "MDNS=$(shq "$MDNS")"
	echo "LOCK_PASSWORD=$(shq "$lock_password")"
} > "$extra/homelab/settings.env"

git_rev=$(git -C "$HERE" rev-parse --short HEAD 2>/dev/null || echo unknown)
{
	echo "Installed by homelab-setup/installer"
	echo "Built:      $(date -u +%Y-%m-%dT%H:%M:%SZ)"
	echo "Repo rev:   $git_rev"
	echo "Base image: $(basename "$base_iso")"
	echo "Admin user: $ADMIN_USER (keys from ${GITHUB_KEYS_USER:-none}${EXTRA_AUTHORIZED_KEYS_FILE:+ + $EXTRA_AUTHORIZED_KEYS_FILE})"
	echo "Firewall:   $FIREWALL"
	echo "mDNS:       $MDNS"
} > "$extra/homelab/build-info.txt"

# --- Put the preseed into the installer's initrd ------------------------------
# A preseed inside the initrd is read before the very first question, so even
# language and keyboard are answered. The kernel unpacks concatenated cpio
# archives in order, so we append ours instead of rebuilding Debian's.
info "adding preseed and scripts to the installer initrd"
xorriso -osirrox on -indev "$base_iso" \
	-extract /install.amd/initrd.gz "$WORK/initrd.orig.gz" \
	-extract /md5sum.txt "$WORK/md5sum.txt" >/dev/null 2>&1
chmod u+w "$WORK/initrd.orig.gz" "$WORK/md5sum.txt"
(cd "$extra" && find . | LC_ALL=C sort | cpio --quiet -o -H newc -R 0:0) | gzip -9 > "$WORK/initrd.extra.gz"
cat "$WORK/initrd.orig.gz" "$WORK/initrd.extra.gz" > "$WORK/initrd.gz"

# Keep the image's own integrity check ("Check the CD-ROM") passing.
update_md5() { # file-in-work path-in-iso
	local sum
	sum=$(openssl dgst -md5 -r "$WORK/$1" | cut -d' ' -f1)
	awk -v p="./${2#/}" -v s="$sum" '$2 == p { $1 = s } { print $1 "  " $2 }' "$WORK/md5sum.txt" > "$WORK/md5sum.new"
	mv "$WORK/md5sum.new" "$WORK/md5sum.txt"
}
update_md5 initrd.gz /install.amd/initrd.gz
update_md5 isolinux.cfg /isolinux/isolinux.cfg
update_md5 grub.cfg /boot/grub/grub.cfg

# --- Write the new image --------------------------------------------------------
# "-boot_image any replay" copies Debian's BIOS, UEFI and hybrid-USB boot
# setup, so the result can be written straight to a USB stick.
out=$HERE/out/homelab-$iso_label.iso
info "writing $out"
rm -f "$out"
xorriso -indev "$base_iso" -outdev "$out" \
	-map "$WORK/initrd.gz" /install.amd/initrd.gz \
	-map "$WORK/isolinux.cfg" /isolinux/isolinux.cfg \
	-map "$WORK/grub.cfg" /boot/grub/grub.cfg \
	-map "$WORK/md5sum.txt" /md5sum.txt \
	-boot_image any replay 2> "$WORK/xorriso.log" || { cat "$WORK/xorriso.log" >&2; die "xorriso failed"; }

(cd "$HERE/out" && sha512 "$(basename "$out")" > "$(basename "$out").sha512")
info "done: $out"
info "write it to a USB stick as described in README.md. Booting it ERASES a disk."
