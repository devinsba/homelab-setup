#!/usr/bin/env bash
# Build a small stand-in for the Debian netinst ISO, with the same file layout
# and the same BIOS + UEFI + hybrid-USB boot setup that Debian uses, but with
# a test initrd instead of the real installer. Used by qemu-smoke.sh to check
# that build.sh's remastered image still boots both ways and that the
# installer would see the preseed and pick the right disk.
#
# Needs (Debian/Ubuntu): xorriso isolinux syslinux-common grub-efi-amd64-bin
# mtools dosfstools busybox-static cpio, and a Linux kernel image.
#
#   test/make-stand-in-iso.sh <vmlinuz> <out.iso> [modules-dir]
#
# modules-dir, if given, holds uncompressed .ko files for drivers your kernel
# builds as modules (USB storage, NVMe, isofs). They are loaded in the order
# listed in modules-dir/load-order.
set -euo pipefail
KERNEL=$1
OUT=$2
MODS=${3:-}
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
root=$W/iso
mkdir -p "$root"/{install.amd,isolinux,boot/grub,EFI/boot,.disk}

# --- Test "installer": prints what it sees, runs the disk picker, powers off --
ird=$W/initrd
mkdir -p "$ird"/{bin,dev,proc,sys,cdrom,tmp,var/log}
cp /bin/busybox "$ird/bin/busybox"
for a in sh mount umount cat ls grep awk sed basename readlink dirname sleep \
	poweroff echo head tail tr cut find blkid logger mkdir insmod; do
	ln -s busybox "$ird/bin/$a"
done
if [ -n "$MODS" ]; then
	mkdir -p "$ird/mods"
	cp "$MODS"/*.ko "$MODS/load-order" "$ird/mods/"
fi
cat > "$ird/bin/list-devices" <<'EOF'
#!/bin/sh
# stand-in for d-i's list-devices: whole disks only
for d in /sys/block/*; do
	n=${d##*/}
	[ -e "$d/device" ] && echo "/dev/$n"
done
EOF
cat > "$ird/bin/debconf-set" <<'EOF'
#!/bin/sh
echo "DEBCONF-SET $1=$2"
EOF
cat > "$ird/init" <<'EOF'
#!/bin/sh
export PATH=/bin
mount -t devtmpfs dev /dev 2>/dev/null; exec >/dev/ttyS0 2>&1
mount -t proc proc /proc
mount -t sysfs sys /sys
mount -t devtmpfs dev /dev
echo "SMOKE: cmdline: $(cat /proc/cmdline)"
if [ -d /sys/firmware/efi ]; then echo "SMOKE: firmware=uefi"; else echo "SMOKE: firmware=bios"; fi
[ -f /preseed.cfg ] && echo "SMOKE: preseed present ($(grep -c '^d-i' /preseed.cfg) d-i lines)"
grep -E 'passwd/username|exit/poweroff' /preseed.cfg | sed 's/^/SMOKE: preseed: /'
ls /homelab | tr '\n' ' ' | sed 's/^/SMOKE: homelab files: /'; echo
sed 's/^/SMOKE: settings: /' /homelab/settings.env
if [ -f /mods/load-order ]; then
	for m in $(cat /mods/load-order); do insmod "/mods/$m.ko" 2>/dev/null; done
fi
sleep 5
for dev in /dev/sd* /dev/vd* /dev/nvme*n*; do
	[ -b "$dev" ] || continue
	if mount -t iso9660 -o ro "$dev" /cdrom 2>/dev/null; then echo "SMOKE: media mounted from $dev"; break; fi
done
sh /homelab/partman-early.sh 2>&1 | sed 's/^/SMOKE: /'
echo "SMOKE: done"
poweroff -f
EOF
chmod +x "$ird/init" "$ird/bin/list-devices" "$ird/bin/debconf-set"
(cd "$ird" && find . | cpio --quiet -o -H newc -R 0:0) | gzip -9 > "$root/install.amd/initrd.gz"
cp "$KERNEL" "$root/install.amd/vmlinuz"

# --- BIOS boot: isolinux, like Debian ------------------------------------------
cp /usr/lib/ISOLINUX/isolinux.bin "$root/isolinux/"
cp /usr/lib/syslinux/modules/bios/ldlinux.c32 "$root/isolinux/"
printf 'default x\nlabel x\n  kernel /install.amd/vmlinuz\n  append initrd=/install.amd/initrd.gz\n' > "$root/isolinux/isolinux.cfg"

# --- UEFI boot: GRUB in an El Torito FAT image, finding the ISO by /.disk/info --
echo "Stand-in for Debian netinst" > "$root/.disk/info"
cat > "$W/embedded.cfg" <<'EOF'
search --file --set=root /.disk/info
set prefix=($root)/boot/grub
configfile $prefix/grub.cfg
EOF
grub-mkstandalone -O x86_64-efi -o "$root/EFI/boot/bootx64.efi" \
	--modules="part_gpt part_msdos iso9660 fat search search_fs_file configfile linux normal all_video echo" \
	"boot/grub/grub.cfg=$W/embedded.cfg"
printf 'set timeout=1\nmenuentry x {\n linux /install.amd/vmlinuz\n initrd /install.amd/initrd.gz\n}\n' > "$root/boot/grub/grub.cfg"
dd if=/dev/zero of="$root/boot/grub/efi.img" bs=1M count=8 status=none
mkfs.vfat -n EFI "$root/boot/grub/efi.img" >/dev/null
mmd -i "$root/boot/grub/efi.img" ::/EFI ::/EFI/boot
mcopy -i "$root/boot/grub/efi.img" "$root/EFI/boot/bootx64.efi" ::/EFI/boot/

(cd "$root" && find . -type f ! -path './isolinux/*' -print0 | xargs -0 md5sum > "$W/md5sum.txt") && mv "$W/md5sum.txt" "$root/md5sum.txt"

# Same xorriso call shape as Debian's debian-cd uses for amd64 images.
xorriso -as mkisofs -quiet -r -V 'Debian stand-in amd64 n' -J -joliet-long \
	-isohybrid-mbr /usr/lib/ISOLINUX/isohdpfx.bin \
	-b isolinux/isolinux.bin -c isolinux/boot.cat \
	-boot-load-size 4 -boot-info-table -no-emul-boot \
	-eltorito-alt-boot -e boot/grub/efi.img -no-emul-boot \
	-isohybrid-gpt-basdat \
	-o "$OUT" "$root"
echo "stand-in image: $OUT"
