#!/bin/bash
# Guard for the move to Aerospike 8.1.2.0-5 (digest lists).
#
# 8.1.2.0-5 refuses its first start on data an older image wrote unless that
# data comes with a digest list exported on the old image; under
# `restart: unless-stopped` the refusal is a restart loop. check_aerospike_upgrade
# runs before every `docker compose up` that can start aerospike (start.sh,
# seed.sh) and refuses until the export is in place. It has no override flag.
#
# It reads the data and the lists, not the image history: ./stop.sh runs
# `compose down`, so after a stop no container records which image wrote the
# data. The server's own list (utxo-store.own-digests) on the aerospike-data
# volume is the sign that 8.1.2.0-5 has run on the data.
#
# Paths: keep in step with config/aerospike.conf and docs/UPDATING.md.

AEROSPIKE_DATA_DIR="/opt/aerospike/data"
AEROSPIKE_EXPORT_LIST="utxo-store.digests"       # exported on the old image
AEROSPIKE_OWN_LIST="utxo-store.own-digests"      # written by 8.1.2.0-5 itself
AEROSPIKE_DIGEST_LISTS_FROM="8.1.2.0-5"
AEROSPIKE_UPGRADE_DOC="docs/UPDATING.md, \"Upgrading Aerospike to 8.1.2.0-5\""

# Compare a ghcr.io/bsv-blockchain/aerospike-server image with 8.1.2.0-5.
# Prints "newer" (at or after it), "older", or "unknown" (another repository,
# an rc tag, no tag).
aerospike_image_vs_digest_lists() {
    local image="${1%%@*}" tag
    case "$image" in
        ghcr.io/bsv-blockchain/aerospike-server:*) tag="${image##*:}" ;;
        *) echo unknown; return 0 ;;
    esac
    if ! [[ "$tag" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)-([0-9]+)$ ]]; then
        echo unknown; return 0
    fi
    local -a have=("${BASH_REMATCH[@]:1}") want=(8 1 2 0 5)
    local i
    for i in 0 1 2 3 4; do
        if [ "$((10#${have[$i]}))" -gt "${want[$i]}" ]; then echo newer; return 0; fi
        if [ "$((10#${have[$i]}))" -lt "${want[$i]}" ]; then echo older; return 0; fi
    done
    echo newer
}

# True when the conf sets live-digest-file to the export path (uncommented).
aerospike_conf_sets_export() {
    grep -Eq "^[[:space:]]*live-digest-file[[:space:]]+${AEROSPIKE_DATA_DIR}/${AEROSPIKE_EXPORT_LIST}[[:space:]]*(#.*)?$" "$1"
}

# Storage lines of the conf (uncommented): "file <path>" for each data file,
# "device -" for each raw device line (with or without a shadow device). A
# `file <path> {` logging stanza is not storage.
aerospike_conf_storage() {
    sed -nE \
        -e 's/^[[:space:]]*device[[:space:]].*$/device -/p' \
        -e 's/^[[:space:]]*file[[:space:]]+([^[:space:]{#]+)[^{]*$/file \1/p' "$1"
}

_aerospike_upgrade_steps() {
    echo_info "Steps (${AEROSPIKE_UPGRADE_DOC}):"
    echo_info "  1. With Aerospike still on the old image, stop every Teranode service (not ./stop.sh, which stops Aerospike too)."
    echo_info "  2. Wait at least 7 minutes, then export the digest list on the old image into"
    echo_info "     ${AEROSPIKE_DATA_DIR}/${AEROSPIKE_EXPORT_LIST} on the aerospike-data volume, mode 600."
    # TODO(export tool): name where operators get the export tool once it is
    # packaged; it is not in the aerospike-server image.
    echo_info "  3. docker compose stop -t 300 aerospike"
    echo_info "  4. Uncomment 'live-digest-file ${AEROSPIKE_DATA_DIR}/${AEROSPIKE_EXPORT_LIST}' in config/aerospike.conf."
    echo_info "  5. ./start.sh"
    echo_info "Or start from empty data: ./clean.sh --data-only, then ./seed.sh or a full sync."
}

