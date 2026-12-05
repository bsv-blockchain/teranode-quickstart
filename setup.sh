#!/bin/bash
# Interactive first-time setup for Teranode Quickstart.
# Picks network, UTXO store + mode, gathers credentials, and writes .env.

set -eo pipefail

USAGE=$(cat <<'EOF'
Usage: ./setup.sh [flags]

Interactive first-time setup: asks for the network, UTXO store, run mode and
credentials, then writes .env (backing up an existing one to .env.bak).

Flags:
  --utxo-store <aerospike|utxoset>
                  Choose the UTXO store without asking:
                    aerospike  Aerospike (default)
                    utxoset    PostgreSQL UTXO store (utxoset)
                  On an install that already holds data, choosing the other
                  store is refused: switching is a reseed (docs/UPDATING.md).
  -h, --help      Show this help and exit
EOF
)

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_ROOT"

source "${REPO_ROOT}/lib/colors.sh"
source "${REPO_ROOT}/lib/utxo_store.sh"

ENV_FILE="${REPO_ROOT}/.env"
ENV_EXAMPLE="${REPO_ROOT}/.env.example"

STORE=""
while [ $# -gt 0 ]; do
    case "$1" in
        --utxo-store)
            [ $# -ge 2 ] || { echo_error "--utxo-store needs a value: aerospike or utxoset"; exit 2; }
            STORE="$2"; shift ;;
        --utxo-store=*) STORE="${1#*=}" ;;
        -h|--help) echo "$USAGE"; exit 0 ;;
        *) echo_error "Unknown flag: $1"; echo "$USAGE" >&2; exit 2 ;;
    esac
    shift
done
case "$STORE" in
    ""|aerospike|utxoset) ;;
    *) echo_error "--utxo-store must be aerospike or utxoset, not '$STORE'"; exit 2 ;;
esac

prompt() {
    local msg="$1"
    local default="$2"
    local var
    if [ -n "$default" ]; then
        read -r -p "$(echo -e "${CYAN}${msg}${NC} [${default}]: ")" var
        echo "${var:-$default}"
    else
        read -r -p "$(echo -e "${CYAN}${msg}${NC}: ")" var
        echo "$var"
    fi
}

pick_one() {
    local prompt_msg="$1"; shift
    local options=("$@")
    local i=1
    echo_cyan "$prompt_msg" >&2
    for opt in "${options[@]}"; do
        if [ "$i" -eq 1 ]; then
            echo "  $i) $opt  (default — press Enter)" >&2
        else
            echo "  $i) $opt" >&2
        fi
        i=$((i + 1))
    done
    local choice
    while true; do
        read -r -p "Selection [1-${#options[@]}]: " choice
        choice="${choice:-1}"
        if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "${#options[@]}" ]; then
            echo "${options[$((choice - 1))]}"
            return
        fi
        echo_warning "Pick a number between 1 and ${#options[@]}." >&2
    done
}

# yes_no <prompt> [Y|N]
# Default Y → enter accepts yes. Default N → enter accepts no.
# Returns 0 on yes, 1 on no.
yes_no() {
    local msg="$1"
    local default="${2:-Y}"
    local hint
    if [ "$default" = "Y" ]; then hint="Y/n"; else hint="y/N"; fi
    local var
    while true; do
        read -r -p "$(echo -e "${CYAN}${msg}${NC} [${hint}]: ")" var
        var="${var:-$default}"
        case "$var" in
            [Yy]|[Yy][Ee][Ss]) return 0 ;;
            [Nn]|[Nn][Oo])     return 1 ;;
            *) echo_warning "Answer y or n." >&2 ;;
        esac
    done
}

gen_secret() {
    openssl rand -hex 16 2>/dev/null || head -c 32 /dev/urandom | xxd -p | head -c 32
}

echo_green "=================================================="
echo_green "  Teranode Quickstart — first-time setup"
echo_green "=================================================="
echo ""

NETWORK=$(pick_one "Which network?" "teratestnet" "testnet" "mainnet" "regtest")
echo_info "Selected: $NETWORK"
echo ""

if [ "$NETWORK" = "mainnet" ]; then
    echo_yellow "Mainnet has substantial resource requirements; review docs/NETWORKS.md before continuing."
    echo ""
fi

# The store this install already uses, if any: re-running setup keeps it
# unless asked otherwise, and refuses to switch an install that holds data.
# An .env whose UTXO_STORE and utxostore disagree counts as custom.
PREV_STORE=""
if [ -f "$ENV_FILE" ] && ! PREV_STORE=$(detect_utxo_store "$ENV_FILE" 2>/dev/null); then
    PREV_STORE=custom
fi

