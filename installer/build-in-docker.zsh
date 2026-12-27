#!/usr/bin/env zsh
# Run build.sh inside a Debian container, so the only thing you need locally
# is Docker (Docker Desktop, OrbStack, Colima, ...). Output lands in ./out.
#
#   ./build-in-docker.zsh
#   HOSTNAME_PREFIX=k3s ./build-in-docker.zsh     settings can be overridden
emulate -R zsh
setopt err_exit no_unset pipe_fail

HERE=${0:A:h}
REPO=${HERE:h}

docker build -q -t homelab-iso-builder "$HERE" >/dev/null

# Pass through any settings given in the environment.
typeset -a env_args
for v in ADMIN_USER GITHUB_KEYS_USER EXTRA_AUTHORIZED_KEYS_FILE ADMIN_PASSWORD_HASH \
	HOSTNAME_PREFIX DOMAIN TARGET_DISK TIMEZONE LOCALE KEYMAP MIRROR_HOST MIRROR_DIR \
	APT_PROXY FIREWALL MDNS FINISH BOOT_TIMEOUT DEBIAN_ISO DEBIAN_ISO_BASE_URL; do
	(( ${(P)+v} )) && env_args+=(-e "$v=${(P)v}")
done

exec docker run --rm \
	--user "$(id -u):$(id -g)" \
	-e HOME=/tmp \
	-e GIT_CONFIG_COUNT=1 -e GIT_CONFIG_KEY_0=safe.directory -e GIT_CONFIG_VALUE_0='*' \
	$env_args \
	-v "$REPO:/work" \
	homelab-iso-builder "$@"
