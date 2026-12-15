#!/bin/bash
# UTXO store selection: Aerospike (default) or the PostgreSQL UTXO store
# (utxoset). Sourced by setup.sh, start.sh, update.sh and seed.sh.
#
# .env records the choice in UTXO_STORE:
#   aerospike  the aerospike container, through upstream's docker.m context
#              URL. .env sets no utxostore. COMPOSE_PROFILES carries
#              `aerospike` (and `aerospike-monitoring` with `monitoring`).
#   utxoset    the utxoset database on the postgres container. .env sets
#              utxostore=utxoset://..., which the Teranode services read
#              ahead of settings.conf, and the postgres tuning keys
#              (lib/postgres_tuning.sh).
# A .env from before the selector has no UTXO_STORE. Its store is read from
# utxostore: blank is aerospike, utxoset:// is utxoset, anything else
# (teraslab://, an external aerospike://, postgres://) is "custom", which
# these helpers leave alone.
#
# Switching stores is a reseed, never a migration: nothing converts one
# store's data into the other's. The guards below refuse to start, update or
# rewrite .env onto a store whose data isn't the data on disk.

UTXO_STORES="aerospike utxoset"

# Connections each Teranode process may open to the utxoset database.
# The store sizes its own fan-out at half its pool: the below-checkpoint
# netted write runs min(utxostore_nettedBelowWorkers=16, pool/2) workers and
# SpendAndCreateMulti min(pool/2, 8) chunks (stores/utxo/utxoset/netted_below.go,
# spend_and_create_multi.go). 32 lets both reach their defaults and leaves
# the other half of the pool for reads and the batchers.
UTXOSET_POOL_MAX_CONNS=32

# Processes that may hold a utxoset pool at once. Each opens one pool for its
# lifetime (daemon/daemon_stores.go, GetUtxoStore): asset, rpc,
# blockassembly, subtreevalidation, blockvalidation, propagation (local
# validator), legacy, pruner, blockpersister, the seeder, and one teranode-cli
# run through ./cli.sh.
UTXOSET_POOL_PROCESSES=11

# Connections postgres needs beyond the utxoset pools: the blockchain store's
# pool in the blockchain service (postgres_maxOpenConns = 50 in upstream
# settings.conf), plus 10 for postgres-exporter, pg-tune.sh, an operator's
# psql and the 3 superuser_reserved_connections.
POSTGRES_OTHER_CONNS=60

# The URL setup.sh writes to .env. One query parameter only: start.sh
# sources .env, and an unquoted & there would background the assignment.
utxoset_url() {
    echo "utxoset://teranode:teranode@postgres:5432/utxoset?pool_max_conns=${UTXOSET_POOL_MAX_CONNS}"
}

# postgres_max_connections [pool_max_conns]
postgres_max_connections() {
    local pool="${1:-$UTXOSET_POOL_MAX_CONNS}"
    echo $(( UTXOSET_POOL_PROCESSES * pool + POSTGRES_OTHER_CONNS ))
}

utxo_store_label() {
    case "$1" in
        aerospike) echo "Aerospike" ;;
        utxoset)   echo "PostgreSQL UTXO store (utxoset)" ;;
        custom)    echo "custom utxostore" ;;
        *)         echo "$1" ;;
    esac
}

# _env_get <env_file> <key>
#   The value bash `source` and compose's env_file load: the last assignment.
_env_get() {
    local line v
    line=$(grep -E "^[[:space:]]*(export[[:space:]]+)?$2=" "$1" 2>/dev/null | tail -1 || true)
    [ -n "$line" ] || return 0
    v="${line#*=}"
    v="${v%$'\r'}"
    v="${v#\"}"; v="${v%\"}"
    v="${v#\'}"; v="${v%\'}"
    printf '%s' "$v"
}

