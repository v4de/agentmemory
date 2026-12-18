#!/bin/sh
# agentmemory local Podman entrypoint (wrapper around the shared runtime entrypoint).
#
# Runs as root. The upstream entrypoint it execs fixes /data ownership and then
# drops to the node user with gosu.
#
# This script:
#   1. Generates the HMAC secret on first boot and persists it to
#      /secrets/.hmac so the secret survives restarts. The shim container
#      mounts the same volume.
#   2. Exports AGENTMEMORY_SECRET (read from the volume at runtime).
#   3. Exports the variables from an optional mounted .env file. iii Worker
#      Compose passes only the parent's environment to the worker, so the file
#      is loaded here. Variables already set with `-e` win over the file.
#      Values are never printed.
#   4. Copies the iii workers and lock baked into the image onto the data
#      volume, so iii starts offline with --frozen.
#   5. Execs the shared runtime entrypoint.

set -eu

SECRETS_DIR="${AGENTMEMORY_SECRETS_DIR:-/secrets}"
HMAC_FILE="${SECRETS_DIR}/.hmac"
ENV_FILE="${AGENTMEMORY_CONTAINER_ENV_FILE:-/etc/agentmemory/.env}"

# --- 1. Secret ---------------------------------------------------------------
mkdir -p "$SECRETS_DIR"
if [ ! -s "$HMAC_FILE" ]; then
  SECRET="$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')"
  (umask 077; printf '%s\n' "$SECRET" > "$HMAC_FILE")
  chmod 600 "$HMAC_FILE"
  echo "[agentmemory] HMAC secret generated and stored in secrets volume."
fi

# --- 2. Export the secret ----------------------------------------------------
AGENTMEMORY_SECRET="$(cat "$HMAC_FILE")"
export AGENTMEMORY_SECRET

# --- 3. Load the .env file ---------------------------------------------------
# Accepted: KEY=value, export KEY=value, "quoted", 'quoted', trailing ` # note`.
# Skipped: blank lines, comment lines, invalid names.
if [ -r "$ENV_FILE" ]; then
  TMP_ENV="$(mktemp)"
  tr -d '\r' < "$ENV_FILE" > "$TMP_ENV"
  loaded=0
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#"${line%%[![:space:]]*}"}"
    case "$line" in ''|'#'*) continue ;; esac
    line="${line#export }"
    key="${line%%=*}"
    [ "$key" = "$line" ] && continue
    key="${key%"${key##*[![:space:]]}"}"
    case "$key" in ''|[0-9]*|*[!A-Za-z0-9_]*) continue ;; esac
    val="${line#*=}"
    val="${val#"${val%%[![:space:]]*}"}"
    case "$val" in
      \"*) val="${val#\"}"; val="${val%%\"*}" ;;
      \'*) val="${val#\'}"; val="${val%%\'*}" ;;
      *)
        val="${val%%[[:space:]]#*}"
        val="${val%"${val##*[![:space:]]}"}"
        ;;
    esac
    # A variable already set by `-e` wins over the file.
    if eval "[ -n \"\${$key+x}\" ]"; then continue; fi
    export "$key=$val"
    loaded=$((loaded + 1))
  done < "$TMP_ENV"
  rm -f "$TMP_ENV"
  echo "[agentmemory] Loaded $loaded variable(s) from $ENV_FILE."
fi

# Enable all tools server-side so the MCP shim exposes the full set
export AGENTMEMORY_TOOLS="${AGENTMEMORY_TOOLS:-all}"

# --- 4. Seed the iii worker cache --------------------------------------------
# The image carries the state and http workers and their lock (see the
# Dockerfile). Copy the packages the data volume lacks, and refresh the lock
# beside the runtime compose file, so `iii compose --frozen` starts offline.
DATA_DIR="${AGENTMEMORY_DATA_DIR:-/data}"
COMPOSE_STATE_DIR="${III_COMPOSE_STATE_DIR:-$DATA_DIR/compose-state}"
SEED_DIR="${AGENTMEMORY_WORKER_CACHE:-/opt/iii-cache}/packages"
if [ -d "$SEED_DIR" ]; then
  mkdir -p "$COMPOSE_STATE_DIR/packages"
  seeded=0
  for pkg in "$SEED_DIR"/* "$SEED_DIR"/.[!.]*; do
    [ -e "$pkg" ] || continue
    name="$(basename "$pkg")"
    if [ ! -e "$COMPOSE_STATE_DIR/packages/$name" ]; then
      cp -a "$pkg" "$COMPOSE_STATE_DIR/packages/$name"
      seeded=$((seeded + 1))
    fi
  done
  chown -R node:node "$COMPOSE_STATE_DIR"
  echo "[agentmemory] Seeded $seeded iii worker package entr(y|ies) from the image."
fi
if [ -f /opt/agentmemory/worker-compose.lock ]; then
  cp /opt/agentmemory/worker-compose.lock "$DATA_DIR/worker-compose.runtime.lock"
  chown node:node "$DATA_DIR/worker-compose.runtime.lock"
fi

# --- 5. Hand over to the shared runtime entrypoint ---------------------------
exec /usr/local/bin/agentmemory-entrypoint "$@"
