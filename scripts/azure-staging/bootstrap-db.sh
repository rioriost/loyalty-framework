#!/bin/sh
set -eu

: "${PGHOST:?Set the staging cluster writer host}"
: "${PGUSER:?Set the staging cluster admin login}"
: "${PGPASSWORD:?Set the staging cluster admin password}"
: "${PG_APP_PASSWORD:?Set a unique staging API database password}"
: "${PG_OUTBOX_PASSWORD:?Set a unique staging relay database password}"
: "${PG_VERIFY_PASSWORD:?Set a unique staging verifier database password}"

export PGDATABASE=postgres
export PGSSLMODE="${PGSSLMODE:-verify-full}"
export PGSSLROOTCERT="${PGSSLROOTCERT:-system}"

for password in "$PG_APP_PASSWORD" "$PG_OUTBOX_PASSWORD" "$PG_VERIFY_PASSWORD"; do
    case "$password" in
        *[!0-9a-f]*)
            echo "Staging database passwords must use lowercase hexadecimal." >&2
            exit 1
            ;;
    esac
    if [ "${#password}" -lt 32 ]; then
        echo "Staging database passwords must contain at least 32 hexadecimal characters." >&2
        exit 1
    fi
done
if [ "$PG_APP_PASSWORD" = "$PG_OUTBOX_PASSWORD" ] ||
    [ "$PG_APP_PASSWORD" = "$PG_VERIFY_PASSWORD" ] ||
    [ "$PG_OUTBOX_PASSWORD" = "$PG_VERIFY_PASSWORD" ]; then
    echo "Staging database passwords must be distinct." >&2
    exit 1
fi
if [ -n "${LOAD_FIXTURE_ID:-}" ]; then
    : "${TENANT_ID:?Set the synthetic stamp tenant when seeding a fixture}"
    case "$LOAD_FIXTURE_ID" in
        *[!A-Za-z0-9_-]*)
            echo "Staging fixture ID must use letters, digits, underscores or hyphens." >&2
            exit 1
            ;;
    esac
    if [ "${#LOAD_FIXTURE_ID}" -gt 40 ]; then
        echo "Staging fixture ID must contain no more than 40 characters." >&2
        exit 1
    fi
fi

dir=$(CDPATH='' cd -P "$(dirname "$0")" && pwd)
psql -X -w -v ON_ERROR_STOP=1 -f "$dir/bootstrap.sql"

if [ -n "${LOAD_FIXTURE_ID:-}" ]; then
    psql -X -w -v ON_ERROR_STOP=1 -v tenant_id="$TENANT_ID" \
        -v fixture_id="$LOAD_FIXTURE_ID" -c '\connect loyalty_stage' \
        -f "$dir/../../tests/load/seed_staging_fixture.sql"
fi

set_password() {
    # psql hashes the password before issuing ALTER ROLE; never put the password in SQL or argv.
    printf '%s\n%s\n' "$2" "$2" |
        PGOPTIONS='-c password_encryption=scram-sha-256' \
        psql -X -w -v ON_ERROR_STOP=1 -c "\\password $1"
}

set_password loyalty_stage_api "$PG_APP_PASSWORD"
set_password loyalty_stage_relay "$PG_OUTBOX_PASSWORD"
set_password loyalty_stage_verify "$PG_VERIFY_PASSWORD"
echo "Staging ledger database ready."
