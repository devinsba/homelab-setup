#!/bin/bash
# Builds an installer ISO from the homelab Bazzite image, with
# bootc-image-builder. The installer is Anaconda, like Bazzite's own: it asks
# which disk to use and creates your user, then installs the homelab image
# (k3s included) instead of stock Bazzite. The installed PC then updates from
# the image on ghcr.io, like a PC rebased onto it.
#
# On a Mac, run build-iso.zsh instead: it builds the image and runs this in a
# Linux container. This script itself needs an x86_64 Linux machine with
# podman, as root, since bootc-image-builder needs that:
#
#   sudo bazzite/build-iso.sh          # writes out/bazzite-k3s-install.iso
#
# Then write it to a USB stick with installer/write-usb.zsh on your Mac.
# See bazzite/README.md.
set -euo pipefail

# The image the PC runs and updates from: INSTALLED_IMAGE in config.env.
image=$(sed -n 's/^INSTALLED_IMAGE=//p' "$(dirname "$0")/config.env" 2>/dev/null | tail -1 | tr -d "\"'")
out=$(pwd)/out
pull=true
builder=quay.io/centos-bootc/bootc-image-builder:latest

usage() {
	cat <<'USAGE'
Usage: sudo build-iso.sh [--image REF] [--out DIR] [--no-pull]

  --image REF   image to install (default INSTALLED_IMAGE in config.env)
  --out DIR     where to write the ISO (default ./out)
  --no-pull     use REF as it is in root's podman storage, without pulling
                (for an image you built here)
  --installed-image REF
                image the installed PC updates from (default: --image, or
                INSTALLED_IMAGE in config.env with --no-pull)
USAGE
}

installed=
default_image=$image
while (( $# )); do
	case $1 in
		--image) image=${2:?--image needs a value}; shift ;;
		--out) out=${2:?--out needs a value}; shift ;;
		--no-pull) pull=false ;;
		--installed-image) installed=${2:?--installed-image needs a value}; shift ;;
		-h|--help) usage; exit 0 ;;
		*) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
	esac
	shift
done
if [[ -z $installed ]]; then
	if [[ $pull == true ]]; then installed=$image; else installed=$default_image; fi
fi
[[ -n $image && -n $installed ]] || { echo "error: no image: give --image, or set INSTALLED_IMAGE in config.env" >&2; exit 2; }

die() { echo "error: $*" >&2; exit 1; }
[[ $(id -u) == 0 ]] || die "run it with sudo: bootc-image-builder needs root's podman"
[[ $(uname -m) == x86_64 ]] || die "this needs an x86_64 Linux machine (the image is x86_64)"
command -v podman >/dev/null || die "needs podman (Debian: sudo apt install podman)"

mkdir -p "$out"
out=$(cd "$out" && pwd)
work=$(mktemp -d "$out/.build-iso.XXXXXX")
trap 'rm -rf "$work"' EXIT

if [[ $pull == true ]]; then
	echo "Pulling $image..."
	podman pull "$image" ||
		die "couldn't pull $image. Has the workflow pushed it, and is the package public (bazzite/README.md)?"
else
	podman image exists "$image" || die "$image isn't in root's podman storage"
fi

# bootc-image-builder makes the installer itself (Anaconda) from the
# distribution's own packages, and only knows where to find them for Fedora,
# CentOS and RHEL. Bazzite calls itself "bazzite", so point it at Fedora's
# repositories for the Fedora release the image is built on. It takes these
# as plain URLs and doesn't check the packages' signatures; they're fetched
# over HTTPS from Fedora's own server and only go into the installer.
osr=$(podman run --rm --entrypoint cat "$image" /usr/lib/os-release)
osr_get() { sed -n "s/^$1=//p" <<<"$osr" | tr -d '"'; }
os_id=$(osr_get ID) os_ver=$(osr_get VERSION_ID) os_like=$(osr_get ID_LIKE)
repo_args=()
if [[ $os_id != fedora && " $os_like " == *" fedora "* ]]; then
	[[ $os_ver =~ ^[0-9]+$ ]] || die "can't tell the image's Fedora release (VERSION_ID=$os_ver)"
	fedora=https://dl.fedoraproject.org/pub/fedora/linux
	repo_args=(
		--force-repo "$fedora/releases/$os_ver/Everything/x86_64/os/"
		--force-repo "$fedora/updates/$os_ver/Everything/x86_64/"
	)
	echo "$os_id is based on Fedora $os_ver; the installer uses Fedora $os_ver's packages."
fi

# The installer: Anaconda with the screens Bazzite's KDE installer has. After
# installing, point the system at the registry image, so updates come from
# ghcr.io and not from this ISO.
cat > "$work/config.toml" <<TOML
[customizations.installer.kickstart]
contents = """
%post
bootc switch --mutate-in-place --transport registry ${installed}
%end
"""

[customizations.installer.modules]
enable = [
  "org.fedoraproject.Anaconda.Modules.Storage",
  "org.fedoraproject.Anaconda.Modules.Runtime",
  "org.fedoraproject.Anaconda.Modules.Network",
  "org.fedoraproject.Anaconda.Modules.Security",
  "org.fedoraproject.Anaconda.Modules.Services",
  "org.fedoraproject.Anaconda.Modules.Users",
  "org.fedoraproject.Anaconda.Modules.Timezone"
]
disable = [
  "org.fedoraproject.Anaconda.Modules.Subscription"
]
TOML

echo "Building the installer from $image (this takes a while)..."
podman run --rm --privileged --pull=newer --net=host \
	--security-opt label=type:unconfined_t \
	-v "$work/config.toml:/config.toml:ro" \
	-v "$work:/output" \
	-v /var/lib/containers/storage:/var/lib/containers/storage \
	"$builder" \
	--type anaconda-iso --use-librepo=True --rootfs btrfs \
	"${repo_args[@]}" \
	"$image"

iso=$out/bazzite-k3s-install.iso
mv -f "$work/bootiso/install.iso" "$iso"
(cd "$out" && sha512sum "${iso##*/}" > "${iso##*/}.sha512")
if [[ -n ${SUDO_UID:-} ]]; then
	chown "$SUDO_UID:${SUDO_GID:-$SUDO_UID}" "$iso" "$iso.sha512"
fi
echo "Wrote $iso ($(( $(stat -c %s "$iso") / 1024 / 1024 )) MB) and its .sha512."
echo "The installed PC will update from $installed."
