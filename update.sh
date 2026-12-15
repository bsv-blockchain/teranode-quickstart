#!/bin/bash
# Check GitHub for a newer Teranode release, bump TERANODE_VERSION in .env.

set -eo pipefail

USAGE=$(cat <<'EOF'
Usage: ./update.sh [flags]

Check GitHub for a newer Teranode release, bump TERANODE_VERSION in .env,
print next steps. (Use ./start.sh afterwards to pull and recreate services.)

Flags:
  --check         Dry-run: show current vs latest, exit without changing .env
  --to <tag>      Pin to a specific tag (downgrade or forward-pin)
  --yes           Non-interactive: accept the prompt
  -h, --help      Show this help and exit
EOF
)

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_ROOT"

source "${REPO_ROOT}/lib/colors.sh"
source "${REPO_ROOT}/lib/github_release.sh"
source "${REPO_ROOT}/lib/conflict_wal.sh"

if [ ! -f .env ]; then
    echo_error ".env not found. Run ./setup.sh first."
    exit 1
fi

CHECK=0
AUTO_YES=0
PIN_TAG=""

while [ $# -gt 0 ]; do
    case "$1" in
        --check)   CHECK=1 ;;
        --to)      PIN_TAG="$2"; shift ;;
        --yes)     AUTO_YES=1 ;;
        -h|--help) echo "$USAGE"; exit 0 ;;
        *)         echo_error "Unknown flag: $1"; echo "$USAGE" >&2; exit 2 ;;
    esac
    shift
done

set -a
# shellcheck disable=SC1091
source .env
set +a

CURRENT="${TERANODE_VERSION:-unknown}"
# Strip whitespace / CR (defends against hand-edits, Windows line endings).
CURRENT="${CURRENT//[[:space:]]/}"

if [ -n "$PIN_TAG" ]; then
    TARGET="$PIN_TAG"
    echo_info "Pinning to user-specified tag: $TARGET"
else
    echo_info "Checking github.com/bsv-blockchain/teranode for latest release..."
    TARGET=$(latest_release_tag)
    if [ -z "$TARGET" ]; then
        echo_error "Failed to query GitHub Releases API."
        exit 1
    fi
fi

echo ""
echo_white "Current:  $CURRENT"
echo_white "Target:   $TARGET"
echo_white "Release:  $(release_html_url "$TARGET")"
echo ""

if versions_equal "$CURRENT" "$TARGET"; then
    echo_success "Already on $TARGET. Nothing to do."
    exit 0
fi

# Builds before v0.16.1-beta-5 write conflict intents without a recovery
# checklist, and v0.16.1-beta-5 and later refuse them (lib/conflict_wal.sh).
WAL_CHECK=0
if needs_conflict_wal_check "$CURRENT" "$TARGET"; then
    WAL_CHECK=1
fi

if [ "$CHECK" -eq 1 ]; then
    if [ "$WAL_CHECK" -eq 1 ]; then
        echo_info "$CURRENT may leave a conflict intent $TARGET refuses: the update will first check the conflict WAL is empty (block assembly stopped, Aerospike up)."
    fi
    echo_info "--check: not modifying .env or pulling images."
    exit 0
fi

# The WAL has to be read empty with block assembly stopped. This is
# update.sh's one Docker call, and it only reads. --yes answers the prompt
# below; it does not skip this.
if [ "$WAL_CHECK" -eq 1 ]; then
    echo_info "$CURRENT may leave a conflict intent $TARGET refuses: checking the conflict WAL is empty..."
    if ! check_conflict_wal; then
        exit 1
    fi
fi

if [ "$AUTO_YES" -ne 1 ]; then
    read -r -p "Apply update? [y/N]: " ans
    [[ "$ans" =~ ^[Yy] ]] || { echo_warning "Aborted."; exit 0; }
fi

"${REPO_ROOT}/lib/env_writer.sh" .env TERANODE_VERSION "$TARGET"
echo_success "Set TERANODE_VERSION=$TARGET in .env (was $CURRENT)"

# Remove a stale global GOGC override (shipped by older .env.example).
# env_file injects it into every container, and teranode skips its own
# per-service GC tuning (GOMEMLIMIT-aware GOGC=100) when GOGC is set in the
# environment — under big-block load the heap then runs deferred GC straight
# into the GOMEMLIMIT ceiling.
if grep -qE '^GOGC=' .env; then
    if [[ "$OSTYPE" == "darwin"* ]]; then
        sed -i '' '/^GOGC=/d' .env
    else
        sed -i '/^GOGC=/d' .env
    fi
    echo_info "Removed GOGC override from .env — teranode auto-tunes GC per service (GOMEMLIMIT from the container cap, GOGC=100)."
fi

# Backfill per-service memory caps for .env files created before quickstart
# grew MEM_LIMIT_* support. write_mem_limits --only-missing is idempotent and
# per-key: keys the user set (or that a previous run wrote) are never touched,
# and individually deleted keys are restored.
source "${REPO_ROOT}/lib/mem_limits.sh"
NETWORK="$(grep -E '^network=' .env | head -1 | cut -d= -f2 | tr -d '\r')"
TOTAL_RAM_GB=$(detect_total_ram_gb)
write_mem_limits .env "${NETWORK:-testnet}" "$TOTAL_RAM_GB" --only-missing
echo_info "Ensured per-service MEM_LIMIT_* caps in .env (host: ${TOTAL_RAM_GB}GB; existing values untouched)."

echo ""
echo_info "Next: ./start.sh"
echo_info "  (docker compose pulls the new image and recreates only the changed services;"
echo_info "   running on top of an existing stack is fine — data volumes persist)"
