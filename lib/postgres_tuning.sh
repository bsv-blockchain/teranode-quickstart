#!/bin/bash
# Postgres sizing for the PostgreSQL UTXO store (utxoset).
#
# On an Aerospike install postgres holds only the blockchain store and runs
# stock: none of these keys is written, and compose falls back to postgres'
# own defaults. With utxoset the UTXO set lives in postgres too, so setup.sh
# writes three keys:
#
#   MEM_LIMIT_POSTGRES  container memory cap, in the MEM_LIMIT_* scheme
#                       (lib/mem_limits.sh). 50% of host RAM: postgres takes
#                       the share Aerospike holds on an Aerospike install. The
#                       cgroup charges page cache to the container, so the cap
#                       bounds postgres' cache as well as its processes, and
#                       effective_cache_size below is sized inside it.
#   POSTGRES_SHM_SIZE   /dev/shm size. Docker's default is 64 MB. Postgres
#                       allocates dynamic shared memory there for parallel
#                       query (hash joins, sorts, bitmap scans across workers),
#                       and a 64 MB tmpfs fails those with "could not resize
#                       shared memory segment". shared_buffers does not live
#                       there. A limit, not a reservation: tmpfs pages count
#                       against the cap only while used.
#   POSTGRES_SETTINGS   comma-separated name=value pairs, passed to postgres
#                       as -c flags by config/postgres-entrypoint.sh.
#
# The values in POSTGRES_SETTINGS, and why:
#
#   max_connections      lib/utxo_store.sh: UTXOSET_POOL_PROCESSES pools of
#                        pool_max_conns each, plus the blockchain store's
#                        pool and a reserve. Matches pool_max_conns in the
#                        utxostore URL; start.sh warns when they drift.
#   shared_buffers       25% of host RAM, at most 16 GB. Without huge pages
#                        every backend maps the buffer pages it touches, so
#                        page tables grow with shared_buffers x connections;
#                        past 16 GB the OS page cache serves the rest of the
#                        working set more cheaply.
#   effective_cache_size 3/4 of the container cap: shared_buffers plus the page
#                        cache the cap leaves after backend memory. A planner
#                        hint only, so index scans are costed against the
#                        cache postgres can actually keep.
#   work_mem             (cap - shared_buffers) / (max_connections x 2),
#                        between 4 MB and 64 MB, so that every connection
#                        running two sort or hash steps at once still fits
#                        the cap. The store's statements join batches of
#                        hundreds of keys unpacked with unnest, which stay
#                        well inside that.
#   maintenance_work_mem cap / 32, between 64 MB and 2 GB. The pruner runs
#                        REINDEX CONCURRENTLY on bloated UTXO index
#                        partitions, and each of the 3 autovacuum workers may
#                        use this much.
#   wal_buffers          64MB. The default stops at 16 MB (one WAL segment).
#                        Upstream measured this store serialising on WAL
#                        insertion well before disk bandwidth on an initial
#                        sync (settings.conf, utxostore_skipTxBodyBelowCheckpoint).
#   wal_compression      lz4. Compresses the full-page images written after
#                        each checkpoint, which dominate WAL volume on
#                        index-heavy tables. Cheap on CPU.
#   max_wal_size         per network: mainnet 64GB, testnet 16GB, teratestnet
#                        8GB, regtest 2GB, about 3-8% of the recommended disk
#                        (lib/check_requirements.sh). Fewer forced checkpoints
#                        mean fewer full-page images. The WAL directory can
#                        grow to about this size, and crash recovery replays
#                        up to it.
#   min_wal_size         max_wal_size / 4, so WAL segments are recycled rather
#                        than deleted and created again under a steady load.
#   checkpoint_timeout   15min, against the 5 min default: spreads checkpoint
#                        I/O and cuts full-page images. max_wal_size still
#                        forces one sooner under heavy writes.
#   random_page_cost     1.1. SSDs (README: required for this workload) make
#                        random reads nearly as cheap as sequential ones;
#                        the default of 4 steers the planner off index scans.
#   effective_io_concurrency 200. Lets bitmap heap scans prefetch in
#                        parallel, as SSDs allow.
#   autovacuum_vacuum_cost_limit 2000. Each block leaves about 33,000 dead
#                        rows in the UTXO table (stores/utxo/utxoset/OVERVIEW.md),
#                        and the store sets its per-table autovacuum
#                        thresholds itself. The default cost budget (200)
#                        throttles vacuum to a few MB/s, too slow to keep up.
#
# Left alone: synchronous_commit, commit_delay and commit_siblings, which
# pg-tune.sh toggles with ALTER SYSTEM. A -c flag outranks ALTER SYSTEM, so
# setting them here would silently disable pg-tune.sh. Also left alone: jit
# and plan_cache_mode, which the store sets on its own connections.
#
# Sourceable library. Provides:
#   compute_postgres_settings <network> <total_gb>
#       -> MEM_LIMIT_POSTGRES=, POSTGRES_SHM_SIZE=, POSTGRES_SETTINGS= lines
#   write_postgres_settings <env_file> <network> <total_gb> [--only-missing]

