#!/bin/bash
# Conflict WAL guard for moving off a build that writes legacy conflict intents.
#
# v0.16.0-beta-1 through v0.16.0, v0.16.1-beta-1..4 and v0.16.1-beta-txmeta-1/2
# write forward-only conflict intents with no recovery checklist. From
# v0.16.1-beta-5 on, v0.16.1 included, block assembly refuses such an intent at
# startup and does not start until it is repaired
# (bsv-blockchain/teranode#2023). Any stop can leave one behind, a graceful one
# included, so the WAL has to be read empty after block assembly has stopped and
# before the new image runs.
#
# The check is one read-only `docker exec aerospike asinfo` call. It needs
# Aerospike up and block assembly down. Sourced by update.sh.

CONFLICT_WAL_REPAIR_URL="https://github.com/bsv-blockchain/teranode/blob/v0.16.1/docs/topics/conflict-recovery.md#upgrade-and-repair"
CONFLICT_WAL_UPGRADE_URL="https://github.com/bsv-blockchain/teranode/releases/tag/v0.16.1#before-you-upgrade"

# Quickstart's UTXO store is upstream's utxostore.docker.m:
# aerospike://aerospike:3000/utxo-store?...&set=utxo. The WAL is the
# <set>_conflictwal set in that namespace.
CONFLICT_WAL_NAMESPACE="utxo-store"
CONFLICT_WAL_SET="utxo_conflictwal"

# conflict_wal_format <tag>
#   Prints how a Teranode build treats the conflict WAL, read from upstream
#   stores/utxo/aerospike/conflict_wal.go and BlockAssembler.go per tag:
#     none       no conflict WAL (v0.15.x and older)
#     legacy     writes intents without a recovery checklist (v0.16.0-beta-N,
#                v0.16.0, v0.16.1-beta-1..4, v0.16.1-beta-txmeta-N)
#     checklist  writes checklist intents and refuses legacy ones
#                (v0.16.1-beta-5 and later betas, v0.16.1, anything newer)
#     unknown    anything else: unset, a branch name, an unrecognised suffix
conflict_wal_format() {
    local tag="${1#v}" base suffix=""
    base="${tag%%-*}"
    [ "$base" != "$tag" ] && suffix="${tag#*-}"
    if ! [[ "$base" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
        echo unknown; return
    fi
    local major="${BASH_REMATCH[1]}" minor="${BASH_REMATCH[2]}" patch="${BASH_REMATCH[3]}"
    local beta=""
    if [[ "$suffix" =~ ^beta-([0-9]+)$ ]]; then
        beta="${BASH_REMATCH[1]}"
    fi

    if [ "$major" -eq 0 ] && [ "$minor" -lt 16 ]; then
        echo none
    elif [ "$major" -gt 0 ] || [ "$minor" -gt 16 ] || [ "$patch" -gt 1 ]; then
        echo checklist
    elif [ "$patch" -eq 0 ]; then
        if [ -z "$suffix" ] || [ -n "$beta" ]; then echo legacy; else echo unknown; fi
    elif [ -z "$suffix" ]; then
        echo checklist
    elif [ -n "$beta" ]; then
        if [ "$beta" -ge 5 ]; then echo checklist; else echo legacy; fi
    elif [[ "$suffix" =~ ^beta-txmeta-[0-9]+$ ]]; then
        echo legacy
    else
        echo unknown
    fi
}

# needs_conflict_wal_check <current> <target>
#   Succeeds when <current> may have left a legacy intent (legacy, or unknown:
#   fail closed) and <target> may refuse one (checklist, or unknown). Checking
#   costs one query; skipping can leave block assembly unable to start.
needs_conflict_wal_check() {
    case "$(conflict_wal_format "$1")" in
        legacy|unknown) ;;
        *) return 1 ;;
    esac
    case "$(conflict_wal_format "$2")" in
        checklist|unknown) return 0 ;;
    esac
    return 1
}

_container_running() {
    [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null || true)" = "true" ]
}

_wal_cannot_tell() {
    echo_error "Cannot verify the conflict WAL is empty: $1"
    shift
    local line
    for line in "$@"; do
        echo_error "  $line"
    done
    echo_error "v0.16.1-beta-5 and later refuse a conflict intent without a recovery checklist,"
    echo_error "and block assembly will not start. .env is unchanged. Fix the above and re-run, or check the WAL"
    echo_error "yourself (${CONFLICT_WAL_UPGRADE_URL})"
    echo_error "and set TERANODE_VERSION in .env by hand."
}

# check_conflict_wal
#   Expects .env sourced (utxostore, SETTINGS_CONTEXT). Prints what it found.
#   Returns 0 when the WAL is empty, 1 when it holds records, 2 when it cannot
#   tell. Only 0 should let the caller write .env.
check_conflict_wal() {
    if [ -n "${utxostore:-}" ]; then
        _wal_cannot_tell "utxostore is set in .env, so the node may not use quickstart's Aerospike set." \
            "This check only reads ${CONFLICT_WAL_NAMESPACE}/${CONFLICT_WAL_SET} on the aerospike container."
        return 2
    fi
    if [ "${SETTINGS_CONTEXT:-docker.m}" != "docker.m" ]; then
        _wal_cannot_tell "SETTINGS_CONTEXT=${SETTINGS_CONTEXT}, so the node may not use quickstart's Aerospike set." \
            "This check only reads ${CONFLICT_WAL_NAMESPACE}/${CONFLICT_WAL_SET} on the aerospike container."
        return 2
    fi
    if ! command -v docker >/dev/null 2>&1; then
        _wal_cannot_tell "docker is not on PATH."
        return 2
    fi
    if _container_running blockassembly; then
        _wal_cannot_tell "block assembly is running and can write an intent at any moment." \
            "Stop it first: docker stop blockassembly" \
            "(./start.sh starts it again after the update. Don't use ./stop.sh: it stops Aerospike too.)"
        return 2
    fi
    if ! _container_running aerospike; then
        _wal_cannot_tell "the aerospike container is not running." \
            "Start Aerospike on its own: docker compose up -d aerospike"
        return 2
    fi

    local out
    if ! out=$(docker exec aerospike asinfo -v "sets/${CONFLICT_WAL_NAMESPACE}/${CONFLICT_WAL_SET}" 2>&1); then
        _wal_cannot_tell "asinfo failed: ${out}"
        return 2
    fi
    out="${out//[[:space:]]/}"

    # A set that was never written doesn't exist: asinfo answers with nothing.
    if [ -z "$out" ]; then
        echo_success "Conflict WAL is empty (${CONFLICT_WAL_NAMESPACE}/${CONFLICT_WAL_SET} does not exist)."
        return 0
    fi
    if [[ "$out" =~ ^objects=([0-9]+)(:|\;|$) ]]; then
        local objects="${BASH_REMATCH[1]}"
        if [ "$objects" -eq 0 ]; then
            echo_success "Conflict WAL is empty (${CONFLICT_WAL_NAMESPACE}/${CONFLICT_WAL_SET}: objects=0)."
            return 0
        fi
        echo_error "The conflict WAL holds ${objects} record(s) (${CONFLICT_WAL_NAMESPACE}/${CONFLICT_WAL_SET})."
        echo_error "v0.16.1-beta-5 and later refuse a conflict intent without a recovery checklist, and block assembly will not start."
        echo_error "Keep block assembly stopped and repair it first: ${CONFLICT_WAL_REPAIR_URL}"
        echo_error ".env is unchanged."
        return 1
    fi

    # e.g. ns_type=unknown when the namespace doesn't exist.
    _wal_cannot_tell "unexpected asinfo answer: ${out}"
    return 2
}
