#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# CREATE THE AZURE BLOB CREDENTIALS ON BOTH WINDOWS SQL SERVER NODES
# -----------------------------------------------------------------------------
# Creates three SQL Server credentials -- one per storage container -- and stops
# there. No RESTORE, no FILELISTONLY, no MOVE, no database is read or written.
# If you want the WideWorldImporters restore, that is restore_databases.sh.
#
#   backups   .bak files          (bootstrap/storage.tf uploads docs/db_files/*)
#   data      .mdf files
#   log       .ldf files
#
# WHY THREE CREDENTIALS AND NOT ONE
#   A SAS credential's NAME must equal the container URL exactly -- that string
#   match is how the engine finds the credential for a given URL. One credential
#   therefore cannot cover three containers, no matter how wide its token is.
#
# WHAT RUNS WHERE
#   This runs on the OPERATOR's machine, not on the VMs. The Windows install is
#   engine-only and ships no sqlcmd, so both nodes are driven remotely over TCP
#   1433 -- already open via NSG rule Allow-SQL-Client-IP from local.client_ip
#   (locals.tf:127-131 -> network.tf:90) and the in-guest rule at
#   sql-server-on-windows.yml:550.
#
# PREREQUISITES
#   - terraform apply has run in BOTH roots (bootstrap first), so the three
#     containers exist and their SAS outputs are populated
#   - sql-server-on-windows.yml has run: engine installed, sa enabled, TCP 1433
#     listening
#   - sqlcmd (mssql-tools18), az (logged in), and terraform on PATH
#
# USAGE
#   ./create_blob_credentials.sh              # create or refresh all three
#   ./create_blob_credentials.sh --dry-run    # print the SQL, never connect
#
#   # override any token for one run without touching Terraform:
#   SAS_TOKEN_DATA='sv=2018...' ./create_blob_credentials.sh
# =============================================================================

DRY_RUN=0
if [ "${1:-}" = "--dry-run" ]; then
  DRY_RUN=1
elif [ -n "${1:-}" ]; then
  echo -e "\033[31munknown argument: $1 (expected --dry-run or no arguments)\033[0m" >&2
  exit 1
fi

# Same BASH_SOURCE idiom as restore_databases.sh:63 and db_sharding.sh:30 -- every
# terraform call in this repo assumes terraform_flat/ is the working directory,
# because that is where the state lives.
TF_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
cd "$TF_DIR"

# =============================================================================
# ---- Configuration ----------------------------------------------------------
# Every value defaults to the Terraform state that created the estate, with a
# ${VAR:-...} override so you can point this at something else for one run
# without editing Terraform. The ${VAR:-$(...)} form short-circuits: exporting the
# variable skips the terraform call entirely, which is what lets --dry-run run
# with no Azure session.
# =============================================================================

# ---- SQL Server VM IPs ----
# Both Windows nodes, same pair restore_databases.sh drives.
WIN_VM_PUBLIC_IP="${WIN_VM_PUBLIC_IP:-$(terraform output -raw windows_vm_public_ip)}"
WIN_VM_PUBLIC_IP_2="${WIN_VM_PUBLIC_IP_2:-$(terraform output -raw windows_vm_public_ip_2)}"

SQL_HOSTS=(
  "$WIN_VM_PUBLIC_IP"
  "$WIN_VM_PUBLIC_IP_2"
)

SQL_PORT="${SQL_PORT:-1433}"

# ---- SQL Server login ----
# sa is the only login any Ansible task creates (sql-server-on-windows.yml:927).
SQL_LOGIN="${SQL_LOGIN:-sa}"

# The password comes from Key Vault at run time, never from terraform.tfvars. It
# is exported as SQLCMDPASSWORD rather than passed with -P, because -P puts the
# password in the process table where any other user can read it out of `ps`.
KEY_VAULT_NAME="${KEY_VAULT_NAME:-$(terraform output -raw key_vault_name)}"
SQL_PASSWORD_SECRET_NAME="${SQL_PASSWORD_SECRET_NAME:-sql-admin-password}"

# ---- Azure Storage ----
STORAGE_ACCOUNT="${STORAGE_ACCOUNT:-$(terraform output -raw storage_account_name)}"

# The three containers this script mints credentials for. Adding a fourth means
# adding it here AND adding its token below -- nothing is discovered.
CONTAINERS=(backups data log)

# =============================================================================
# [1/5] Preflight
# =============================================================================

echo -e "\033[36m[1/5] Checking prerequisites...\033[0m"

# sqlcmd: prefer the homebrew mssql-tools18 build, which is what the rest of the
# repo is verified against (restore_databases.sh:147-151).
if [[ -x "/opt/homebrew/opt/mssql-tools18/bin/sqlcmd" ]]; then
  SQLCMD_BIN="/opt/homebrew/opt/mssql-tools18/bin/sqlcmd"
