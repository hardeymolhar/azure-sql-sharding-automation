#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# terraform_flat — Phase 2 shard schema deploy
# -----------------------------------------------------------------------------
# Runs schema/shard-tables.sql against every shard database registered by
# db_sharding.sh (Phase 1). The DDL itself is idempotent (every CREATE/ALTER
# guarded by IF OBJECT_ID(...) IS NULL / IndexProperty(...) IS NULL), so this
# script only has to get that one file onto every shard -- it adds no
# idempotency of its own beyond being safe to re-run.
#
# WHY sqlcmd + an Entra access token, not the RangeShardingDemo .NET app
#
# RangeShardingDemo's SqlConnection is built and owned internally by the Elastic
# Database Client Library (see docs/database-sharding.md Decision 4) -- there
# is no seam to run arbitrary DDL through it, and it talks SQL auth to ONE
# database (the catalog), not to FIVE (the shards). sqlcmd -i understands GO
# batch separators natively, which SqlClient does not, and accepts an Entra
# access token directly (-G -P <token file>), so this script needs nothing
# RangeShardingDemo needed: no Key Vault, no SQL password. It reuses the exact
# token-acquisition pattern already proven in
# scripts/shell/test-env/identity.sh. Full reasoning: docs/database-sharding.md
# Decision 5.
#
# PREREQUISITES
#   * `terraform apply` has completed in this directory with sharding enabled
#     (outputs `sql_server_fqdn` and `shard_database_names` must exist)
#   * `az login` as the identity configured as the SQL server's Entra admin
#     (`entra_admin_login` / database.tf's azuread_administrator block) --
#     that is what grants the token DDL rights on every database on the
#     server, shards included. A non-empty `entra_admin_login` in
#     terraform.tfvars is required; it is empty by default.
#   * `jq` and `sqlcmd` on PATH (mssql-tools18 preferred if present -- see
#     scripts/shell/test-env/identity.sh, this repo's only other sqlcmd
#     caller)
#
# Safe to re-run: every statement in schema/shard-tables.sql is guarded, and a
# fresh Entra token is fetched once per run and reused across all shards.
#
#   ./deploy_shard_schema.sh
# =============================================================================

# Resolve script directory, matching db_sharding.sh. `terraform output` must
# run against this directory's state regardless of where the caller invoked
# us from.
SHARD_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"

echo -e "\033[36m[1/7] Preparing Phase 2 shard schema deployment...\033[0m"
echo "  script directory: $SHARD_DIR"

cd "$SHARD_DIR"

SCHEMA_FILE="$SHARD_DIR/schema/shard-tables.sql"

echo -e "\033[36m[2/7] Checking required local files and tools...\033[0m"

if [ ! -f "$SCHEMA_FILE" ]; then
  echo -e "\033[31mSchema file not found: $SCHEMA_FILE\033[0m" >&2
  exit 1
fi
echo "  found schema file: $SCHEMA_FILE"

if ! command -v jq >/dev/null 2>&1; then
  echo -e "\033[31mjq is required (parses the shard_database_names output) but was not found on PATH.\033[0m" >&2
  exit 1
fi
echo "  found jq: $(command -v jq)"

# -----------------------------------------------------------------------------
# Configuration, sourced from Terraform state
# -----------------------------------------------------------------------------
# Assigned on its own line, not combined with `export`/`local`, so a failed
# `terraform output` aborts here under `set -e` instead of surfacing later as a
# confusing connection error (ShellCheck SC2155 -- see db_sharding.sh).

echo -e "\033[36m[3/7] Reading Terraform outputs...\033[0m"

SQL_SERVER="$(terraform output -raw sql_server_fqdn)"
echo "  SQL server: $SQL_SERVER"

# shard_database_names is `[]`, not null, when sharding is disabled -- unlike
# db_sharding.sh's shard_map_manager_name, `-json` never errors here, so the
# "is this enabled" check has to look at the array's length, not at whether
# the command succeeded.
SHARD_DB_JSON="$(terraform output -json shard_database_names)"
SHARD_COUNT="$(jq 'length' <<<"$SHARD_DB_JSON")"
echo "  shard database count: $SHARD_COUNT"

if [ "$SHARD_COUNT" -eq 0 ]; then
  echo -e "\033[33mSharding is not enabled — no shard databases exist.\033[0m"
  echo "Set enable_phase5_sql and enable_sharding in terraform.tfvars, then re-apply."
  exit 0
fi

