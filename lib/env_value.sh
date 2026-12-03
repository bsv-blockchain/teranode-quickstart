#!/bin/bash
# env_value <env_file> <key>
#   Prints the value <key> takes when the file is loaded. start.sh's `source
#   .env` and compose's env_file both keep the last assignment, so this reads
#   the last line of the form [whitespace][export ]KEY=VALUE. Drops surrounding
#   quotes, an unquoted " #comment", a trailing CR and surrounding whitespace.
#   Prints nothing when the key is absent or blank.
#   Sourced by setup.sh, lib/admin_key.sh, lib/rpc_creds.sh and lib/mem_limits.sh.
#
# env_has <env_file> <key>
#   Succeeds when <key> is assigned at all, blank included, on the same lines
#   env_value reads and env_writer.sh rewrites.

ENV_KEY_LINE_PREFIX='^[[:space:]]*(export[[:space:]]+)?'

env_has() {
    grep -qE "${ENV_KEY_LINE_PREFIX}$2=" "$1" 2>/dev/null
}

env_value() {
    local line raw v
    line=$(grep -E "${ENV_KEY_LINE_PREFIX}$2=" "$1" 2>/dev/null | tail -1 || true)
    [ -n "$line" ] || return 0
    raw="${line#*=}"
    raw="${raw%$'\r'}"
    v="${raw#"${raw%%[![:space:]]*}"}"
    case "$v" in
        \"*) v="${v#\"}"; v="${v%%\"*}" ;;
        \'*) v="${v#\'}"; v="${v%%\'*}" ;;
        *)   v="${raw%%[[:space:]]#*}" ;;
    esac
    v="${v#"${v%%[![:space:]]*}"}"
    v="${v%"${v##*[![:space:]]}"}"
    printf '%s' "$v"
}
