#!/bin/bash
# Random hex secret for generated credentials (RPC password, Postgres password,
# client name suffix, gRPC admin key). Sourced by setup.sh, lib/rpc_creds.sh and
# lib/admin_key.sh.
#
# gen_secret [bytes]
#   Prints <bytes> random bytes as hex (default 16, so 32 hex characters).

gen_secret() {
    local bytes="${1:-16}"
    openssl rand -hex "$bytes" 2>/dev/null || head -c "$bytes" /dev/urandom | xxd -p | tr -d '\n'
}
