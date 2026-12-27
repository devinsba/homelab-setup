#!/usr/bin/env bash
# Runs write-usb.zsh on Linux against fake macOS commands (test/fake-macos)
# and fake drives, answering its questions through a pseudo-terminal.
# Needs zsh and util-linux's script.
#
#   test/write-usb-test.sh path/to/image.iso
# Conditions are passed as bash -c snippets, so single quotes are intended.
# shellcheck disable=SC2016,SC2317,SC2059,SC2001
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
ISO=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
FAKE=$(mktemp -d)
export FAKE
trap 'rm -rf "$FAKE"' EXIT
mkdir -p "$FAKE/dev"
[ -f "$ISO.sha512" ] || (cd "$(dirname "$ISO")" && sha512sum "$(basename "$ISO")" > "$ISO.sha512")
fail=0

run() { # answers [args...] -> output; sets $rc
	local answers=$1
	shift
	: > "$FAKE/log"
	out=$(printf "$answers" | PATH="$HERE/test/fake-macos:$PATH" script -qec "zsh $HERE/write-usb.zsh $*" /dev/null 2>&1 | tr -d '\r')
}
check() { # name condition...
	local name=$1
	shift
	if "$@"; then echo "PASS $name"; else echo "FAIL $name"; echo "$out" | sed 's/^/    /'; fail=1; fi
}
has() { grep -qF -- "$1" <<<"$out"; }

for d in disk4 disk6; do truncate -s 64M "$FAKE/dev/r$d"; done

run '1\ndisk4\n' "$ISO"
check "lists the stick and the SSD only" bash -c 'grep -q "1) disk4" <<<"$0" && grep -q "2) disk6" <<<"$0" && ! grep -qE "disk5|disk7 " <<<"$0"' "$out"
check "writes and verifies the stick" has "The drive matches the image."
check "written bytes equal the image" cmp -s -n "$(stat -c %s "$ISO")" "$ISO" "$FAKE/dev/rdisk4"
check "writes to the raw device with sudo" grep -q '\[sudo\] dd if=.* of=/dev/rdisk4 bs=4m' "$FAKE/log"
check "unmounts before and ejects after" bash -c 'grep -q "unmountDisk /dev/disk4" "$0" && grep -q "eject /dev/disk4" "$0"' "$FAKE/log"

CORRUPT=1 run '1\ndisk4\n' "$ISO"
check "catches a bad write" has "doesn't match the image"

run '1\ndisk6\n' "$ISO"
check "wrong confirmation writes nothing" bash -c 'grep -q "Nothing was written" <<<"$0"' "$out"
check "  (no dd to a drive)" bash -c '! grep -q "dd if=.* of=" "$0"' "$FAKE/log"

run '\n' "$ISO"
check "Enter cancels" has "Nothing was written"
check "  (no dd to a drive)" bash -c '! grep -q "dd if=.* of=" "$0"' "$FAKE/log"

run '9\n' "$ISO"
check "rejects a number not on the list" has "no drive 9"

run '2\nno\n' "$ISO"
check "warns about a drive over 256 GB" has "larger than 256 GB"

cp "$ISO" "$FAKE/bad.iso"
echo "deadbeef  bad.iso" > "$FAKE/bad.iso.sha512"
run '' "$FAKE/bad.iso"
check "refuses an image that fails its checksum" has "doesn't match bad.iso.sha512"

NODRIVES=1 run '' "$ISO"
check "says so when no drive is plugged in" has "no external drive found"

run '1\ndisk4\n' --no-verify "$ISO"
check "--no-verify skips the read-back" bash -c 'grep -q "Done." <<<"$0" && ! grep -q "Checking what was written" <<<"$0"' "$out"

exit $fail
