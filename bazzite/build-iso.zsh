#!/usr/bin/env zsh
# Builds the gaming PC's installer USB image on your Mac: the homelab Bazzite
# image (k3s and your SSH keys built in) and an installer ISO from it, then
# offers to write it to a USB stick. Everything runs in a Linux container in
# Docker, so Docker is all you need. It builds the image itself instead of
# downloading yours from ghcr.io, so it works before the workflow has run.
#
#   bazzite/build-iso.zsh            build, then offer to write the stick
#   bazzite/build-iso.zsh --no-usb   only build
#
# On Apple Silicon the image is x86_64, so Docker runs it emulated: turn on
# "Use Rosetta for x86_64/amd64 emulation" in Docker Desktop's settings
# (General), or it's far slower. Expect it to take a good while either way,
# and to need about 50 GB free in Docker's disk (Settings, Resources). The
# Bazzite base image stays in the Docker volume homelab-bazzite-podman, so
# later builds skip that download; `docker volume rm homelab-bazzite-podman`
# frees the space.
#
# Settings: bazzite/config.env (variant, update source), installer/config.env
# (ADMIN_USER, GITHUB_KEYS_USER) and k3s_version in the inventory.
emulate -R zsh
setopt err_exit no_unset pipe_fail

HERE=${0:A:h}
REPO=${HERE:h}
OUT=$HERE/out
VOLUME=homelab-bazzite-podman
RUNNER=quay.io/podman/stable:latest

die() { print -ru2 -- "error: $*"; exit 1 }

usb=true
while (( $# )); do
	case $1 in
		--no-usb) usb=false ;;
		-h|--help) sed -n '2,21p' $0 | sed 's/^# \{0,1\}//'; exit 0 ;;
		*) die "unknown option: $1 (try --help)" ;;
	esac
	shift
done

setting() { # file name -> value of NAME=value, quotes removed
	local v
	v=$(sed -n "s/^$2=//p" $1 | tail -1)
	v=${v#[\"\']} v=${v%[\"\']}
	[[ -n $v ]] || die "$2 isn't set in ${1#$REPO/}"
	print -r -- $v
}
BASE_IMAGE=$(setting $HERE/config.env BASE_IMAGE)
INSTALLED_IMAGE=$(setting $HERE/config.env INSTALLED_IMAGE)
ADMIN_USER=$(setting $REPO/installer/config.env ADMIN_USER)
GITHUB_KEYS_USER=$(setting $REPO/installer/config.env GITHUB_KEYS_USER)
K3S_VERSION=$(sed -n 's/^k3s_version: *//p' $REPO/inventory/homelab/group_vars/all/main.yml | tr -d "\"' ")
[[ $K3S_VERSION == v<->.<->.<->+k3s<-> ]] ||
	die "couldn't read k3s_version from inventory/homelab/group_vars/all/main.yml (got '$K3S_VERSION')"

command -v docker >/dev/null || die "needs Docker (Docker Desktop, OrbStack, Colima, ...)"
docker info >/dev/null 2>&1 || die "Docker isn't running; start it and try again"
if [[ $(uname -m) == arm64 ]]; then
	print -r -- "This Mac is Apple Silicon, so the x86_64 build runs emulated. It's much faster with"
	print -r -- "Rosetta turned on in Docker Desktop (Settings, General, \"Use Rosetta for x86_64/amd64 emulation\")."
fi

print -r -- "Building the installer:"
print -r -- "  Bazzite variant  $BASE_IMAGE"
print -r -- "  k3s              $K3S_VERSION"
print -r -- "  SSH              $ADMIN_USER, with the keys of GitHub user $GITHUB_KEYS_USER"
print -r -- "  updates from     $INSTALLED_IMAGE"
print -r -- "  output           ${OUT#$REPO/}/bazzite-k3s-install.iso"
print

mkdir -p $OUT
docker run --rm --privileged --platform linux/amd64 \
	-v "$VOLUME:/var/lib/containers" \
	-v "$HERE:/src:ro" \
	-v "$OUT:/out" \
	-e BASE_IMAGE=$BASE_IMAGE -e K3S_VERSION=$K3S_VERSION \
	-e ADMIN_USER=$ADMIN_USER -e GITHUB_KEYS_USER=$GITHUB_KEYS_USER \
	-e INSTALLED_IMAGE=$INSTALLED_IMAGE \
	$RUNNER bash /src/iso-in-podman.sh

iso=$OUT/bazzite-k3s-install.iso
[[ -f $iso ]] || die "the build finished without $iso"
print
print -r -- "Built ${iso#$REPO/}."

$usb || exit 0
print
read -r "a?Write it to a USB stick now? [y/N] " </dev/tty || exit 0
[[ ${(L)a} == y(es|) ]] || { print -r -- "Later: installer/write-usb.zsh ${iso#$REPO/}"; exit 0 }
exec $REPO/installer/write-usb.zsh $iso
