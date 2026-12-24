#!/usr/bin/env bash
# =============================================================================
# Runs the whole foundation against a throwaway Postgres database.
#
#   ./supabase/tests/run.sh
#
# Needs a local Postgres with peer auth for the `postgres` user (the default on
# a Debian/Ubuntu install). Override the database name with CHIPIN_TEST_DB.
#
# The RLS suite deliberately triggers permission errors to prove they happen;
# their stderr is captured and only shown if the suite fails.
# =============================================================================
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MIGRATIONS="$HERE/../migrations"
DB="${CHIPIN_TEST_DB:-chipin_test}"

run_pg() { su postgres -c "psql -v ON_ERROR_STOP=1 -q -X -d $DB -f $1"; }

echo "==> recreating database $DB"
su postgres -c "psql -q -X -d postgres -c \"drop database if exists $DB\"" >/dev/null
su postgres -c "psql -q -X -d postgres -c \"create database $DB\"" >/dev/null

echo "==> auth stub (local test only)"
run_pg "$HERE/000_auth_stub.sql" 2>/dev/null

echo "==> migrations"
for f in "$MIGRATIONS"/*.sql; do
  echo "    $(basename "$f")"
  # a migration that fails must stop the run. `| grep ... || true` used to
  # swallow the error, so a broken migration looked like a quiet pass and the
  # suites below ran against a half-built schema.
  if ! out=$(run_pg "$f" 2>&1); then
    printf '%s\n' "$out" | grep -vE "NOTICE:" | sed 's/^/    /'
    echo "==> migration failed: $(basename "$f")" >&2
    exit 1
  fi
  printf '%s\n' "$out" | grep -vE "NOTICE:" | sed 's/^/    /' || true
done

echo "==> fixtures"
run_pg "$HERE/100_fixtures.sql" 2>/dev/null

failed=0
# ls -v, not a glob: a glob sorts lexicographically, so 1000_ would run before
# 200_. The numeric prefix is an order, so it has to sort as a number.
while IFS= read -r f; do
  case "$(basename "$f")" in 000_*|100_*) continue ;; esac
  printf '==> %s ... ' "$(basename "$f")"
  if run_pg "$f" >/tmp/chipin_test_out.log 2>/tmp/chipin_test_err.log; then
    echo "pass"
  else
    echo "FAIL"
    grep -vE "NOTICE:" /tmp/chipin_test_out.log /tmp/chipin_test_err.log || true
    failed=1
  fi
done < <(ls -v "$HERE"/[0-9]*.sql)

if [ "$failed" -ne 0 ]; then
  echo "==> FAILED"
  exit 1
fi

echo "==> all suites passed"
