#!/bin/bash
# Bring the Teranode stack up for the network configured in .env.

set -eo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_ROOT"

source "${REPO_ROOT}/lib/colors.sh"

if [ ! -f .env ]; then
    echo_error ".env not found. Run ./setup.sh first."
    exit 1
fi

# UTXO store: bring a .env from before the selector in line (Aerospike now
# runs behind the `aerospike` compose profile), and refuse to start on a
# store whose data isn't the data on disk. See lib/utxo_store.sh.
source "${REPO_ROOT}/lib/utxo_store.sh"
if ! UTXO_STORE_SELECTED=$(detect_utxo_store .env); then
    echo_error "Fix the UTXO store settings in .env (or re-run ./setup.sh), then ./start.sh."
    exit 1
fi
# Check the data before touching .env, so a refused start leaves it as it was.
if ! check_store_matches_data "$UTXO_STORE_SELECTED"; then
    echo_error "Not starting. .env is unchanged."
    exit 1
fi
ensure_utxo_store_env .env || exit 1
if [ "$UTXO_STORE_SELECTED" = "utxoset" ]; then
    check_utxoset_connections .env
fi

set -a
# shellcheck disable=SC1091
source .env
set +a

case ",${COMPOSE_PROFILES:-}," in
    *,blockpersister,*) HAS_PERSISTER=1 ;;
    *)                  HAS_PERSISTER=0 ;;
esac
TRIGGER="${pruner_block_trigger:-}"
TRIGGER="${TRIGGER//[[:space:]]/}"
if [ "$HAS_PERSISTER" -eq 0 ] && [ "$TRIGGER" != "OnBlockMined" ]; then
    echo_warning "pruner_block_trigger=${TRIGGER:-<unset, upstream default OnBlockPersisted>} but blockpersister is NOT in COMPOSE_PROFILES."
    echo_warning "Pruner will idle and spent UTXOs will accumulate. Fix: set pruner_block_trigger=OnBlockMined in .env (or re-run ./setup.sh)."
elif [ "$HAS_PERSISTER" -eq 1 ] && [ "$TRIGGER" = "OnBlockMined" ]; then
    echo_warning "pruner_block_trigger=OnBlockMined but blockpersister IS in COMPOSE_PROFILES."
    echo_warning "Pruner will not wait for archival. Consider pruner_block_trigger=OnBlockPersisted for coordinated pruning (or re-run ./setup.sh)."
fi

# compose/docker-teranode.yml pins GODEBUG=multipathtcp=0 (CVE-2026-98432),
# which replaces any GODEBUG the operator set. Say so instead of dropping it
# silently.
if [ -n "${GODEBUG:-}" ] && [ "$GODEBUG" != "multipathtcp=0" ]; then
    echo_warning "GODEBUG=${GODEBUG} is overridden: Teranode containers run with GODEBUG=multipathtcp=0 (see README, CVE-2026-98432)."
fi

NETWORK="${network:?network not set in .env}"

# Backfill for .env files written before Teranode required the key. Every
# Teranode service reads it from .env, so this runs before compose up. Not
# fatal: releases before the requirement still start without it.
source "${REPO_ROOT}/lib/admin_key.sh"
if ! ensure_admin_api_key .env; then
    echo_warning "Could not write grpc_admin_api_key to .env (not writable by $(id -un)?)."
    echo_warning "Newer Teranode releases will not start Blockchain without it. Fix: make .env writable and re-run, or add grpc_admin_api_key=<output of openssl rand -hex 32> to .env."
fi

echo_info "Network: $NETWORK"
echo_info "UTXO store: $(utxo_store_label "$UTXO_STORE_SELECTED")"
[ -n "${COMPOSE_PROFILES:-}" ] && echo_info "Profiles: $COMPOSE_PROFILES"

# Re-applied on every start: files arriving via a later git pull get the
# umask of that pull, not the modes setup.sh set.
source "${REPO_ROOT}/lib/config_perms.sh"
fix_config_perms "$REPO_ROOT"

docker compose up -d

echo ""
"${REPO_ROOT}/lib/fsm.sh" up || echo_warning "FSM transition failed — see above. Try ./status.sh and ./cli.sh setfsmstate --fsmstate CATCHINGBLOCKS (RUNNING on v0.15.x) manually."

echo ""
echo_success "Stack up. Useful URLs:"
echo "  Asset viewer:   http://localhost:8090"
echo "  RPC endpoint:   http://localhost:9292"
case ",${COMPOSE_PROFILES:-}," in
    *,monitoring,*)
        echo "  Grafana:        http://localhost:3005 (initial login: admin/admin — Grafana will prompt to change)"
        echo "  Prometheus:     http://localhost:9090"
        echo "  Kafka console:  http://localhost:8080"
        ;;
esac
if [ "${HOST_IP:-127.0.0.1}" = "0.0.0.0" ]; then
    echo ""
    echo_info "HOST_IP=0.0.0.0 — the asset endpoint is also reachable from another"
    echo_info "machine on the LAN at this host's IP (replace 'localhost' above)."
fi
echo ""
echo_info "Tail logs:  ./logs.sh blockchain"
echo_info "Status:     ./status.sh"

if [ -n "$asset_httpPublicAddress" ] || [ -n "$p2p_advertise_addresses" ]; then
    echo ""
    "${REPO_ROOT}/lib/reachability.sh" || true
fi
