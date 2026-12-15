#!/bin/bash
# Graceful shutdown of the Teranode stack.

set -eo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_ROOT"

source "${REPO_ROOT}/lib/colors.sh"

if docker ps --format '{{.Names}}' | grep -q '^blockchain$'; then
    fsm_state=$("${REPO_ROOT}/lib/fsm.sh" state 2>/dev/null || true)
    if [ "$fsm_state" = "CATCHINGBLOCKS" ]; then
        # Teranode refuses manual transitions out of CATCHINGBLOCKS; the state
        # is persisted and ./start.sh resumes from it.
        echo_info "FSM in CATCHINGBLOCKS — skipping IDLE transition."
    else
        echo_info "Asking Teranode to enter IDLE state (best effort)..."
        if ! docker exec blockchain teranode-cli setfsmstate --fsmstate IDLE; then
            echo_warning "FSM IDLE transition failed — continuing with shutdown."
        fi
    fi
else
    echo_info "blockchain container not running — skipping FSM transition."
fi

echo_info "docker compose down (all profiles)..."
echo_info "This can take up to 5 minutes while Aerospike flushes its write buffers to disk."
# Include all known profiles so services like `seeder`, `peer`, `legacy`,
# `alert`, `monitoring`, `blockpersister`, `asset-cache` are taken down regardless
# of which profile the last `up` used. Otherwise their containers leak
# and leave phantom endpoints in the project network, breaking the next
# `up` with "endpoint with name X already exists in network".
# Explicit timeout: covers containers created before stop_grace_period was
# set (their stored StopTimeout is 10 s).
COMPOSE_PROFILES="seeding,p2p,legacy,alert,monitoring,blockpersister" \
    docker compose down --remove-orphans --timeout 300

echo_success "Stack stopped. Data volumes preserved. Run ./clean.sh to wipe them."
