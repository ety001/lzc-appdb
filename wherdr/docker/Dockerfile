# syntax=docker/dockerfile:1.7

FROM node:22-bookworm-slim AS build

ARG WHERDR_VERSION=98d88e9343246846adbc2ab93ab398ad7e0ac560

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates git \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /src
# Shallow-fetch so WHERDR_VERSION accepts either a release tag or a pinned commit SHA.
# Keep .git so nuxt.config.ts embeds the commit hash in the runtime version.
RUN mkdir -p /src/wherdr \
    && cd /src/wherdr \
    && git init \
    && git remote add origin https://github.com/afloury/wherdr.git \
    && git fetch --depth 1 origin "${WHERDR_VERSION}" \
    && git checkout FETCH_HEAD

WORKDIR /src/wherdr
RUN npm ci --no-audit --no-fund \
    && npm run build

FROM node:22-bookworm-slim

ARG HC_VERSION=0.1.23

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        git \
        openssh-client \
        procps \
        tini \
    && rm -rf /var/lib/apt/lists/*

RUN set -eu; \
    arch="$(dpkg --print-architecture)"; \
    case "${arch}" in \
        amd64) hc_target="linux-x86_64" ;; \
        arm64) hc_target="linux-aarch64" ;; \
        *) echo "Unsupported architecture: ${arch}" >&2; exit 1 ;; \
    esac; \
    tmp_dir="$(mktemp -d)"; \
    trap 'rm -rf "${tmp_dir}"' EXIT; \
    curl -fsSL "https://releases.herdr.dev/core/${HC_VERSION}/manifest.json" -o "${tmp_dir}/manifest.json"; \
    read_field() { \
        node -e 'const fs=require("fs"); const m=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); const t=m.targets?.[process.argv[2]]; const v=t?.[process.argv[3]]; if(typeof v!=="string"||!v) process.exit(1); if(process.argv[3]==="url"&&!v.startsWith("https://")) process.exit(1); if(process.argv[3]==="sha256"&&!/^[0-9a-f]{64}$/i.test(v)) process.exit(1); console.log(v);' \
            "${tmp_dir}/manifest.json" "${hc_target}" "$1"; \
    }; \
    url="$(read_field url)"; \
    sha="$(read_field sha256)"; \
    curl -fsSL "${url}" -o "${tmp_dir}/herdr-core.tar.gz"; \
    printf '%s  %s\n' "${sha}" "${tmp_dir}/herdr-core.tar.gz" | sha256sum -c -; \
    tar -xzf "${tmp_dir}/herdr-core.tar.gz" -C "${tmp_dir}"; \
    install -m 0755 "${tmp_dir}/herdr-core" /usr/local/bin/herdr-core; \
    ln -sf /usr/local/bin/herdr-core /usr/local/bin/hc; \
    install -d -m 0755 /usr/share/doc/herdr-core; \
    install -m 0644 "${tmp_dir}/LICENSE" /usr/share/doc/herdr-core/LICENSE; \
    if [ -f "${tmp_dir}/THIRD-PARTY-NOTICES" ]; then \
        install -m 0644 "${tmp_dir}/THIRD-PARTY-NOTICES" /usr/share/doc/herdr-core/THIRD-PARTY-NOTICES; \
    fi

# Rename default node user (UID/GID 1000) to coder with /home/coder so OpenSSH
# resolves pw_dir to the persisted home bind mount.
RUN groupmod --new-name coder node \
    && usermod --login coder --gid coder --home /home/coder --move-home --shell /bin/bash node

WORKDIR /opt/wherdr
COPY --from=build /src/wherdr/.output /opt/wherdr/.output
COPY --from=build /src/wherdr/docs /opt/wherdr/docs
COPY --from=build /src/wherdr/LICENSE /usr/share/doc/wherdr/LICENSE
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod 0755 /usr/local/bin/entrypoint.sh

ENV NODE_ENV=production \
    USER=coder \
    LOGNAME=coder \
    HOME=/home/coder \
    SHELL=/bin/bash \
    WHERDR_ROOT=/opt/wherdr \
    DATA_DIR=/var/lib/wherdr \
    XDG_RUNTIME_DIR=/tmp/herdr-runtime \
    HC_SOCKET=/tmp/herdr-runtime/herdr-core/default.sock \
    HOST=0.0.0.0 \
    PORT=8080 \
    WHERDR_UPDATE_CHECK=off

EXPOSE 8080

# Starts as root to fix bind-mount ownership and SSH permissions, then drops
# privileges to UID/GID 1000 (coder) via setpriv.
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/entrypoint.sh"]
