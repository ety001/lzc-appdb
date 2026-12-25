#!/bin/sh
set -eu

RUNTIME_DIR="${XDG_RUNTIME_DIR:-/tmp/herdr-runtime}"
HC_SOCK="${HC_SOCKET:-${RUNTIME_DIR}/herdr-core/default.sock}"
DATA_PATH="${DATA_DIR:-/var/lib/wherdr}"
CODER_HOME="/home/coder"

# Always recreate runtime dir so stale sockets from an unclean shutdown never block hc.
rm -rf "${RUNTIME_DIR}"
install -d -m 0700 -o 1000 -g 1000 "${RUNTIME_DIR}"

# Ensure persistent directories exist.
mkdir -p \
    "${DATA_PATH}" \
    "${CODER_HOME}/.ssh" \
    "${CODER_HOME}/.config/herdr-core" \
    "${CODER_HOME}/.local/state/herdr-core" \
    "${CODER_HOME}/.wherdr" \
    "${CODER_HOME}/.cache"

# Seed shell defaults on a fresh home volume for a usable local terminal.
if [ ! -f "${CODER_HOME}/.bashrc" ] && [ -f /etc/skel/.bashrc ]; then
    cp /etc/skel/.bashrc "${CODER_HOME}/.bashrc"
fi
if [ ! -f "${CODER_HOME}/.profile" ] && [ -f /etc/skel/.profile ]; then
    cp /etc/skel/.profile "${CODER_HOME}/.profile"
fi

# Generate a persistent Ed25519 SSH key pair on first boot.
if [ ! -f "${CODER_HOME}/.ssh/id_ed25519" ]; then
    ssh-keygen -t ed25519 -N "" -C "wherdr@lazycat" -f "${CODER_HOME}/.ssh/id_ed25519" >/dev/null
    echo "================================================================"
    echo "Generated new SSH public key for wherdr (add to target machines):"
    cat "${CODER_HOME}/.ssh/id_ed25519.pub"
    echo "================================================================"
fi

# Default SSH config: accept new host keys on first connect (TOFU) while still
# rejecting changed keys, and keep SSH tunnels alive across idle periods.
if [ ! -f "${CODER_HOME}/.ssh/config" ]; then
    cat > "${CODER_HOME}/.ssh/config" <<'EOF'
Host *
    StrictHostKeyChecking accept-new
    ServerAliveInterval 30
    ServerAliveCountMax 3
EOF
fi

# Ensure ownership and strict OpenSSH permissions without relying on run_as idmapping.
chown -R 1000:1000 "${DATA_PATH}" "${CODER_HOME}"
chmod 0700 "${CODER_HOME}/.ssh"
for f in id_ed25519 id_rsa id_ecdsa config known_hosts; do
    if [ -f "${CODER_HOME}/.ssh/${f}" ]; then
        chmod 0600 "${CODER_HOME}/.ssh/${f}"
    fi
done
for f in "${CODER_HOME}"/.ssh/*.pub; do
    if [ -f "${f}" ]; then
        chmod 0644 "${f}"
    fi
done

export HOME="${CODER_HOME}"
export XDG_RUNTIME_DIR="${RUNTIME_DIR}"
export HC_SOCKET="${HC_SOCK}"

# Start local herdr-core hub daemon as coder (UID/GID 1000).
setpriv --reuid=1000 --regid=1000 --clear-groups /usr/local/bin/hc server start

# Wait briefly for HC_SOCKET before launching Nitro.
i=0
while [ ! -S "${HC_SOCK}" ] && [ "${i}" -lt 20 ]; do
    sleep 0.5
    i=$((i + 1))
done
if [ ! -S "${HC_SOCK}" ]; then
    echo "wherdr entrypoint: timed out waiting for HC_SOCKET at ${HC_SOCK}" >&2
    exit 1
fi

cd /opt/wherdr
exec setpriv --reuid=1000 --regid=1000 --clear-groups node /opt/wherdr/.output/server/index.mjs