else
  SQLCMD_BIN="sqlcmd"
fi
if ! command -v "$SQLCMD_BIN" >/dev/null 2>&1; then
  echo -e "\033[31msqlcmd was not found. Install mssql-tools18:\033[0m" >&2
  echo "  brew install msodbcsql18 mssql-tools18" >&2
  exit 1
fi
echo "  sqlcmd: $SQLCMD_BIN"

if [ "$DRY_RUN" -eq 0 ] && ! command -v az >/dev/null 2>&1; then
  echo -e "\033[31maz is required (reads the sa password from Key Vault) but was not found on PATH.\033[0m" >&2
  exit 1
fi

if [ -z "$STORAGE_ACCOUNT" ]; then
  echo -e "\033[31mstorage_account_name is empty. Has bootstrap been applied?\033[0m" >&2
  exit 1
fi
echo "  account:  $STORAGE_ACCOUNT"
echo "  nodes:    ${SQL_HOSTS[*]}"
echo "  containers: ${CONTAINERS[*]}"

# =============================================================================
# [2/5] Secrets
# =============================================================================

echo
echo -e "\033[36m[2/5] Reading SAS tokens...\033[0m"

# One variable per container, named after it. A dry run reads nothing at all --
# no Key Vault call, no terraform output -- so rehearsing never pulls a real
# credential onto the machine.
if [ "$DRY_RUN" -eq 1 ]; then
  SAS_TOKEN_BACKUPS="<not-read-in-dry-run>"
  SAS_TOKEN_DATA="<not-read-in-dry-run>"
  SAS_TOKEN_LOG="<not-read-in-dry-run>"
  export SQLCMDPASSWORD=""
  echo "  [dry-run] no secrets read — Key Vault and Terraform outputs left untouched"
else
  SAS_TOKEN_BACKUPS="${SAS_TOKEN_BACKUPS:-$(terraform output -raw backups_container_sas_token)}"
  SAS_TOKEN_DATA="${SAS_TOKEN_DATA:-$(terraform output -raw data_container_sas_token)}"
  SAS_TOKEN_LOG="${SAS_TOKEN_LOG:-$(terraform output -raw log_container_sas_token)}"

  # Terraform hands every token back with a leading '?'. SQL Server rejects a
  # '?'-prefixed secret with "Operating system error 50 (The request is not
  # supported.)" -- which reads like a network fault, not a malformed secret.
  SAS_TOKEN_BACKUPS="${SAS_TOKEN_BACKUPS#\?}"
  SAS_TOKEN_DATA="${SAS_TOKEN_DATA#\?}"
  SAS_TOKEN_LOG="${SAS_TOKEN_LOG#\?}"

  for C in "${CONTAINERS[@]}"; do
    # Uppercase the container name to reach its SAS_TOKEN_<NAME> variable.
    # ${!VAR} is bash indirect expansion: it reads the variable NAMED by $VAR.
    VAR="SAS_TOKEN_$(printf '%s' "$C" | tr '[:lower:]' '[:upper:]')"
    TOKEN="${!VAR}"
    if [ -z "$TOKEN" ]; then
      echo -e "\033[31m${C}_container_sas_token is empty. Run terraform apply in bootstrap, then in this root.\033[0m" >&2
      exit 1
    fi
    echo "  $C: ${#TOKEN} chars (value not printed)"
  done

  # Exported, not passed as -P: sqlcmd reads SQLCMDPASSWORD from the environment,
  # which keeps the password out of the process table and out of shell history.
  SQL_PASSWORD="$(az keyvault secret show \
    --vault-name "$KEY_VAULT_NAME" \
    --name "$SQL_PASSWORD_SECRET_NAME" \
    --query value -o tsv)"
  export SQLCMDPASSWORD="$SQL_PASSWORD"
  echo "  sa password: retrieved from Key Vault '$KEY_VAULT_NAME' (never written to disk)"
fi

# =============================================================================
# [3/5] Create or refresh, node by node
# -----------------------------------------------------------------------------
# ALTER WHEN PRESENT, NEVER "IF NOT EXISTS ... CREATE".
#   Skipping creation when a credential of the same name already exists makes a
#   bad secret PERMANENT: the estate sat on an sp=rl token the engine rejected,
#   every re-run silently skipped the fix, and the restore failed identically
#   forever. It is wrong in the happy path too -- time_rotating.lab_sas_window
#   re-mints every SAS on a 168-hour rotation, so a create-once credential goes
#   stale after a week. ALTER CREDENTIAL rewrites IDENTITY and SECRET in place;
#   SECRET is always supplied, because omitting it sets the stored secret to NULL.
#
# The credential NAME is the container URL, built from the account NAME rather
# than from the primary_blob_endpoint output -- that output ends in a trailing
# slash, concatenating it yields a doubled slash, and the credential then silently
# fails to match with no hint that a slash was the cause.
# =============================================================================