# detect_utxo_store <env_file>
#   Prints aerospike, utxoset or custom. Returns 1, printing why on stderr,
#   when UTXO_STORE and utxostore disagree or UTXO_STORE is unknown.
detect_utxo_store() {
    local env_file="$1" store url
    store=$(_env_get "$env_file" UTXO_STORE)
    url=$(_env_get "$env_file" utxostore)

    case "$store" in
        "")
            case "$url" in
                "")          echo aerospike ;;
                utxoset://*) echo utxoset ;;
                *)           echo custom ;;
            esac
            return 0
            ;;
        aerospike)
            if [ -n "$url" ]; then
                echo "UTXO_STORE=aerospike, but utxostore is set (${url%%\?*}). Aerospike uses upstream's URL: remove the utxostore line, or set UTXO_STORE to match." >&2
                return 1
            fi
            ;;
        utxoset)
            case "$url" in
                utxoset://*) ;;
                *)
                    echo "UTXO_STORE=utxoset, but utxostore is '${url%%\?*}', not a utxoset:// URL. Re-run ./setup.sh, or set utxostore=$(utxoset_url)." >&2
                    return 1
                    ;;
            esac
            ;;
        *)
            echo "UTXO_STORE=${store} is not one of: ${UTXO_STORES}." >&2
            return 1
            ;;
    esac
    echo "$store"
}

# profiles_for_store <store> <profiles>
#   Prints <profiles> with the store's compose profiles added or removed.
#   aerospike-exporter runs only with both Aerospike and monitoring, and compose
#   profiles OR together, so it has its own profile, derived here.
profiles_for_store() {
    local store="$1" profiles="$2" p out="" monitoring=0
    local IFS=','
    for p in $profiles; do
        p="${p//[[:space:]]/}"
        [ "$p" = "monitoring" ] && monitoring=1
    done
    for p in $profiles; do
        p="${p//[[:space:]]/}"
        case "$p" in
            ""|aerospike|aerospike-monitoring) continue ;;
        esac
        out="${out:+$out,}$p"
    done
    if [ "$store" = "aerospike" ]; then
        out="aerospike${out:+,$out}"
        [ "$monitoring" -eq 1 ] && out="${out},aerospike-monitoring"
    fi
    echo "$out"
}

# ensure_utxo_store_env <env_file>
#   Brings a .env from before the selector in line: records UTXO_STORE and
#   adds the aerospike profiles, without which compose no longer starts
#   Aerospike. Rewrites COMPOSE_PROFILES when the store's profiles are missing
#   or stale. Leaves a custom utxostore untouched. Returns 1 on an
#   inconsistent .env (see detect_utxo_store).
ensure_utxo_store_env() {
    local env_file="$1" store profiles want lib_dir
    lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    store=$(detect_utxo_store "$env_file") || return 1
    [ "$store" = "custom" ] && return 0

    if [ -z "$(_env_get "$env_file" UTXO_STORE)" ]; then
        "${lib_dir}/env_writer.sh" "$env_file" UTXO_STORE "$store"
        echo_info "Recorded UTXO_STORE=${store} in .env (read from its utxostore setting)."
    fi

    profiles=$(_env_get "$env_file" COMPOSE_PROFILES)
    want=$(profiles_for_store "$store" "$profiles")
    if [ "$want" != "$profiles" ]; then
        "${lib_dir}/env_writer.sh" "$env_file" COMPOSE_PROFILES "$want"
        echo_info "COMPOSE_PROFILES=${want} (was ${profiles:-<unset>}): $(utxo_store_label "$store") profiles."
    fi
}

_compose_project() {
    if [ -n "${COMPOSE_PROJECT_NAME:-}" ]; then
        echo "$COMPOSE_PROJECT_NAME"
        return
    fi
    docker compose config 2>/dev/null | sed -n 's/^name: *//p' | head -1
}

# _project_volume_exists <volume>
#   Whether this compose project has created the named volume.
_project_volume_exists() {
    local project
    project=$(_compose_project)
    [ -n "$project" ] || return 1
    [ -n "$(docker volume ls -q \
        --filter "label=com.docker.compose.project=${project}" \
        --filter "label=com.docker.compose.volume=$1" 2>/dev/null)" ]
}

