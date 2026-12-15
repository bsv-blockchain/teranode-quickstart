#!/bin/bash
# Idempotent KEY=VALUE upsert for .env files.
# Usage: env_writer.sh <file> <KEY> <VALUE>
# - If KEY is assigned, rewrites every assignment, `export KEY=` and indented
#   lines included (keeping that prefix), so the value bash `source` and
#   compose env_file load (the last one) is VALUE. lib/env_value.sh reads it.
# - Otherwise appends KEY=VALUE.
# - Preserves comments and ordering.
# Safe for repeated calls from update.sh / setup.sh.

set -eo pipefail

FILE="$1"
KEY="$2"
VALUE="$3"

if [ -z "$FILE" ] || [ -z "$KEY" ]; then
    echo "usage: env_writer.sh <file> <KEY> <VALUE>" >&2
    exit 2
fi

touch "$FILE"

# Escape what is special in the sed replacement below: \, & and the | delimiter.
escaped_value=$(printf '%s' "$VALUE" | sed -e 's/[\\|&]/\\&/g')
KEY_LINE="^([[:space:]]*(export[[:space:]]+)?)${KEY}="

if grep -qE "$KEY_LINE" "$FILE"; then
    if [[ "$OSTYPE" == "darwin"* ]]; then
        sed -i '' -E "s|${KEY_LINE}.*|\1${KEY}=${escaped_value}|" "$FILE"
    else
        sed -i -E "s|${KEY_LINE}.*|\1${KEY}=${escaped_value}|" "$FILE"
    fi
else
    # A file without a trailing newline would glue KEY=VALUE onto its last line.
    if [ -s "$FILE" ] && [ -n "$(tail -c 1 "$FILE")" ]; then
        echo >> "$FILE"
    fi
    echo "${KEY}=${VALUE}" >> "$FILE"
fi