if [ -z "$STORE" ]; then
    echo_cyan "UTXO store — where Teranode keeps the unspent outputs:"
    echo "   Aerospike                        the default. Keeps its index in RAM; data on SSD."
    echo "   PostgreSQL UTXO store (utxoset)  the UTXO set in its own database on the"
    echo "                                    postgres container, next to the blockchain store."
    echo "   Both need the same disk (see below). Switching later means a reseed."
    LABEL_A="Aerospike"
    LABEL_U="PostgreSQL UTXO store (utxoset)"
    if [ "$PREV_STORE" = "utxoset" ]; then
        STORE_CHOICE=$(pick_one "Which UTXO store?" "$LABEL_U" "$LABEL_A")
    else
        STORE_CHOICE=$(pick_one "Which UTXO store?" "$LABEL_A" "$LABEL_U")
    fi
    if [ "$STORE_CHOICE" = "$LABEL_U" ]; then STORE=utxoset; else STORE=aerospike; fi
fi
echo_info "UTXO store: $(utxo_store_label "$STORE")"

if [ -n "$PREV_STORE" ] && [ "$PREV_STORE" != "$STORE" ] && install_has_data; then
    echo ""
    echo_error "This install already holds data, and its .env uses $(utxo_store_label "$PREV_STORE")."
    explain_store_switch "$PREV_STORE" "$STORE"
    echo_error "Nothing written."
    exit 1
fi
if ! check_store_matches_data "$STORE"; then
    echo_error "Nothing written."
    exit 1
fi

if [ "$STORE" = "utxoset" ]; then
    echo_info "  PostgreSQL gets about half of the Docker host's RAM (a memory cap, its buffers"
    echo_info "  and page cache), tuned for this host by setup. The disk and RAM guidance below"
    echo_info "  is the same as for Aerospike; mainnet's UTXO database is an estimated 1 TB."
    echo_info "  Old transaction lookups in the asset API need the archival profile: see"
    echo_info "  README \"PostgreSQL UTXO store (utxoset)\"."
else
    echo_info "  Aerospike holds its primary index in RAM and its records on SSD."
fi
echo ""

echo_cyan "Run mode:"
echo "   listen_only  — safe default, no public exposure"
echo "   full         — requires public endpoints (asset URL + P2P advertise addr)"
if yes_no "Run in full mode?" N; then
    MODE=full
else
    MODE=listen_only
fi
echo_info "Mode: $MODE"
echo ""

echo_cyan "Archival mode runs the optional blockpersister service, which keeps full"
echo_cyan "raw block history on disk. Most operators don't need it (Teranode prunes"
echo_cyan "spent UTXOs after 288 blocks by default). Useful for indexers / explorers /"
echo_cyan "research. Costs significant disk (multiple TB on mainnet)."
if yes_no "Enable archival mode?" N; then ARCHIVAL=true; else ARCHIVAL=false; fi
echo ""

echo_cyan "Monitoring stack: Grafana dashboards, Prometheus, Postgres and Aerospike"
echo_cyan "exporters, and the Kafka (Redpanda) console. Optional — handy for visibility"
echo_cyan "while syncing and tuning, but not required to run a node. Adds ~5 containers"
echo_cyan "and ~1GB RAM."
if yes_no "Enable monitoring stack?" Y; then MONITORING=true; else MONITORING=false; fi
echo ""

PROFILES="legacy,p2p"
[ "$ARCHIVAL" = "true" ]   && PROFILES="${PROFILES},blockpersister"
[ "$MONITORING" = "true" ] && PROFILES="${PROFILES},monitoring"
PROFILES=$(profiles_for_store "$STORE" "$PROFILES")

echo_info "Running system checks for $NETWORK..."
if ! "${REPO_ROOT}/lib/check_requirements.sh" "$NETWORK" "$PROFILES"; then
    echo_warning "Some checks warned."
    yes_no "Proceed anyway?" N || exit 1
fi
echo ""

ASSET_PUBLIC_URL=""
P2P_ADVERTISE_ADDR=""
if [ "$MODE" = "full" ]; then
    echo_cyan "Full mode requires you to expose this node to the public internet."
    echo_cyan "Quickstart does NOT configure a reverse proxy, TLS, or tunnel for you."
    echo_cyan "Set these up yourself (Caddy, Cloudflare Tunnel, nginx, VPS, etc.)"
    echo_cyan "then tell us the resulting public addresses:"
    echo ""
    ASSET_BASE_URL=""
    while [ -z "$ASSET_BASE_URL" ]; do
        ASSET_BASE_URL=$(prompt "Asset API public base URL (https://node.example.com)" "")
    done
    ASSET_PUBLIC_URL="${ASSET_BASE_URL%/}/api/v1"
    echo_cyan "P2P advertise address — libp2p multiaddr format:"
    echo "   /dns4/<hostname>/tcp/9905    (DNS, recommended)"
    echo "   /ip4/<ip>/tcp/9905           (IPv4 literal)"
    echo "   /ip6/<ip>/tcp/9905           (IPv6 literal)"
    while [ -z "$P2P_ADVERTISE_ADDR" ]; do
        P2P_ADVERTISE_ADDR=$(prompt "P2P advertise addr" "")
    done
    echo_info "Reachability will be probed automatically after start.sh."
    echo ""