# _utxoset_db_has_tables
#   Best effort: asks a running postgres container whether the utxoset
#   database holds tables. False when postgres is down.
_utxoset_db_has_tables() {
    local n
    [ "$(docker inspect -f '{{.State.Running}}' postgres 2>/dev/null || true)" = "true" ] || return 1
    n=$(docker exec postgres psql -U postgres -d utxoset -tAc \
        "SELECT count(*) FROM pg_tables WHERE schemaname NOT IN ('pg_catalog','information_schema')" 2>/dev/null || true)
    [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -gt 0 ]
}

# installed_data_store
#   Prints which store's data this install holds: aerospike when the
#   aerospike-data volume exists (compose only creates it once Aerospike has
#   run), utxoset when a running postgres has tables in the utxoset database,
#   none otherwise. Prints nothing when docker isn't reachable.
installed_data_store() {
    command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1 || return 0
    if _project_volume_exists aerospike-data; then
        echo aerospike
    elif _utxoset_db_has_tables; then
        echo utxoset
    else
        echo none
    fi
}

# install_has_data
#   Whether this compose project has any data volume yet.
install_has_data() {
    command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1 || return 1
    _project_volume_exists postgres-data || _project_volume_exists aerospike-data
}

# explain_store_switch <from> <to>
#   What switching costs and how to do it. Printed by every refusal.
explain_store_switch() {
    echo_error "Switching from $(utxo_store_label "$1") to $(utxo_store_label "$2") is a reseed, not a migration:"
    echo_error "nothing converts one store's data into the other's. To switch:"
    echo_error "  ./stop.sh"
    echo_error "  ./clean.sh                  # deletes this node's data, both stores and the blockchain DB"
    echo_error "  ./setup.sh --utxo-store $2"
    echo_error "  ./seed.sh && ./start.sh     # or ./start.sh alone to sync from scratch"
    echo_error "Mainnet: about 600 GB to download plus about 3 h of import. See docs/UPDATING.md, \"Switching UTXO store\"."
}

# check_store_matches_data <store>
#   Returns 1, with the reseed explanation, when the data on disk belongs to
#   the other store. A custom store is not checked.
check_store_matches_data() {
    local store="$1" found
    [ "$store" = "custom" ] && return 0
    found=$(installed_data_store)
    case "$found" in
        ""|none) return 0 ;;
    esac
    [ "$found" = "$store" ] && return 0

    echo_error ".env selects $(utxo_store_label "$store") (UTXO_STORE=${store}), but this install holds $(utxo_store_label "$found") data."
    if [ "$found" = "aerospike" ]; then
        echo_error "(The aerospike-data volume exists. If you know it is stale, remove it with docker volume rm.)"
    fi
    explain_store_switch "$found" "$store"
    return 1
}

# check_utxoset_connections <env_file>
#   Warns when the utxoset pools could outgrow postgres' max_connections.
check_utxoset_connections() {
    local env_file="$1" url pool settings maxc need
    url=$(_env_get "$env_file" utxostore)
    pool=$(printf '%s' "$url" | sed -n 's/.*[?&]pool_max_conns=\([0-9][0-9]*\).*/\1/p')
    if [ -z "$pool" ]; then
        echo_warning "utxostore has no pool_max_conns: each Teranode process opens up to max(4, CPUs) connections to postgres."
        echo_warning "Fix: re-run ./setup.sh, or append ?pool_max_conns=${UTXOSET_POOL_MAX_CONNS} to utxostore in .env."
        return 0
    fi
    settings=$(_env_get "$env_file" POSTGRES_SETTINGS)
    maxc=$(printf '%s' ",${settings}," | sed -n 's/.*,max_connections=\([0-9][0-9]*\),.*/\1/p')
    maxc="${maxc:-100}"
    need=$(postgres_max_connections "$pool")
    if [ "$need" -gt "$maxc" ]; then
        echo_warning "utxoset pools (${UTXOSET_POOL_PROCESSES} processes x pool_max_conns=${pool}) plus ${POSTGRES_OTHER_CONNS} other connections need ${need}, but postgres max_connections=${maxc}."
        echo_warning "Fix: set max_connections=${need} in POSTGRES_SETTINGS in .env (or lower pool_max_conns), then ./start.sh."
    fi
}
