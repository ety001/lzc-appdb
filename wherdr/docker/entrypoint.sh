#!/bin/sh
set -eu

RUNTIME_DIR="${XDG_RUNTIME_DIR:-/tmp/herdr-runtime}"
HC_SOCK="${HC_SOCKET:-${RUNTIME_DIR}/herdr-core/default.sock}"
DATA_PATH="${DATA_DIR:-/var/lib/wherdr}"
CODER_HOME="/home/coder"

run_as_coder() {
    export USER=coder
    export LOGNAME=coder
    export HOME="${CODER_HOME}"
    export XDG_RUNTIME_DIR="${RUNTIME_DIR}"
    export HC_SOCKET="${HC_SOCK}"

    # Ensure persistent subdirectories exist as unprivileged user (coder).
    mkdir -p \
        "${DATA_PATH}" \
        "${CODER_HOME}/.ssh" \
        "${CODER_HOME}/.config/herdr-core" \
        "${CODER_HOME}/.local/state/herdr-core" \
        "${CODER_HOME}/.wherdr" \
        "${CODER_HOME}/.cache"

    # Seed shell defaults on a fresh home volume for a usable local terminal.
    if [ ! -e "${CODER_HOME}/.bashrc" ] && [ ! -L "${CODER_HOME}/.bashrc" ] && [ -f /etc/skel/.bashrc ]; then
        cp /etc/skel/.bashrc "${CODER_HOME}/.bashrc"
    fi
    if [ ! -e "${CODER_HOME}/.profile" ] && [ ! -L "${CODER_HOME}/.profile" ] && [ -f /etc/skel/.profile ]; then
        cp /etc/skel/.profile "${CODER_HOME}/.profile"
    fi

    # Generate a persistent Ed25519 SSH key pair on first boot.
    if [ ! -e "${CODER_HOME}/.ssh/id_ed25519" ] && [ ! -L "${CODER_HOME}/.ssh/id_ed25519" ]; then
        ssh-keygen -t ed25519 -N "" -C "wherdr@lazycat" -f "${CODER_HOME}/.ssh/id_ed25519" >/dev/null
        echo "================================================================"
        echo "Generated new SSH public key for wherdr (add to target machines):"
        cat "${CODER_HOME}/.ssh/id_ed25519.pub"
        echo "================================================================"
    fi

    # Default SSH config: accept new host keys on first connect (TOFU) while still
    # rejecting changed keys, and keep SSH tunnels alive across idle periods.
    if [ ! -e "${CODER_HOME}/.ssh/config" ] && [ ! -L "${CODER_HOME}/.ssh/config" ]; then
        cat > "${CODER_HOME}/.ssh/config" <<'EOF'
Host *
    StrictHostKeyChecking accept-new
    ServerAliveInterval 30
    ServerAliveCountMax 3
EOF
    fi

    # Enforce strict OpenSSH permissions on real directories/files only (skip symlinks).
    if [ -d "${CODER_HOME}/.ssh" ] && [ ! -L "${CODER_HOME}/.ssh" ]; then
        chmod 0700 "${CODER_HOME}/.ssh"
        for f in id_ed25519 id_rsa id_ecdsa config known_hosts; do
            if [ -f "${CODER_HOME}/.ssh/${f}" ] && [ ! -L "${CODER_HOME}/.ssh/${f}" ]; then
                chmod 0600 "${CODER_HOME}/.ssh/${f}"
            fi
        done
        for f in "${CODER_HOME}"/.ssh/*.pub; do
            if [ -f "${f}" ] && [ ! -L "${f}" ]; then
                chmod 0644 "${f}"
            fi
        done
    fi

    # Start local herdr-core hub daemon as coder (UID/GID 1000).
    /usr/local/bin/hc server start

    # Wait until herdr-core JSON-RPC responds on HC_SOCKET (without using `hc server status`,
    # which auto-starts a stopped core and would mask startup failures).
    hc_ready() {
        node -e 'const s=require("net").createConnection(process.env.HC_SOCKET);const t=setTimeout(()=>{s.destroy();process.exit(1)},2000);const req={jsonrpc:"2.0",id:1,method:"server.status",params:{}};let b="";s.on("connect",()=>s.write(JSON.stringify(req)+"\n"));s.on("data",d=>{b+=d;const i=b.indexOf("\n");if(i<0)return;clearTimeout(t);s.end();try{const r=JSON.parse(b.slice(0,i));process.exit(r&&r.result&&!r.error?0:1)}catch{process.exit(1)} });s.on("error",()=>process.exit(1))' >/dev/null 2>&1
    }
    i=0
    while ! hc_ready; do
        if [ "${i}" -ge 20 ]; then
            echo "wherdr entrypoint: timed out waiting for herdr-core RPC at ${HC_SOCK}" >&2
            exit 1
        fi
        sleep 0.5
        i=$((i + 1))
    done

    cd /opt/wherdr
    exec node /opt/wherdr/.output/server/index.mjs
}

if [ "${1:-}" = "--as-coder" ]; then
    run_as_coder
fi

# Root phase: only recreate non-persistent runtime dir and fix mount ownership
# without dereferencing symlinks. All operations inside user-writable paths run
# after dropping privileges to UID/GID 1000 (coder).
rm -rf "${RUNTIME_DIR}"
install -d -m 0700 -o 1000 -g 1000 "${RUNTIME_DIR}"
mkdir -p "${DATA_PATH}" "${CODER_HOME}"
chown -RhP 1000:1000 "${DATA_PATH}" "${CODER_HOME}"

export USER=coder
export LOGNAME=coder
export HOME="${CODER_HOME}"
export XDG_RUNTIME_DIR="${RUNTIME_DIR}"
export HC_SOCKET="${HC_SOCK}"

exec setpriv --reuid=1000 --regid=1000 --clear-groups "$0" --as-coder