fi

default_client_name="teranode-$(gen_secret | head -c 4)"
CLIENT_NAME=$(prompt "Client name (shown in explorer)" "$default_client_name")
echo ""

if yes_no "Auto-generate RPC credentials?" Y; then
    RPC_USER="teranode"
    RPC_PASS=$(gen_secret)
else
    RPC_USER=""
    while [ -z "$RPC_USER" ]; do
        RPC_USER=$(prompt "RPC user" "teranode")
    done
    RPC_PASS=""
    while [ -z "$RPC_PASS" ]; do
        RPC_PASS=$(prompt "RPC password" "$(gen_secret)")
    done
fi

echo ""
echo_cyan "Host IP binding — controls ONLY these 3 ports:"
echo "   8090  asset viewer UI                  (always on)"
echo "   8000  asset-cache public API           (p2p profile only)"
echo "   9905  P2P inbound peer connections     (p2p profile only)"
echo_cyan "Everything else (RPC, Grafana, Prometheus, Kafka, Postgres, Aerospike) stays"
echo_cyan "hardcoded to 127.0.0.1 regardless. Options:"
echo "   127.0.0.1  localhost only (safe default, works behind NAT)"
echo "   0.0.0.0    all interfaces (needed when another host / reverse proxy needs to reach these)"
HOST_IP=$(prompt "Host IP" "127.0.0.1")

echo ""
echo_green "Summary"
echo "  Network:     $NETWORK"
echo "  UTXO store:  $(utxo_store_label "$STORE")"
echo "  Mode:        $MODE"
echo "  Archival:    $ARCHIVAL"
echo "  Monitoring:  $MONITORING"
echo "  Client name: $CLIENT_NAME"
[ -n "$ASSET_PUBLIC_URL" ]  && echo "  Asset URL:   $ASSET_PUBLIC_URL"
[ -n "$P2P_ADVERTISE_ADDR" ] && echo "  P2P addr:    $P2P_ADVERTISE_ADDR"
[ -n "$RPC_USER" ]          && echo "  RPC user:    $RPC_USER  (password hidden)"
echo "  Host IP:     $HOST_IP"
echo ""
if ! yes_no "Write .env?" Y; then
    echo_warning "Aborted — nothing written."
    exit 0
fi

if [ -f "$ENV_FILE" ]; then
    cp "$ENV_FILE" "${ENV_FILE}.bak"
    echo_info "Backed up existing .env to .env.bak"
fi
cp "$ENV_EXAMPLE" "$ENV_FILE"
echo_info "Wrote fresh .env from .env.example"

case "$NETWORK" in
    mainnet)     MIN_FEE="0.00000100"; BLOCK_MAX="4294967296"; EXCESSIVE="10737418240" ;;
    testnet)     MIN_FEE="0.00000001"; BLOCK_MAX="4294967296"; EXCESSIVE="10737418240" ;;
    regtest)     MIN_FEE="0";          BLOCK_MAX="4294967296"; EXCESSIVE="10737418240" ;;
    teratestnet) MIN_FEE="0.00000001"; BLOCK_MAX="1073741824"; EXCESSIVE="1073741824"  ;;
esac

"${REPO_ROOT}/lib/env_writer.sh" "$ENV_FILE" network                  "$NETWORK"
"${REPO_ROOT}/lib/env_writer.sh" "$ENV_FILE" SETTINGS_CONTEXT         "docker.m"
"${REPO_ROOT}/lib/env_writer.sh" "$ENV_FILE" HOST_IP                  "$HOST_IP"
"${REPO_ROOT}/lib/env_writer.sh" "$ENV_FILE" COMPOSE_PROFILES         "$PROFILES"
"${REPO_ROOT}/lib/env_writer.sh" "$ENV_FILE" listen_mode              "$MODE"
"${REPO_ROOT}/lib/env_writer.sh" "$ENV_FILE" asset_httpPublicAddress  "$ASSET_PUBLIC_URL"
"${REPO_ROOT}/lib/env_writer.sh" "$ENV_FILE" p2p_advertise_addresses  "$P2P_ADVERTISE_ADDR"
"${REPO_ROOT}/lib/env_writer.sh" "$ENV_FILE" rpc_user                 "$RPC_USER"
"${REPO_ROOT}/lib/env_writer.sh" "$ENV_FILE" rpc_pass                 "$RPC_PASS"
"${REPO_ROOT}/lib/env_writer.sh" "$ENV_FILE" clientName               "$CLIENT_NAME"
"${REPO_ROOT}/lib/env_writer.sh" "$ENV_FILE" minminingtxfee           "$MIN_FEE"
"${REPO_ROOT}/lib/env_writer.sh" "$ENV_FILE" blockmaxsize             "$BLOCK_MAX"
"${REPO_ROOT}/lib/env_writer.sh" "$ENV_FILE" excessiveblocksize       "$EXCESSIVE"
if [ "$ARCHIVAL" = "true" ]; then
    PRUNER_TRIGGER="OnBlockPersisted"
