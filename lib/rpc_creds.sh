#!/bin/bash
# RPC credentials backfill.
#
# Teranode has no default RPC credentials: with rpc_user/rpc_pass unset,
# JSON-RPC rejects every request and Asset admin routes and dashboard login
# answer 401. setup.sh always writes both, but an .env copied by hand from
# .env.example leaves them blank.
#
# ensure_rpc_credentials <env_file>
#   Fills rpc_user (teranode, as setup.sh does) and rpc_pass (gen_secret) when
#   the value .env loads (the last assignment, see lib/env_value.sh) is missing
#   or blank, each on its own. Never replaces a value that is in effect. Never
#   prints the password. Returns non-zero when a value cannot be generated or
#   written, so the caller decides whether that is fatal.
#   Sourced by start.sh.

# shellcheck source=lib/env_value.sh
source "$(dirname "${BASH_SOURCE[0]}")/env_value.sh"
# shellcheck source=lib/secret.sh
source "$(dirname "${BASH_SOURCE[0]}")/secret.sh"

ensure_rpc_credentials() {
    local env_file="$1"
    local lib_dir
    lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

    if [ -z "$(env_value "$env_file" rpc_user)" ]; then
        "${lib_dir}/env_writer.sh" "$env_file" rpc_user teranode || return 1
        [ "$(env_value "$env_file" rpc_user)" = teranode ] || return 1
        echo "Set rpc_user=teranode in ${env_file} (was blank)."
    fi

    if [ -z "$(env_value "$env_file" rpc_pass)" ]; then
        local pass
        pass=$(gen_secret 16)
        if [ -z "$pass" ]; then
            echo "Could not generate rpc_pass (neither openssl nor xxd worked)." >&2
            return 1
        fi
        "${lib_dir}/env_writer.sh" "$env_file" rpc_pass "$pass" || return 1
        [ "$(env_value "$env_file" rpc_pass)" = "$pass" ] || return 1
        echo "Generated rpc_pass in ${env_file} (was blank)."
    fi
}
