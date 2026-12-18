#!/usr/bin/env bash
# Run build.sh inside a Debian container, so the only thing you need locally
# is Docker (Docker Desktop, OrbStack, Colima, ...). Output lands in ./out.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$HERE/.." && pwd)
docker build -q -t homelab-iso-builder "$HERE" >/dev/null
# Pass through any settings given on the command line environment.
env_args=()
for v in ADMIN_USER GITHUB_KEYS_USER EXTRA_AUTHORIZED_KEYS_FILE ADMIN_PASSWORD_HASH \
	HOSTNAME_PREFIX DOMAIN TARGET_DISK TIMEZONE LOCALE KEYMAP MIRROR_HOST MIRROR_DIR \
	APT_PROXY FIREWALL FINISH BOOT_TIMEOUT DEBIAN_ISO DEBIAN_ISO_BASE_URL; do
	if [ -n "${!v+x}" ]; then env_args+=(-e "$v=${!v}"); fi
done
exec docker run --rm \
	--user "$(id -u):$(id -g)" \
	-e HOME=/tmp \
	-e GIT_CONFIG_COUNT=1 -e GIT_CONFIG_KEY_0=safe.directory -e GIT_CONFIG_VALUE_0='*' \
	"${env_args[@]}" \
	-v "$REPO:/work" \
	homelab-iso-builder "$@"
