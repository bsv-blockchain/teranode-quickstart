#!/bin/bash
# Shared gRPC admin API key for every Teranode service.
#
# Teranode's Blockchain service refuses to start without grpc_admin_api_key,
# and every other service (and teranode-cli via docker exec) needs the same
# value to call it. env_file: .env passes it to all Teranode containers.
#
# ensure_admin_api_key <env_file>
#   Generates a random key when the grpc_admin_api_key that .env loads (the
#   last assignment, see lib/env_value.sh) is missing or blank.
#   Never replaces a key that is in effect, so an operator-chosen key or one
#   written by an earlier run survives. Returns non-zero when the key
#   cannot be written, so each caller decides whether that is fatal.
#   Sourced by setup.sh and start.sh.

# shellcheck source=lib/env_value.sh
source "$(dirname "${BASH_SOURCE[0]}")/env_value.sh"
# shellcheck source=lib/secret.sh
source "$(dirname "${BASH_SOURCE[0]}")/secret.sh"

ensure_admin_api_key() {
    local env_file="$1"
    if [ -n "$(env_value "$env_file" grpc_admin_api_key)" ]; then
        return 0
    fi

    local lib_dir key
    lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    key=$(gen_secret 32)
    [ -n "$key" ] || return 1
    "${lib_dir}/env_writer.sh" "$env_file" grpc_admin_api_key "$key" || return 1
    [ "$(env_value "$env_file" grpc_admin_api_key)" = "$key" ] || return 1
    echo "Generated grpc_admin_api_key in ${env_file}."
}
