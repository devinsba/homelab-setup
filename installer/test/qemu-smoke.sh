#!/usr/bin/env bash
# Boot a built image in QEMU as a USB stick, in BIOS and in UEFI mode, next
# to some fake disks, and check what the stand-in installer reports.
# Only meaningful for images built from make-stand-in-iso.sh output.
#
# Needs: qemu-system-x86 and ovmf.
#
#   test/qemu-smoke.sh out/homelab-standin.iso
set -euo pipefail
ISO=$1
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
OVMF_CODE=${OVMF_CODE:-/usr/share/OVMF/OVMF_CODE_4M.fd}
OVMF_VARS=${OVMF_VARS:-/usr/share/OVMF/OVMF_VARS_4M.fd}
accel=tcg
[ -w /dev/kvm ] && accel=kvm

fail=0
run() { # name firmware expected-disk extra-qemu-args...
	local name=$1 fw=$2 want=$3
	shift 3
	local log=$W/$name.log fwargs=()
	if [ "$fw" = uefi ]; then
		cp "$OVMF_VARS" "$W/$name.vars"
		fwargs=(-drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE"
			-drive "if=pflash,format=raw,file=$W/$name.vars")
	fi
	cp "$ISO" "$W/$name.stick"
	# Grow it to stick size so only the media check (not the size check) can
	# keep the installer off it.
	truncate -s 16G "$W/$name.stick"
	timeout 600 qemu-system-x86_64 -machine q35,accel=$accel -m 1024 -nographic -no-reboot \
		"${fwargs[@]}" \
		-device qemu-xhci -drive "if=none,id=stick,format=raw,file=$W/$name.stick" \
		-device usb-storage,drive=stick,bootindex=0 \
		"$@" > "$log" 2>&1 || true
	echo "--- $name"
	grep -a '^SMOKE' "$log" | tr -d '\r' || true
	local ok=1
	grep -aq "SMOKE: firmware=$fw" "$log" || ok=0
	grep -aq 'SMOKE: preseed present' "$log" || ok=0
	grep -aq 'SMOKE: cmdline: .*priority=critical' "$log" || ok=0
	grep -aq "DEBCONF-SET partman-auto/disk=$want" "$log" || ok=0
	grep -aq "DEBCONF-SET grub-installer/bootdev=$want" "$log" || ok=0
	if [ "$ok" = 1 ]; then echo "PASS $name (picked $want)"; else echo "FAIL $name"; fail=1; fi
}

qemu-img create -q -f raw "$W/big.img" 20G
qemu-img create -q -f raw "$W/nvme.img" 16G
qemu-img create -q -f raw "$W/tiny.img" 2G
disks=(-drive "if=virtio,format=raw,file=$W/big.img")
# shellcheck disable=SC2054 # commas are QEMU option syntax
nvme=(-drive "if=none,id=nv,format=raw,file=$W/nvme.img" -device nvme,serial=smoke,drive=nv)
tiny=(-drive "if=virtio,format=raw,file=$W/tiny.img")

run bios-nvme bios /dev/nvme0n1 "${tiny[@]}" "${disks[@]}" "${nvme[@]}"
run uefi-nvme uefi /dev/nvme0n1 "${tiny[@]}" "${disks[@]}" "${nvme[@]}"
run bios-virtio bios /dev/vdb "${tiny[@]}" "${disks[@]}"
run uefi-virtio uefi /dev/vdb "${tiny[@]}" "${disks[@]}"
exit $fail
