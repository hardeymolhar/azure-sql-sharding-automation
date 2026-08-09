#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# terraform_flat — Phase 1 shard bootstrap
# -----------------------------------------------------------------------------
# Creates the Shard Map Manager catalog inside the SMM database and registers the
# five shard databases with it, by running the RangeShardingDemo .NET program.
#
# WHAT CHANGED AND WHY
#
# This replaces an inline block in cleanup.sh that exported five variables and
# then ran nothing. Two problems with that block:
#
#   1. It required the operator to `export SQL_PASSWORD=...` by hand, because
#      RangeShardingDemo read the password from the environment. That puts the SQL
#      admin password in shell history, in the environment of every child
#      process, and in `ps -e` output. RangeShardingDemo now reads it from Key Vault
#      (secret `sql-admin-password`, created by security.tf:131-137) using the
#      operator's own Azure identity, so SQL_PASSWORD no longer exists anywhere.
#
#   2. It resolved resources with `az ... --query '[0]'` and hardcoded
#      'demo-db-smm'. `[0]` silently picks an arbitrary resource the moment the
#      resource group holds two SQL servers or two vaults, and the hardcoded
#      database name duplicated database.tf:151. Every value now comes from
#      `terraform output`, which is the same state that created the resources.
#
# PREREQUISITES
#   * `terraform apply` has completed in this directory (outputs must exist)
#   * `az login` as the SAME identity that ran the apply — security.tf:65-83
#     grants that identity Get/List on secrets, and the vault is access-policy
#     based rather than RBAC (security.tf:40), so no role assignment substitutes
#   * your current public IP is in the vault's ip_rules — security.tf:49-53 sets
#     default_action = "Deny" with the IP captured at apply time
#
# Safe to re-run: every step in RangeShardingDemo is TryGet-then-Create.
#
#   ./db_sharding.sh
# =============================================================================

# Resolve script directory, matching cleanup.sh:30-32. `terraform output` must run
# against this directory's state regardless of where the caller invoked us from.
SHARD_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"

cd "$SHARD_DIR"

# -----------------------------------------------------------------------------
# Configuration, sourced from Terraform state
# -----------------------------------------------------------------------------
# Assigned and exported on separate lines deliberately. `export VAR="$(cmd)"` is
# a single statement whose exit status is export's, not cmd's, so a failed
# `terraform output` would be swallowed even under `set -e` (ShellCheck SC2155).
# Splitting them means a missing output aborts the script here rather than
# surfacing later as a confusing connection error.

SQL_LOGIN="$(terraform output -raw admin_username)"
export SQL_LOGIN

SQL_SERVER="$(terraform output -raw sql_server_fqdn)"
export SQL_SERVER

KEY_VAULT_URL="$(terraform output -raw key_vault_uri)"
export KEY_VAULT_URL

# Name of the Key Vault secret holding the SQL admin password. Must match
# azurerm_key_vault_secret.sql_admin_password.name (security.tf:132). RangeShardingDemo
# defaults to this same value, so it is passed explicitly only to keep the two
# sides visibly in agreement.
export SQL_PASSWORD_SECRET_NAME='sql-admin-password'

# `shard_map_manager_name` is null whenever local.sharding_enabled is false
# (locals.tf:19 — it requires both enable_phase5_sql and enable_sharding). With
# -raw that surfaces as an error or an empty string, so check before proceeding:
# a clear "sharding is disabled" message beats a login failure against a database
# that was never created.
if ! SQL_SMM_DATABASE="$(terraform output -raw shard_map_manager_name 2>/dev/null)" \
  || [ -z "$SQL_SMM_DATABASE" ] || [ "$SQL_SMM_DATABASE" = "null" ]; then
  echo -e "\033[33mSharding is not enabled — no shard map manager database exists.\033[0m"
  echo "Set enable_phase5_sql and enable_sharding in terraform.tfvars, then re-apply."
  exit 0
fi
export SQL_SMM_DATABASE

echo -e "\033[33mBootstrapping the Shard Map Manager...\033[0m"
echo "  server:   $SQL_SERVER"
echo "  catalog:  $SQL_SMM_DATABASE"
echo "  login:    $SQL_LOGIN"
echo "  vault:    $KEY_VAULT_URL"
echo "  secret:   $SQL_PASSWORD_SECRET_NAME (fetched by the app, never exported)"
echo

dotnet run --project ./RangeShardingDemo/RangeShardingDemo.csproj
