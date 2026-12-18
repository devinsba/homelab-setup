#!/bin/sh
# Runs inside the Debian installer (busybox sh) as partman/early_command.
# Picks the install disk and the partition recipe, then hands both to partman
# and grub-installer through debconf. Nothing here writes to a disk.
set -e

# shellcheck disable=SC1091
. /homelab/settings.env

log() {
	logger -t homelab "$*" 2>/dev/null || true
	echo "homelab: $*" >&2
}

# Whole-disk name (e.g. sdb) holding the installer media, if we can tell.
media_disk() {
	dev=$(awk '$2 == "/cdrom" { print $1; exit }' /proc/mounts)
	[ -n "$dev" ] || return 0
	name=${dev#/dev/}
	if [ -e "/sys/class/block/$name/partition" ]; then
		basename "$(readlink -f "/sys/class/block/$name/..")"
	else
		echo "$name"
	fi
}

# 8 GiB in 512-byte sectors.
MIN_SECTORS=16777216

usable() {
	name=$1
	[ "$name" = "$MEDIA" ] && return 1
	case $name in
		sr*|fd*|loop*|ram*|zram*|md*|dm-*|nbd*|mmcblk*boot*) return 1 ;;
	esac
	[ "$(cat "/sys/block/$name/removable" 2>/dev/null)" = 1 ] && return 1
	size=$(cat "/sys/block/$name/size" 2>/dev/null || echo 0)
	[ "$size" -ge "$MIN_SECTORS" ] || return 1
	return 0
}

pick_disk() {
	disks=$(list-devices disk 2>/dev/null || true)
	# NVMe first (usually the boot drive in a mini PC), then everything else.
	for d in $disks; do
		case $d in /dev/nvme*) usable "${d#/dev/}" && { echo "$d"; return 0; } ;; esac
	done
	for d in $disks; do
		case $d in /dev/nvme*) ;; *) usable "${d#/dev/}" && { echo "$d"; return 0; } ;; esac
	done
	return 1
}

MEDIA=$(media_disk)
log "installer media disk: ${MEDIA:-unknown}"

if [ -n "$TARGET_DISK" ]; then
	DISK=$TARGET_DISK
	log "using TARGET_DISK from config: $DISK"
elif DISK=$(pick_disk); then
	log "picked install disk: $DISK"
else
	# Leave partman-auto/disk unset: the installer then stops and asks,
	# instead of guessing and wiping something it shouldn't.
	log "no suitable install disk found; the installer will ask"
	exit 0
fi

# shellcheck disable=SC2016 # $iflabel{} etc. are partman syntax, not shell
if [ -d /sys/firmware/efi ]; then
	RECIPE='homelab :: 512 512 512 free $iflabel{ gpt } $reusemethod{ } method{ efi } format{ } . 4096 10000 -1 ext4 method{ format } format{ } use_filesystem{ } filesystem{ ext4 } mountpoint{ / } .'
	log "firmware: UEFI"
else
	RECIPE='homelab :: 1 1 1 free $iflabel{ gpt } $reusemethod{ } method{ biosgrub } . 4096 10000 -1 ext4 method{ format } format{ } use_filesystem{ } filesystem{ ext4 } mountpoint{ / } .'
	log "firmware: BIOS"
fi

debconf-set partman-auto/disk "$DISK"
debconf-set partman-auto/expert_recipe "$RECIPE"
debconf-set grub-installer/bootdev "$DISK"