else
    PRUNER_TRIGGER="OnBlockMined"
fi
"${REPO_ROOT}/lib/env_writer.sh" "$ENV_FILE" pruner_block_trigger     "$PRUNER_TRIGGER"
"${REPO_ROOT}/lib/env_writer.sh" "$ENV_FILE" POSTGRES_PASSWORD        "$(gen_secret)"
"${REPO_ROOT}/lib/env_writer.sh" "$ENV_FILE" UTXO_STORE               "$STORE"
if [ "$STORE" = "utxoset" ]; then
    "${REPO_ROOT}/lib/env_writer.sh" "$ENV_FILE" utxostore            "$(utxoset_url)"
    "${REPO_ROOT}/lib/env_writer.sh" "$ENV_FILE" USE_LOCAL_AEROSPIKE  "false"
    # Skip the tx body for transactions mined at or below the highest
    # hardcoded checkpoint: most of an initial sync's WAL. Old transactions
    # then have no body in the store; see README "PostgreSQL UTXO store
    # (utxoset)" for what that costs and how to get them back.
    "${REPO_ROOT}/lib/env_writer.sh" "$ENV_FILE" utxostore_skipTxBodyBelowCheckpoint "true"
fi

# Shared key every Teranode service needs to call Blockchain. Reuse the key
# from the .env being replaced, so re-running setup does not rotate it.
source "${REPO_ROOT}/lib/admin_key.sh"
if [ -f "${ENV_FILE}.bak" ]; then
    OLD_ADMIN_KEY=$(grep -E '^grpc_admin_api_key=' "${ENV_FILE}.bak" | head -1 | cut -d= -f2- || true)
    if [ -n "$OLD_ADMIN_KEY" ]; then
        "${REPO_ROOT}/lib/env_writer.sh" "$ENV_FILE" grpc_admin_api_key "$OLD_ADMIN_KEY"
    fi
fi
ensure_admin_api_key "$ENV_FILE"

# Per-service container memory caps scaled to this host's RAM. Teranode
# derives GOMEMLIMIT from each cap, keeping any single service from starving
# Aerospike/Postgres on the host. See lib/mem_limits.sh.
source "${REPO_ROOT}/lib/mem_limits.sh"
TOTAL_RAM_GB=$(detect_total_ram_gb)
MEM_LIMITS=$(compute_mem_limits "$NETWORK" "$TOTAL_RAM_GB")
echo ""
echo_info "Writing per-service memory limits for a ${TOTAL_RAM_GB}GB host:"
echo "$MEM_LIMITS" | sed 's/^/    /'
write_mem_limits "$ENV_FILE" "$NETWORK" "$TOTAL_RAM_GB"

if [ "$STORE" = "utxoset" ]; then
    # Postgres memory cap, /dev/shm and -c settings for a UTXO-sized
    # workload, scaled to the same RAM figure. See lib/postgres_tuning.sh.
    source "${REPO_ROOT}/lib/postgres_tuning.sh"
    echo ""
    echo_info "Writing Postgres settings for the utxoset store:"
    compute_postgres_settings "$NETWORK" "$TOTAL_RAM_GB" | sed 's/^/    /'
    write_postgres_settings "$ENV_FILE" "$NETWORK" "$TOTAL_RAM_GB"
fi

source "${REPO_ROOT}/lib/config_perms.sh"
fix_config_perms "$REPO_ROOT"

echo ""
echo_green "Setup complete."
case "$NETWORK" in
    teratestnet)
        echo_info "Next — pick one:"
        echo_info "  ./start.sh"
        echo_info "    (sync from scratch)"
        echo_info "  ./seed.sh 000000002ea94a515ad9fd40d710fd249fe8610acef7b74f459446812d565187 && ./start.sh"
        echo_info "    (seed from the canonical teratestnet snapshot first — much faster)"
        ;;
    mainnet|testnet)
        echo_info "Next — pick one:"
        echo_info "  ./start.sh"
        echo_info "    (sync from scratch)"
        echo_info "  ./seed.sh && ./start.sh"
        echo_info "    (prompts to fetch latest BSVA-hosted ${NETWORK} snapshot, then seeds — much faster)"
        ;;
    *)
        echo_info "Next: ./start.sh"
        ;;
esac
