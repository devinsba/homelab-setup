#!/bin/bash
# Builds an installer ISO from the homelab Bazzite image, with
# bootc-image-builder. The installer is Anaconda, like Bazzite's own: it asks
# which disk to use and creates your user, then installs the homelab image
# (k3s included) instead of stock Bazzite. The installed PC then updates from
# the image on ghcr.io, like a PC rebased onto it.
#
# Runs on an x86_64 Linux machine with podman (one of the Debian nodes works:
# sudo apt install podman), as root, since bootc-image-builder needs that.
# Not on a Mac: the image and the builder are x86_64 Linux.
#
#   sudo podman login ghcr.io          # once, with a read:packages token
#   sudo bazzite/build-iso.sh          # writes out/bazzite-k3s-install.iso
#
# Then copy the ISO and its .sha512 to your Mac and write it with
# installer/write-usb.zsh. See bazzite/README.md.
set -euo pipefail

image=ghcr.io/devinsba/bazzite-k3s:latest
out=$(pwd)/out
pull=true
builder=quay.io/centos-bootc/bootc-image-builder:latest

usage() {
	cat <<'USAGE'
Usage: sudo build-iso.sh [--image REF] [--out DIR] [--no-pull]

  --image REF   image to install (default ghcr.io/devinsba/bazzite-k3s:latest)
  --out DIR     where to write the ISO (default ./out)
  --no-pull     use REF as it is in root's podman storage, without pulling
                (for an image you built here)
  --installed-image REF
                image the installed PC updates from (default: --image, or
                ghcr.io/devinsba/bazzite-k3s:latest with --no-pull)
USAGE
}

installed=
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
	if [[ $pull == true ]]; then installed=$image; else installed=ghcr.io/devinsba/bazzite-k3s:latest; fi
fi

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
		die "couldn't pull $image. For the private image, run sudo podman login ghcr.io first, with a GitHub token that has read:packages"
else
	podman image exists "$image" || die "$image isn't in root's podman storage"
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
	"$image"

iso=$out/bazzite-k3s-install.iso
mv -f "$work/bootiso/install.iso" "$iso"
(cd "$out" && sha512sum "${iso##*/}" > "${iso##*/}.sha512")
if [[ -n ${SUDO_UID:-} ]]; then
	chown "$SUDO_UID:${SUDO_GID:-$SUDO_UID}" "$iso" "$iso.sha512"
fi
echo "Wrote $iso ($(( $(stat -c %s "$iso") / 1024 / 1024 )) MB) and its .sha512."
echo "The installed PC will update from $installed."
