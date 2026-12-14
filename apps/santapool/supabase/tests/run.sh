#!/usr/bin/env bash
# Validates schema.sql on a throwaway database of a local Postgres 15+ (superuser connection,
# configured through the usual PG* variables, e.g. PGHOST=localhost PGUSER=postgres).
set -euo pipefail

cd "$(dirname "$0")"
DB="${SANTAPOOL_TEST_DB:-santapool_test}"

psql -X -q -v ON_ERROR_STOP=1 -d postgres \
  -c "drop database if exists ${DB}" \
  -c "create database ${DB}"

run() { psql -X -q -v ON_ERROR_STOP=1 -d "$DB" "$@"; }

run -f supabase_stub.sql
run -f ../schema.sql
# Second pass: the schema must be re-runnable on an existing database.
run -f ../schema.sql
run -f privacy_tests.sql

echo "SantaPool schema tests passed."
