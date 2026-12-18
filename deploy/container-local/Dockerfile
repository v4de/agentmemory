# agentmemory local Podman/Docker image, built from this repository's source.
#
# Based on deploy/Dockerfile (iii 0.25 Worker Compose runtime), plus:
#   - custom CA certificates (e.g. Zscaler) trusted at build time and at runtime
#   - a wrapper entrypoint that keeps the HMAC secret in a separate volume and
#     loads provider keys from a mounted .env file
#   - the state and http workers downloaded at build time, so the container
#     starts offline (`iii compose --frozen`)
#
# Why the workers are downloaded at build time: iii 0.25 fetches them from
# api.workers.iii.dev on every start, and its HTTP client trusts only its
# built-in root certificates. Behind a TLS-inspecting proxy (Zscaler) that
# fails with REGISTRY_UNREACHABLE (https://github.com/iii-hq/iii/issues/2499).
# iii 0.28 trusts the system store, so it is used for the download only. The
# engine that runs stays on III_VERSION: 0.26+ removed registerTrigger, which
# agentmemory still uses.
#
# Build from the repository root (the build context must be the repo root):
#   podman build --load -t agentmemory -f deploy/container-local/Dockerfile .
#
# Keep these three pins equal to the ARGs in deploy/Dockerfile.
ARG III_VERSION=0.25.1
ARG STATE_VERSION=0.22.22
ARG HTTP_VERSION=0.22.8
# Used only to download the workers. Needs system-trust-store support (0.28+).
ARG III_FETCH_VERSION=0.28.0

FROM node:24-slim AS agent-build
WORKDIR /opt/agentmemory

# Custom CA certificates - trusted before npm talks to the registry
COPY deploy/container-local/certificates/*.crt /usr/local/share/ca-certificates/
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates \
 && update-ca-certificates \
 && rm -rf /var/lib/apt/lists/*
ENV NODE_EXTRA_CA_CERTS=/etc/ssl/certs/ca-certificates.crt

COPY package.json ./package.json
RUN npm install --no-fund --no-audit --package-lock=false
COPY . .
RUN npm run build \
 && npm prune --omit=dev --no-fund --no-audit \
 && node scripts/deploy/prune-onnx.mjs

FROM iiidev/iii:${III_VERSION} AS iii-engine

FROM iiidev/iii:${III_FETCH_VERSION} AS iii-fetcher

FROM node:24-slim
ARG III_VERSION
ARG STATE_VERSION
ARG HTTP_VERSION
ARG III_FETCH_VERSION

# Custom CA certificates - the build downloads the iii workers over HTTPS,
# and agentmemory calls LLM / embedding APIs at runtime.
COPY deploy/container-local/certificates/*.crt /usr/local/share/ca-certificates/
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates gosu tini \
 && update-ca-certificates \
 && apt-get clean \
 && find /var/lib/apt/lists -mindepth 1 -delete

COPY --from=iii-engine /app/iii /usr/local/bin/iii
RUN iii --version 2>&1 | tr -s " \t" "\n" | grep -qxF "${III_VERSION}" \
 || { echo "iiidev/iii:${III_VERSION} does not contain iii ${III_VERSION}" >&2; exit 1; }

WORKDIR /opt/agentmemory
RUN chown node:node /opt/agentmemory
COPY --from=agent-build --chown=node:node /opt/agentmemory/package.json ./package.json
COPY --from=agent-build --chown=node:node /opt/agentmemory/node_modules ./node_modules
# npm can silently skip failed optional installs; local embeddings must load in the final image.
RUN node --input-type=module -e "await import('@huggingface/transformers')"
COPY --from=agent-build --chown=node:node /opt/agentmemory/dist ./dist
COPY --chown=node:node --chmod=644 deploy/runtime/agentmemory.worker.yaml /opt/agentmemory/iii.worker.yaml
COPY --chown=node:node --chmod=644 deploy/runtime/worker-compose.yaml /opt/agentmemory/worker-compose.yaml
COPY --chmod=0755 deploy/runtime/entrypoint.sh /usr/local/bin/agentmemory-entrypoint
COPY --chmod=0755 deploy/container-local/entrypoint.sh /usr/local/bin/agentmemory-local-entrypoint

ENV III_VERSION=${III_VERSION} \
    STATE_VERSION=${STATE_VERSION} \
    HTTP_VERSION=${HTTP_VERSION} \
    AGENTMEMORY_DATA_DIR=/data \
    HOME=/data/home \
    III_COMPOSE_STATE_DIR=/data/compose-state \
    III_ENGINE_PORT=49134 \
    III_REST_PORT=3111 \
    III_VIEWER_PORT=3113 \
    III_TELEMETRY_ENABLED=false \
    MALLOC_ARENA_MAX=2 \
    NODE_EXTRA_CA_CERTS=/etc/ssl/certs/ca-certificates.crt \
    SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt \
    AGENTMEMORY_WORKER_CACHE=/opt/iii-cache

# Download the state and http workers with the newer iii, into a seed cache.
# This writes /opt/agentmemory/worker-compose.lock. The lock is keyed by each
# container's worker and version, so it also matches the runtime copy of the
# compose file that the entrypoint generates. The fetcher binary is removed.
COPY --from=iii-fetcher /app/iii /tmp/iii-fetch
RUN set -e; \
    cd /opt/agentmemory; \
    cp worker-compose.yaml /tmp/worker-compose.orig.yaml; \
    HOME=/tmp/iii-fetch-home III_COMPOSE_STATE_DIR="${AGENTMEMORY_WORKER_CACHE}" \
      /tmp/iii-fetch compose build -f worker-compose.yaml; \
    if ! cmp -s worker-compose.yaml /tmp/worker-compose.orig.yaml; then \
      echo "iii ${III_FETCH_VERSION} rewrote worker-compose.yaml; check its upgrade notes" >&2; exit 1; \
    fi; \
    test -s worker-compose.lock; \
    ls -d "${AGENTMEMORY_WORKER_CACHE}/packages/state-${STATE_VERSION}-"* \
          "${AGENTMEMORY_WORKER_CACHE}/packages/http-${HTTP_VERSION}-"*; \
    rm -rf /tmp/iii-fetch /tmp/iii-fetch-home /tmp/worker-compose.orig.yaml /opt/agentmemory/.iii; \
    chown node:node worker-compose.lock

# Start iii offline: --frozen uses only the lock and the cache, never the registry.
RUN set -e; \
    sed -i 's/ --up --file / --up --frozen --file /' /usr/local/bin/agentmemory-entrypoint; \
    if ! grep -q -- ' --up --frozen --file ' /usr/local/bin/agentmemory-entrypoint; then \
      echo "could not add --frozen to deploy/runtime/entrypoint.sh" >&2; exit 1; \
    fi

# Secrets volume (HMAC) and the mount point for the optional .env file
RUN mkdir -p /data /secrets /etc/agentmemory

EXPOSE 3111 3113

HEALTHCHECK --interval=30s --timeout=5s --start-period=60s --retries=3 \
  CMD ["node", "-e", "fetch('http://127.0.0.1:3111/agentmemory/livez').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"]

# The wrapper runs as root. The upstream entrypoint it execs fixes ownership of
# /data, then drops to the node user with gosu before starting iii.
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/agentmemory-local-entrypoint"]
