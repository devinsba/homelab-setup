#!/usr/bin/env zsh
# Write the installer image to a USB flash drive, on macOS.
#
#   ./write-usb.zsh                 newest image in out/, asks which drive
#   ./write-usb.zsh path/to.iso
#
# It lists only external, physical, writable drives (never your Mac's own
# disk or the disk it booted from), asks you to pick one, shows what's on it,
# and only writes after you type the drive's name back. Then it checks what
# it wrote against the image and ejects the drive.
#
# Needs sudo for the write itself. Uses only what ships with macOS
# (zsh, diskutil, dd, shasum).
emulate -R zsh
setopt err_exit no_unset pipe_fail

HERE=${0:A:h}

die() { print -ru2 -- "error: $*"; exit 1 }

usage() {
	print -r -- 'Usage: write-usb.zsh [--no-verify] [image.iso]

  image.iso     the image to write (default: newest out/homelab-*.iso)
  --no-verify   skip reading the drive back to check it'
}

verify=true
iso=
while (( $# )); do
	case $1 in
		--no-verify) verify=false ;;
		-h|--help) usage; exit 0 ;;
		-*) print -ru2 -- "unknown option: $1"; usage >&2; exit 2 ;;
		*) [[ -z $iso ]] || die "give one image"; iso=$1 ;;
	esac
	shift
done

[[ $(uname -s) == Darwin ]] || die "this script is for macOS (it uses diskutil); see README.md for Linux"

# --- The image ------------------------------------------------------------------
if [[ -z $iso ]]; then
	# Newest first; (N) means no error when nothing matches.
	typeset -a found=( $HERE/out/homelab-*.iso(N.om) )
	(( ${#found} )) || die "no image in $HERE/out; run ./build-in-docker.zsh first, or give the .iso"
	iso=${found[1]}
fi
[[ -f $iso ]] || die "$iso not found"
iso_bytes=$(stat -f %z "$iso")
iso_name=${iso:t}

iso_sum=
if [[ -f $iso.sha512 ]]; then
	print -r -- "Checking $iso_name against its .sha512..."
	(cd "${iso:h}" && shasum -a 512 -c "$iso_name.sha512" >/dev/null) ||
		die "$iso_name doesn't match $iso_name.sha512; rebuild it"
	iso_sum=$(cut -d' ' -f1 < "$iso.sha512")
fi

# --- Which drives qualify ---------------------------------------------------------
info_field() { # "diskutil info" output, field name -> value
	awk -v k="$2" '{
		i = index($0, ":"); if (!i) next
		key = substr($0, 1, i - 1); sub(/^ +/, "", key)
		if (key == k) { v = substr($0, i + 1); sub(/^ +/, "", v); sub(/ +$/, "", v); print v; exit }
	}' <<<"$1"
}

boot_disk=$(info_field "$(diskutil info / 2>/dev/null)" "Part of Whole")

typeset -a disks labels sizes
for d in ${(f)"$(diskutil list external physical 2>/dev/null | awk '/^\/dev\/disk[0-9]+/ { print $1 }')"}; do
	[[ -n $d ]] || continue
	id=${d#/dev/}
	[[ $id == "$boot_disk" ]] && continue
	info=$(diskutil info "$d" 2>/dev/null) || continue
	[[ $(info_field "$info" "Whole") == Yes ]] || continue
	[[ $(info_field "$info" "Device Location") == External ]] || continue
	[[ $(info_field "$info" "Media Read-Only") == Yes ]] && continue
	name=$(info_field "$info" "Device / Media Name")
	proto=$(info_field "$info" "Protocol")
	size_line=$(info_field "$info" "Disk Size")
	bytes=$(sed -n 's/.*(\([0-9][0-9]*\) Bytes).*/\1/p' <<<"$size_line")
	[[ -n $bytes ]] || continue
	disks+=("$id")
	sizes+=("$bytes")
	labels+=("$(printf '%-8s %-28s %10s  %s' "$id" "${name:-unknown}" "${size_line%% \(*}" "$proto")")
done

(( ${#disks} )) || die "no external drive found; plug in the flash drive and try again"

print
print -r -- "Image: $iso_name $(( iso_bytes / 1024 / 1024 )) MB"
print
print "External drives:"
for (( i = 1; i <= ${#disks}; i++ )); do
	print -r -- "  $i) ${labels[$i]}"
done
print

# --- Ask ------------------------------------------------------------------------
read -r "pick?Which drive should be erased and written? (number, or Enter to cancel): " </dev/tty
[[ -n $pick ]] || { print "Cancelled. Nothing was written."; exit 1 }
if [[ $pick != <-> ]] || (( pick < 1 || pick > ${#disks} )); then
	die "no drive $pick"
fi
disk=${disks[$pick]}
bytes=${sizes[$pick]}

(( bytes >= iso_bytes )) || die "$disk is smaller than the image"

print
print -r -- "This ERASES everything on $disk:"
diskutil list "/dev/$disk" | sed 's/^/    /'
if (( bytes > 256 * 1000 * 1000 * 1000 )); then
	print -r -- "    Note: $disk is larger than 256 GB, which is unusual for a flash drive. Make sure it's the right one."
fi
print
read -r "confirm?Type $disk to confirm: " </dev/tty
[[ $confirm == "$disk" ]] || { print "Cancelled. Nothing was written."; exit 1 }

# --- Write ------------------------------------------------------------------------
print
print -r -- "Unmounting $disk..."
diskutil unmountDisk "/dev/$disk" >/dev/null

typeset -a progress=()
if dd if=/dev/zero of=/dev/null count=1 status=progress >/dev/null 2>&1; then
	progress=(status=progress)
fi

print -r -- "Writing $iso_name to $disk (sudo may ask for your Mac password)..."
# /dev/rdiskN is the raw device: much faster than /dev/diskN.
sudo dd if="$iso" of="/dev/r$disk" bs=4m $progress
sync

if [[ $verify == true ]]; then
	print "Checking what was written..."
	# Read back exactly as many bytes as the image has, in whole 4 MiB blocks.
	# head stops reading early, so dd may end on SIGPIPE; that's expected.
	blocks=$(( (iso_bytes + 4194303) / 4194304 ))
	written_sum=$( { sudo dd if="/dev/r$disk" bs=4m count=$blocks 2>/dev/null || true } |
		head -c $iso_bytes | shasum -a 512 | cut -d' ' -f1 )
	[[ -n $iso_sum ]] || iso_sum=$(shasum -a 512 < "$iso" | cut -d' ' -f1)
	[[ $written_sum == "$iso_sum" ]] ||
		die "what's on $disk doesn't match the image. Try writing again, or another drive."
	print "The drive matches the image."
fi

diskutil eject "/dev/$disk" >/dev/null 2>&1 || true
print
print -r -- "Done. $disk is ejected and ready to boot. Booting it ERASES a disk on that machine."