# -----------------------------------------------------------------------------
# sqlcmd binary resolution -- identical to identity.sh. mssql-tools18 is
# preferred because it's the only sqlcmd ansible/playbooks/*.yml ever installs
# on a target this project builds; a modern Go-based sqlcmd some machines have
# on PATH instead is unconfirmed to behave the same way for `-G -P <file>`.
# -----------------------------------------------------------------------------
if [[ -x "/opt/homebrew/opt/mssql-tools18/bin/sqlcmd" ]]; then
  SQLCMD_BIN="/opt/homebrew/opt/mssql-tools18/bin/sqlcmd"
else
  SQLCMD_BIN="sqlcmd"
fi
echo -e "\033[36m[4/7] Selecting sqlcmd binary...\033[0m"
echo "  sqlcmd: $SQLCMD_BIN"

# -----------------------------------------------------------------------------
# One Entra access token for the whole run. Azure AD tokens for
# https://database.windows.net/ are scoped to the resource and tenant, not to
# an individual database, so the same token authenticates against every shard
# -- fetching it once keeps this script to a single `az` CLI call regardless
# of shard count.
# -----------------------------------------------------------------------------
ACCESS_TOKEN_FILE="$(mktemp)"
trap 'rm -f "$ACCESS_TOKEN_FILE"' EXIT

echo -e "\033[36m[5/7] Requesting Azure SQL access token...\033[0m"
az account get-access-token \
  --resource https://database.windows.net/ \
  --query accessToken \
  -o tsv \
  | tr -d '\n' \
  | iconv -f UTF-8 -t UTF-16LE > "$ACCESS_TOKEN_FILE"
echo "  token written to temporary file"

echo -e "\033[36m[6/7] Deploying shard schema...\033[0m"
echo "  server: $SQL_SERVER"
echo "  schema: $SCHEMA_FILE"
echo

# Sorted for deterministic, readable output -- azurerm_mssql_database.shards
# uses for_each over a toset(), so the JSON array's own order is not
# guaranteed. Iterated with `while read` over a process substitution, not
# `jq ... | while read`, so FAILED_SHARDS below is set in THIS shell rather
# than a subshell the pipe would otherwise create -- a piped while loop's
# variables don't survive past its `done`.
FAILED_SHARDS=()
while IFS= read -r db; do
  echo -e "\033[33m[*] Starting schema deploy for $db...\033[0m"

  # Connect to each shard database and execute the shared schema script.
  # sqlcmd's -i option runs the DDL file, including GO batch separators,
  # so every shard ends up with an identical schema.

  if "$SQLCMD_BIN" -S "$SQL_SERVER" -d "$db" -N -C -G -P "$ACCESS_TOKEN_FILE" -b -i "$SCHEMA_FILE"; then
    echo -e "\033[32m    completed schema deploy for $db\033[0m"
  else
    echo -e "\033[31m    failed schema deploy for $db\033[0m" >&2
    FAILED_SHARDS+=("$db")
  fi
  echo
done < <(jq -r 'sort[]' <<<"$SHARD_DB_JSON")

if [ "${#FAILED_SHARDS[@]}" -gt 0 ]; then
  echo -e "\033[31mSchema deployment failed on: ${FAILED_SHARDS[*]}\033[0m" >&2
  exit 1
fi

echo -e "\033[36m[7/7] Verifying deployment result...\033[0m"

# Query Store read-back: the deploy above *asked* for READ_WRITE; this asks
# each shard what it actually got. sys.database_query_store_options reports
# the live state, so a shard where the ALTER silently didn't stick (or was
# forced read-only) fails the run here instead of being discovered later.
QS_FAILED=()
while IFS= read -r db; do
  QS_STATE="$("$SQLCMD_BIN" -S "$SQL_SERVER" -d "$db" -N -C -G -P "$ACCESS_TOKEN_FILE" -b -h -1 -W \
    -Q "SET NOCOUNT ON; SELECT actual_state_desc + ' ' + CAST(max_storage_size_mb AS varchar(10)) FROM sys.database_query_store_options;")" \
    || QS_STATE="(query failed)"
  if [[ "$QS_STATE" == READ_WRITE* ]]; then
    echo -e "\033[32m    $db: Query Store ${QS_STATE% *}, max ${QS_STATE#* } MB\033[0m"
  else
    echo -e "\033[31m    $db: Query Store state '$QS_STATE' (expected READ_WRITE)\033[0m" >&2
    QS_FAILED+=("$db")
  fi
done < <(jq -r 'sort[]' <<<"$SHARD_DB_JSON")

if [ "${#QS_FAILED[@]}" -gt 0 ]; then
  echo -e "\033[31mQuery Store verification failed on: ${QS_FAILED[*]}\033[0m" >&2
  exit 1
fi

echo -e "\033[32mSchema deployed to every shard; Query Store READ_WRITE on every shard.\033[0m"