_pg_clamp() {
    local v="$1" lo="$2" hi="$3"
    [ "$v" -lt "$lo" ] && v="$lo"
    [ "$v" -gt "$hi" ] && v="$hi"
    echo "$v"
}

# _pg_mb <mb> -> "16GB" when whole gigabytes, else "768MB" (postgres units)
_pg_mb() {
    if [ $(( $1 % 1024 )) -eq 0 ]; then echo "$(( $1 / 1024 ))GB"; else echo "${1}MB"; fi
}

compute_postgres_settings() {
    local network="$1" total_gb="$2"
    if ! [[ "$total_gb" =~ ^[0-9]+$ ]] || [ "$total_gb" -lt 1 ]; then
        echo "compute_postgres_settings: invalid total_gb '$total_gb'" >&2
        return 1
    fi

    local lib_dir
    lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    # shellcheck source=lib/utxo_store.sh
    source "${lib_dir}/utxo_store.sh"

    local total_mb=$(( total_gb * 1024 ))
    local cap_mb sb_mb ecs_mb maxc work_mb maint_mb wal_mb
    cap_mb=$(_pg_clamp $(( total_mb / 2 )) 1024 "$total_mb")
    sb_mb=$(_pg_clamp $(( total_mb / 4 )) 128 16384)
    ecs_mb=$(( cap_mb * 3 / 4 ))
    maxc=$(postgres_max_connections)
    work_mb=$(_pg_clamp $(( (cap_mb - sb_mb) / (maxc * 2) )) 4 64)
    maint_mb=$(_pg_clamp $(( cap_mb / 32 )) 64 2048)
    case "$network" in
        mainnet)     wal_mb=65536 ;;
        testnet)     wal_mb=16384 ;;
        teratestnet) wal_mb=8192 ;;
        *)           wal_mb=2048 ;;
    esac

    local cap
    if [ $(( cap_mb % 1024 )) -eq 0 ]; then cap="$(( cap_mb / 1024 ))g"; else cap="${cap_mb}m"; fi

    echo "MEM_LIMIT_POSTGRES=${cap}"
    echo "POSTGRES_SHM_SIZE=2g"
    local s="max_connections=${maxc}"
    s="${s},shared_buffers=$(_pg_mb "$sb_mb")"
    s="${s},effective_cache_size=$(_pg_mb "$ecs_mb")"
    s="${s},work_mem=$(_pg_mb "$work_mb")"
    s="${s},maintenance_work_mem=$(_pg_mb "$maint_mb")"
    s="${s},wal_buffers=64MB,wal_compression=lz4"
    s="${s},max_wal_size=$(_pg_mb "$wal_mb"),min_wal_size=$(_pg_mb $(( wal_mb / 4 )))"
    s="${s},checkpoint_timeout=15min"
    s="${s},random_page_cost=1.1,effective_io_concurrency=200"
    s="${s},autovacuum_vacuum_cost_limit=2000"
    echo "POSTGRES_SETTINGS=${s}"
}

# write_postgres_settings <env_file> <network> <total_gb> [--only-missing]
# --only-missing: keep keys already present (update.sh: never clobber tuning).
write_postgres_settings() {
    local env_file="$1" network="$2" total_gb="$3" only_missing="${4:-}"
    local lib_dir line key
    lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    while IFS= read -r line; do
        key="${line%%=*}"
        if [ "$only_missing" = "--only-missing" ] && grep -qE "^[[:space:]]*(export[[:space:]]+)?${key}=" "$env_file" 2>/dev/null; then
            continue
        fi
        "${lib_dir}/env_writer.sh" "$env_file" "$key" "${line#*=}"
    done < <(compute_postgres_settings "$network" "$total_gb")
}