echo
echo -e "\033[36m[3/5] Creating credentials on ${#SQL_HOSTS[@]} node(s)...\033[0m"

FAILED=()
CREATED=0

for HOST in "${SQL_HOSTS[@]}"; do
  echo
  echo -e "\033[36m--- $HOST ---\033[0m"

  # -C trusts the server certificate: sqlcmd 18's -N defaults to mandatory
  # encryption and these VMs present SQL Server's self-signed cert.
  # -b makes sqlcmd exit non-zero on a SQL error, so `if` below means what it says.
  SQLCMD=("$SQLCMD_BIN" -S "${HOST},${SQL_PORT}" -U "$SQL_LOGIN" -C -b -l 30)

  if [ "$DRY_RUN" -eq 0 ]; then
    echo -e "\033[33m  connecting...\033[0m"
    if ! "${SQLCMD[@]}" -Q "SET NOCOUNT ON; SELECT 1;" >/dev/null 2>&1; then
      echo -e "\033[31m  cannot connect to ${HOST}:${SQL_PORT} as $SQL_LOGIN\033[0m" >&2
      echo "  check: the NSG allows your current public IP, SQL Server is running, TCP/IP is enabled" >&2
      FAILED+=("$HOST (unreachable)")
      continue
    fi
  fi

  for C in "${CONTAINERS[@]}"; do
    VAR="SAS_TOKEN_$(printf '%s' "$C" | tr '[:lower:]' '[:upper:]')"
    SAS_TOKEN="${!VAR}"

    CREDENTIAL_NAME="https://${STORAGE_ACCOUNT}.blob.core.windows.net/${C}"

    CREDENTIAL_SQL="USE master;
IF EXISTS (SELECT 1 FROM sys.credentials WHERE name = N'${CREDENTIAL_NAME}')
    ALTER CREDENTIAL [${CREDENTIAL_NAME}]
        WITH IDENTITY = 'SHARED ACCESS SIGNATURE',
             SECRET = '${SAS_TOKEN}';
ELSE
    CREATE CREDENTIAL [${CREDENTIAL_NAME}]
        WITH IDENTITY = 'SHARED ACCESS SIGNATURE',
             SECRET = '${SAS_TOKEN}';"

    if [ "$DRY_RUN" -eq 1 ]; then
      echo -e "\033[33m  [dry-run] $C\033[0m"
      echo "$CREDENTIAL_SQL" | sed "s/SECRET = '.*'/SECRET = '<redacted>'/" | sed 's/^/    /'
      continue
    fi

    if "${SQLCMD[@]}" -d master -Q "$CREDENTIAL_SQL" >/dev/null; then
      echo -e "\033[32m    ready: $CREDENTIAL_NAME\033[0m"
      CREATED=$((CREATED + 1))
    else
      echo -e "\033[31m    failed: $CREDENTIAL_NAME\033[0m" >&2
      FAILED+=("$HOST/$C")
    fi
  done
done

# =============================================================================
# [4/5] Verify
# =============================================================================

echo
echo -e "\033[36m[4/5] Verifying...\033[0m"

if [ "$DRY_RUN" -eq 1 ]; then
  echo "  [dry-run] skipped"
else
  VERIFY_SQL="SET NOCOUNT ON;
SELECT name + '  |  ' + credential_identity
FROM sys.credentials
WHERE name LIKE 'https://${STORAGE_ACCOUNT}.blob.core.windows.net/%'
ORDER BY name;"

  for HOST in "${SQL_HOSTS[@]}"; do
    echo -e "\033[33m  $HOST\033[0m"
    if ! "$SQLCMD_BIN" -S "${HOST},${SQL_PORT}" -U "$SQL_LOGIN" -C -b \
      -d master -h -1 -W -Q "$VERIFY_SQL" 2>/dev/null | sed 's/^/    /'; then
      echo "    (could not read sys.credentials)"
    fi
  done
fi

# =============================================================================
# [5/5] Summary
# =============================================================================

echo
echo -e "\033[36m[5/5] Summary\033[0m"
echo "  nodes:       ${#SQL_HOSTS[@]}"
echo "  credentials: $CREATED created or refreshed"
echo "  failed:      ${#FAILED[@]}"

echo
if [ ${#FAILED[@]} -gt 0 ]; then
  echo -e "\033[31mCompleted with failures:\033[0m" >&2
  for F in "${FAILED[@]}"; do
    echo -e "\033[31m  - $F\033[0m" >&2
  done
  exit 1
fi

if [ "$DRY_RUN" -eq 1 ]; then
  echo -e "\033[32mDry run complete — nothing was created.\033[0m"
else
  echo -e "\033[32mAll ${#CONTAINERS[@]} credentials are in place on every node.\033[0m"
fi
