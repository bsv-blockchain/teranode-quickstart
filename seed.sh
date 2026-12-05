#!/bin/bash
# Seed Teranode from a UTXO snapshot.
#
# Usage:
#   ./seed.sh                                     # prompt to fetch BSVA-hosted snapshot
#   ./seed.sh <block-hash> <local-seed-dir>      # use existing local seed data (BYO)
#
# Snapshots: BSVA hosts at https://bsva-teranode-seeds.s3.gra.io.cloud.ovh.net/<network>-teranode/<height>/
# for mainnet, testnet, and teratestnet. ./seed-fetch.sh discovers the latest
# completed height and downloads it. Prefer to build your own? Pass a local
# directory containing the .utxo-headers + .utxo-set files instead.
#
# Requires:
#   - Stack NOT running with existing state. Seeding populates the UTXO store
#     (Aerospike, or the utxoset database on postgres) and the blockchain
#     store directly; running services will conflict. Run ./clean.sh first
#     if you're reseeding into an existing volume.
#
# Note: snapshots are typically pruned — spent UTXOs are NOT in the seed, so
# historical queries return less than a fully-synced node. For complete
# transaction history, skip seeding and let the node sync from scratch.

set -eo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_ROOT"

source "${REPO_ROOT}/lib/colors.sh"
source "${REPO_ROOT}/lib/utxo_store.sh"

if [ -f .env ]; then
    if ! UTXO_STORE_SELECTED=$(detect_utxo_store .env); then
        echo_error "Fix the UTXO store settings in .env (or re-run ./setup.sh), then re-run."
        exit 1
    fi
    if ! check_store_matches_data "$UTXO_STORE_SELECTED"; then
        echo_error "Not seeding. .env is unchanged."
        exit 1
    fi
    ensure_utxo_store_env .env || exit 1
else
    UTXO_STORE_SELECTED=aerospike
fi

set -a
[ -f .env ] && source .env
set +a

HASH="${1:-}"
SOURCE="${2:-}"

NETWORK="${network:-testnet}"

case "$NETWORK" in
    mainnet|testnet|teratestnet) ;;
    *)
        echo_error "Seeding not supported for network: $NETWORK"
        echo_info "Supported: mainnet | testnet | teratestnet"
        exit 2
        ;;
esac

# No args → prompt to fetch BSVA-hosted snapshot for the configured network.
if [ -z "$HASH" ] && [ -z "$SOURCE" ]; then
    echo_info "BSVA hosts ${NETWORK} snapshots at https://bsva-teranode-seeds.s3.gra.io.cloud.ovh.net/${NETWORK}-teranode/"
    echo_info "You can also build your own seed data and pass the directory to seed.sh."
    read -p "$(echo_yellow "Fetch the latest BSVA-hosted snapshot now? [Y/n]: ")" reply
    reply=${reply:-Y}
    if [[ "$reply" =~ ^[Yy]$ ]]; then
        "${REPO_ROOT}/seed-fetch.sh" || exit $?
        if [ ! -f "${REPO_ROOT}/seed-cache/.last-fetch.env" ]; then
            echo_error "seed-fetch.sh did not produce expected state file."
            exit 1
        fi
        # shellcheck source=/dev/null
        source "${REPO_ROOT}/seed-cache/.last-fetch.env"
        HASH="$FETCHED_HASH"
        SOURCE="$FETCHED_DIR"
    else
        echo_info "Skipping fetch. Build your own seed data, then run:"
        echo_info "  ./seed.sh <block-hash> <local-seed-dir>"
        # Non-zero so chained invocations like `./seed.sh && ./start.sh` don't continue.
        exit 2
    fi
fi

if [ -z "$HASH" ] || [ -z "$SOURCE" ]; then
    echo_error "Both <block-hash> and <local-seed-dir> are required."
    echo_info "Usage: ./seed.sh <block-hash> <local-seed-dir>"
    echo_info "Or run ./seed.sh with no args to fetch a BSVA-hosted snapshot."
    exit 2
fi

if [ ! -d "$SOURCE" ]; then
    echo_error "Local seed directory does not exist: $SOURCE"
    exit 1
fi
if [ -z "$(ls -A "$SOURCE" 2>/dev/null)" ]; then
    echo_error "Local seed directory is empty: $SOURCE"
    exit 1
fi
MOUNT_DIR="$(cd "$SOURCE" && pwd)"
echo_info "Using seed directory: $MOUNT_DIR"

# --profile would replace COMPOSE_PROFILES from .env and drop the store's
# profile (aerospike), so add seeding to the list instead.
SEED_PROFILES="${COMPOSE_PROFILES:+${COMPOSE_PROFILES},}seeding"
case "$UTXO_STORE_SELECTED" in
    aerospike) STORE_SERVICES=(aerospike) ;;
    *)         STORE_SERVICES=() ;;   # utxoset lives on postgres, a seeder dependency
esac

echo_info "Starting seeder service + dependencies (${STORE_SERVICES[*]:+${STORE_SERVICES[*]}, }postgres, kafka) ..."
SEED_DATA_PATH="$MOUNT_DIR" COMPOSE_PROFILES="$SEED_PROFILES" docker compose up -d seeder "${STORE_SERVICES[@]}"

echo_info "Waiting 10s for dependencies to settle ..."
sleep 10

# utxoset: only the seeder gets seeding=true. In seeding mode the store writes
# coins with their block height and no containment or identity rows, which a
# running node must never do, so the node keeps .env's URL without it.
SEEDER_ENV=()
if [ "$UTXO_STORE_SELECTED" = "utxoset" ]; then
    case "$utxostore" in
        *\?*) SEED_URL="${utxostore}&seeding=true" ;;
        *)    SEED_URL="${utxostore}?seeding=true" ;;
    esac
    SEEDER_ENV=(-e "utxostore=${SEED_URL}")
    echo_info "Seeding the PostgreSQL UTXO store (utxoset) in seeding mode."
fi

echo_info "Running teranode-cli seeder -inputDir /seed -hash $HASH ..."
if docker exec "${SEEDER_ENV[@]}" seeder teranode-cli seeder -inputDir /seed -hash "$HASH"; then
    echo_success "Seeding completed."
else
    echo_error "Seeding failed."
    COMPOSE_PROFILES="$SEED_PROFILES" docker compose rm -fsv seeder
    exit 1
fi

echo_info "Stopping seeder ..."
COMPOSE_PROFILES="$SEED_PROFILES" docker compose rm -fsv seeder

echo_success "Done. Run ./start.sh to bring the full stack up with the seeded data."