# check_aerospike_upgrade <repo_root>
# Returns 0 when `docker compose up` may start aerospike, 1 (after printing
# why and what to do) when it must not.
check_aerospike_upgrade() {
    local root="$1" conf target running current listing rc
    conf="${root}/config/aerospike.conf"

    if ! command -v docker >/dev/null 2>&1; then
        echo_error "docker is not on PATH: can't check the Aerospike data before starting it."
        return 1
    fi

    target="$(cd "$root" && docker compose config --images aerospike 2>/dev/null | head -1)"
    if [ -z "$target" ]; then
        echo_error "Can't read the aerospike image from the compose files (docker compose config failed)."
        return 1
    fi
    # Only a pin known to be older than 8.1.2.0-5 skips the check. An image
    # this can't place (a mirror, another tag form) is checked.
    [ "$(aerospike_image_vs_digest_lists "$target")" = older ] && return 0

    running="$(docker inspect -f '{{.State.Running}}' aerospike 2>/dev/null || true)"
    current="$(docker inspect -f '{{.Config.Image}}' aerospike 2>/dev/null || true)"

    if [ "$running" = "true" ]; then
        # Fast path: Aerospike is up and has written its own list, so it runs
        # an image with digest lists on data it has started on.
        if docker exec aerospike test -f "${AEROSPIKE_DATA_DIR}/${AEROSPIKE_OWN_LIST}" >/dev/null 2>&1; then
            if aerospike_conf_sets_export "$conf" && \
                ! docker exec aerospike test -f "${AEROSPIKE_DATA_DIR}/${AEROSPIKE_EXPORT_LIST}" >/dev/null 2>&1; then
                echo_error "config/aerospike.conf sets live-digest-file, but ${AEROSPIKE_DATA_DIR}/${AEROSPIKE_EXPORT_LIST} is not on the aerospike-data volume."
                echo_error "Aerospike's next start would refuse. Comment the line out again, then ./start.sh."
                return 1
            fi
            return 0
        fi
        if [ "$(aerospike_image_vs_digest_lists "$current")" != newer ]; then
            echo_error "Aerospike is running ${current:-an older image}. ./start.sh would replace it with ${target},"
            echo_error "which refuses to start on this data without a digest list exported on the old image."
            if aerospike_conf_sets_export "$conf"; then
                echo_info "If the export is done: docker compose stop -t 300 aerospike, then ./start.sh."
            else
                _aerospike_upgrade_steps
            fi
            return 1
        fi
        # A digest-list image without its own list yet (just started, or
        # restarting after a refusal): decide from the volume.
    fi

    # Read the volume through a one-off container (target image, same
    # mounts). It creates the volume if it doesn't exist yet, as `compose up`
    # would. It lists the data directory, then echoes each storage file of the
    # conf that exists.
    local -a files=()
    local raw=0 kind path
    while read -r kind path; do
        case "$kind" in
            file)   files+=("$path") ;;
            device) raw=1 ;;
        esac
    done < <(aerospike_conf_storage "$conf")

    # The probe runs the target image. Pull it in the open first: a silent
    # pull inside the probe looks like a hang, and its failure like an
    # unreadable volume.
    if ! docker image inspect "$target" >/dev/null 2>&1; then
        echo_info "Pulling ${target} ..."
        if ! (cd "$root" && docker compose pull aerospike); then
            echo_error "Couldn't pull ${target}. Not starting Aerospike."
            return 1
        fi
    fi

    rc=0
    listing="$(cd "$root" && docker compose run --rm --no-deps -T --entrypoint sh aerospike -c \
        'cd "$1" || exit 1; shift
         for f in * .[!.]*; do [ -e "$f" ] && stat -c "%a|%F|%n" "$f"; done
         for p in "$@"; do [ -e "$p" ] && echo "data|data|$p"; done
         exit 0' \
        sh "$AEROSPIKE_DATA_DIR" ${files[@]+"${files[@]}"} 2>/dev/null)" || rc=$?
    if [ "$rc" -ne 0 ]; then
        echo_error "Can't read the aerospike-data volume (docker compose run aerospike exited ${rc})."
        echo_error "Not starting Aerospike ${target} without knowing whether the data needs a digest list."
        return 1
    fi

    local has_data=0 has_own=0 export_mode="" mode type name
    while IFS='|' read -r mode type name; do
        [ -z "$name" ] && continue
        if [ "$mode" = data ]; then has_data=1; continue; fi
        case "$name" in
            "$AEROSPIKE_OWN_LIST") has_own=1 ;;
            "$AEROSPIKE_EXPORT_LIST")
                if [ "$type" = "regular file" ]; then export_mode="$mode"; else export_mode="not-a-file"; fi ;;
        esac
    done <<< "$listing"

    if aerospike_conf_sets_export "$conf"; then
        if [ "$has_data" -eq 0 ] && [ "$raw" -eq 0 ]; then
            echo_error "config/aerospike.conf sets live-digest-file, but there is no Aerospike data yet."
            echo_error "Aerospike refuses to start on fresh data with it set. Comment the line out again, then ./start.sh."
            return 1
        fi
        if [ -z "$export_mode" ]; then
            echo_error "config/aerospike.conf sets live-digest-file, but ${AEROSPIKE_DATA_DIR}/${AEROSPIKE_EXPORT_LIST} is not on the aerospike-data volume."
            _aerospike_upgrade_steps
            return 1
        fi
    fi

    if [ -n "$export_mode" ]; then
        if [ "$export_mode" = "not-a-file" ]; then
            echo_error "${AEROSPIKE_DATA_DIR}/${AEROSPIKE_EXPORT_LIST} is not a regular file. Aerospike refuses a symlink or anything else."
            return 1
        fi
        # Aerospike refuses a list that group or others can write.
        if [ $(( 8#${export_mode} & 8#022 )) -ne 0 ]; then
            echo_error "${AEROSPIKE_DATA_DIR}/${AEROSPIKE_EXPORT_LIST} has mode ${export_mode}; Aerospike refuses a list that group or others can write."
            echo_info "Fix: copy it in again with mode 600 (chmod 600 before docker cp)."
            return 1
        fi
    fi

    # Data 8.1.2.0-5 has already run on (it wrote its own list).
    [ "$has_own" -eq 1 ] && return 0
    # The upgrade: the export and the conf line are in place.
    if [ -n "$export_mode" ] && aerospike_conf_sets_export "$conf"; then
        echo_info "Aerospike upgrade to ${target}: starting with the exported digest list ${AEROSPIKE_DATA_DIR}/${AEROSPIKE_EXPORT_LIST}."
        return 0
    fi

    if [ "$raw" -eq 1 ]; then
        # The one-off container can't tell whether raw devices hold data.
        echo_error "config/aerospike.conf stores the namespace on raw devices, and ${AEROSPIKE_DATA_DIR}/${AEROSPIKE_OWN_LIST} isn't there yet."
        echo_error "This check can't tell whether the devices hold data from an Aerospike image older than ${AEROSPIKE_DIGEST_LISTS_FROM}."
        echo_info "If they do, upgrade as below. If they are fresh (new install, or wiped), start Aerospike once"
        echo_info "with 'docker compose up -d aerospike' so it writes its own list, then ./start.sh."
        _aerospike_upgrade_steps
        return 1
    fi

    # Fresh data.
    [ "$has_data" -eq 0 ] && return 0

    echo_error "The aerospike-data volume holds data from an Aerospike image older than ${AEROSPIKE_DIGEST_LISTS_FROM}."
    echo_error "${target} refuses to start on it without a digest list exported on the old image."
    if [ -n "$export_mode" ]; then
        echo_info "The export is in place. Uncomment 'live-digest-file ${AEROSPIKE_DATA_DIR}/${AEROSPIKE_EXPORT_LIST}' in config/aerospike.conf, then ./start.sh."
    else
        _aerospike_upgrade_steps
    fi
    return 1
}
