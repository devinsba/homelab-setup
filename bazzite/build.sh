#!/bin/bash
# Runs inside the image build (see Containerfile). Adds a k3s agent to
# Bazzite: the k3s binary and its systemd unit from the official install
# script, the k3s SELinux policy, and the few settings Ansible needs to manage
# the PC. The agent stays off until Ansible writes /etc/rancher/k3s/config.yaml
# and enables it.
set -euxo pipefail

: "${K3S_VERSION:?Set K3S_VERSION to k3s_version from the inventory, e.g. v1.36.7+k3s1}"
[[ $K3S_VERSION =~ ^v[0-9]+\.[0-9]+\.[0-9]+\+k3s[0-9]+$ ]] || {
	echo "K3S_VERSION=$K3S_VERSION doesn't look like a k3s release (v1.36.7+k3s1)" >&2
	exit 1
}

: "${ADMIN_USER:?Set ADMIN_USER, the SSH user}"
: "${GITHUB_KEYS_USER:?Set GITHUB_KEYS_USER, the GitHub account whose keys it accepts}"
[[ $ADMIN_USER =~ ^[a-z_][a-z0-9_-]*$ ]] || { echo "ADMIN_USER=$ADMIN_USER isn't a user name" >&2; exit 1; }

cp -avf /ctx/system_files/. /

# --- SELinux policy for k3s ----------------------------------------------------
# Bazzite runs SELinux enforcing. This is the same package the k3s install
# script adds on Fedora CoreOS and other rpm-ostree systems. The repo is only
# used for the build: on the PC, updates come with the next image.
cat > /etc/yum.repos.d/rancher-k3s-common.repo <<'REPO'
[rancher-k3s-common-stable]
name=Rancher K3s Common (stable)
baseurl=https://rpm.rancher.io/k3s/stable/common/coreos/noarch
enabled=1
gpgcheck=1
repo_gpgcheck=0
gpgkey=https://rpm.rancher.io/public.key
REPO
# python3-libselinux lets Ansible write files on an SELinux system.
dnf5 -y install container-selinux k3s-selinux python3-libselinux
rm -f /etc/yum.repos.d/rancher-k3s-common.repo

# --- k3s itself ------------------------------------------------------------------
# The official install script for this exact release, so the unit file and
# k3s-killall.sh match what the Debian nodes get. It downloads the binary from
# GitHub and checks it against the release's checksums. /usr is read-only on
# the running system, so everything goes there now, at build time.
curl -fsSL --retry 3 -o /tmp/k3s-install.sh \
	"https://raw.githubusercontent.com/k3s-io/k3s/${K3S_VERSION}/install.sh"
INSTALL_K3S_VERSION="$K3S_VERSION" \
	INSTALL_K3S_EXEC=agent \
	INSTALL_K3S_BIN_DIR=/usr/bin \
	INSTALL_K3S_SYSTEMD_DIR=/usr/lib/systemd/system \
	INSTALL_K3S_SKIP_SELINUX_RPM=true \
	INSTALL_K3S_SKIP_ENABLE=true \
	INSTALL_K3S_SKIP_START=true \
	sh /tmp/k3s-install.sh

# The install script copies any proxy settings from the build's environment
# into this file. They belong to the build machine, not the PC.
: > /usr/lib/systemd/system/k3s-agent.service.env

# The uninstall script deletes /usr/bin/k3s, which can't work on an image.
# playbooks/reset.yml removes k3s's data on this PC instead; to drop k3s
# itself, rebase back to the stock Bazzite image.
rm -f /usr/bin/k3s-agent-uninstall.sh

/usr/bin/k3s --version | grep -F "k3s version ${K3S_VERSION} " >/dev/null

# --- Remote management ---------------------------------------------------------
# Ansible logs in over SSH, as ADMIN_USER, with your GitHub account's public
# keys, like the Debian nodes. They live in the image, so a fresh install
# accepts them with nothing to set up; sshd reads them as well as the user's
# own ~/.ssh/authorized_keys (/etc/ssh/sshd_config.d/40-homelab.conf), and
# only takes keys. New keys arrive with the next image.
curl -fsSL --retry 3 -o /tmp/keys "https://github.com/${GITHUB_KEYS_USER}.keys"
grep -Eq '^(ssh-|ecdsa-|sk-)' /tmp/keys || {
	echo "https://github.com/${GITHUB_KEYS_USER}.keys has no SSH keys; the PC would be unreachable over SSH" >&2
	exit 1
}
install -d -m 0755 /usr/share/homelab/authorized_keys
install -m 0644 /tmp/keys "/usr/share/homelab/authorized_keys/${ADMIN_USER}"
echo "SSH: $(grep -c . /tmp/keys) key(s) from GitHub user ${GITHUB_KEYS_USER} for ${ADMIN_USER}"
systemctl enable sshd.service

# Passwordless sudo for ADMIN_USER, as on the Debian nodes, so Ansible can
# become root without asking (and without -K).
printf '%s ALL=(ALL:ALL) NOPASSWD: ALL\n' "$ADMIN_USER" > "/etc/sudoers.d/90-${ADMIN_USER}"
chmod 0440 "/etc/sudoers.d/90-${ADMIN_USER}"
visudo -cqf "/etc/sudoers.d/90-${ADMIN_USER}"

# --- Tidy up -------------------------------------------------------------------
# dnf's run-time state doesn't belong in the image (bootc container lint).
rm -rf /run/dnf /var/lib/dnf
