#!/bin/bash
# Builds the homelab Bazzite image from this folder and then its installer
# ISO, all inside one Linux container with podman in it. build-iso.zsh runs
# this on a Mac (in Docker), and the GitHub workflow runs it to check the
# installer builds. Expects:
#   /src   this folder (bazzite/), read-only
#   /out   where the ISO goes
#   /var/lib/containers   a volume, so the Bazzite base image is downloaded once
# and BASE_IMAGE, K3S_VERSION, ADMIN_USER, GITHUB_KEYS_USER and
# INSTALLED_IMAGE in the environment.
set -euo pipefail
: "${BASE_IMAGE:?}" "${K3S_VERSION:?}" "${ADMIN_USER:?}" "${GITHUB_KEYS_USER:?}" "${INSTALLED_IMAGE:?}"

local_image=localhost/bazzite-k3s:latest

echo "== Building the image on ${BASE_IMAGE} with k3s ${K3S_VERSION}"
podman build --pull=newer \
	--build-arg "BASE_IMAGE=${BASE_IMAGE}" \
	--build-arg "K3S_VERSION=${K3S_VERSION}" \
	--build-arg "ADMIN_USER=${ADMIN_USER}" \
	--build-arg "GITHUB_KEYS_USER=${GITHUB_KEYS_USER}" \
	--tag "$local_image" \
	--file /src/Containerfile /src

echo "== Building the installer"
/src/build-iso.sh --image "$local_image" --no-pull --installed-image "$INSTALLED_IMAGE" --out /out

# Keep the base image for next time, drop the rest.
podman image prune -f >/dev/null || true
