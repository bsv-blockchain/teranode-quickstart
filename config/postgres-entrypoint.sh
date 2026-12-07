#!/bin/bash
# Entrypoint for the postgres container (compose/docker-services.yml).
#
# - On an empty volume, the official image's docker-entrypoint.sh runs
#   init.sql: role teranode and the blockchain store's database teranode.
# - With UTXO_STORE=utxoset, creates the utxoset database too. That runs in
#   the background on every start, not from init.sql, because init scripts
#   only run on an empty volume. The healthcheck stays unhealthy until it
#   exists, and blockchain (and every Teranode service behind it) waits for
#   the healthcheck.
# - Refreshes collation versions after an image update.
# - Passes POSTGRES_SETTINGS (comma-separated name=value pairs, written by
#   setup.sh for utxoset, see lib/postgres_tuning.sh) as -c flags. Blank on an
#   Aerospike install: postgres runs on its defaults.
set -eo pipefail

cat > /docker-entrypoint-initdb.d/init.sql <<'EOF'
CREATE ROLE teranode LOGIN
  PASSWORD 'teranode'
  SUPERUSER INHERIT NOCREATEDB NOCREATEROLE NOREPLICATION;
GRANT teranode TO postgres;
CREATE DATABASE teranode
  WITH OWNER = teranode
  ENCODING = 'UTF8'
  CONNECTION LIMIT = -1;
EOF

# Runs alongside the server. pg_isready also answers during the image's
# first-run init, when the role may not exist yet, so every step retries
# until it holds.
after_start() {
    local db
    until pg_isready -U postgres >/dev/null 2>&1; do
        sleep 1
    done

    if [ "${UTXO_STORE:-}" = "utxoset" ]; then
        # The utxoset store needs a database of its own: it refuses one that
        # holds another schema layout, and the blockchain store lives in
        # teranode.
        until [ "$(psql -U postgres -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname = 'utxoset'" 2>/dev/null)" = "1" ]; do
            psql -U postgres -d postgres -c "CREATE DATABASE utxoset WITH OWNER = teranode ENCODING = 'UTF8'" >/dev/null 2>&1 || sleep 1
        done
    fi

    for db in postgres teranode utxoset; do
        psql -U postgres -d "$db" -c "ALTER DATABASE \"$db\" REFRESH COLLATION VERSION;" >/dev/null 2>&1 || true
    done
}
after_start &

args=()
if [ -n "${POSTGRES_SETTINGS:-}" ]; then
    IFS=',' read -r -a settings <<< "$POSTGRES_SETTINGS"
    for s in "${settings[@]}"; do
        s="${s//[[:space:]]/}"
        [ -n "$s" ] || continue
        if ! [[ "$s" =~ ^[a-z_.]+=[^=]+$ ]]; then
            echo "postgres-entrypoint: POSTGRES_SETTINGS item '$s' is not name=value" >&2
            exit 1
        fi
        args+=(-c "$s")
    done
fi

exec /usr/local/bin/docker-entrypoint.sh postgres "${args[@]}"
