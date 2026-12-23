#!/bin/bash
# Claude plugin — first-boot npm install.
#
# Runs as part of /etc/workstation-startup.d/, after secrets are written
# by 200_remote-agent-setup.sh. Bails fast on subsequent boots via the
# install marker.
set -euo pipefail

USER_NAME="user"
NPM_PREFIX="/home/${USER_NAME}/.npm-global"
INSTALL_MARKER="/home/${USER_NAME}/.ra-claude-installed"
CLAUDE_BIN="${NPM_PREFIX}/bin/claude"

# Source fetched secrets in case downstream scripts care; not strictly
# needed for the install itself.
[ -r /run/ra/env ] && set -a && . /run/ra/env && set +a

[ "${RA_PLUGIN_CLAUDE_ENABLED:-false}" = "true" ] || exit 0

# Persist the prefix in the user's ~/.npmrc. The install below only passes it
# as a one-off env var, so every later `npm` call (including Claude Code's
# auto-updater) fell back to the root-owned /usr prefix and failed with
# no_permissions, pinning claude to its first-boot version. Runs before the
# marker check so already-provisioned workstations pick it up on next boot.
if [ "$(sudo -H -u "${USER_NAME}" npm config get prefix 2>/dev/null)" != "${NPM_PREFIX}" ]; then
    sudo -H -u "${USER_NAME}" npm config set prefix "${NPM_PREFIX}" \
        || echo "[claude-install] WARNING: could not persist npm prefix; auto-update may fail" >&2
fi

[ -e "${INSTALL_MARKER}" ] && exit 0
[ -x "${CLAUDE_BIN}" ] && { touch "${INSTALL_MARKER}"; exit 0; }

mkdir -p "${NPM_PREFIX}"
chown "${USER_NAME}:${USER_NAME}" "${NPM_PREFIX}"

sudo -u "${USER_NAME}" env NPM_CONFIG_PREFIX="${NPM_PREFIX}" \
    npm install -g @anthropic-ai/claude-code

sudo -u "${USER_NAME}" env NPM_CONFIG_PREFIX="${NPM_PREFIX}" \
    npm cache clean --force

touch "${INSTALL_MARKER}"
chown "${USER_NAME}:${USER_NAME}" "${INSTALL_MARKER}"
