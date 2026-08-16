#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# RESTORE THE WIDEWORLDIMPORTERS DATABASES ONTO THE RHEL SQL SERVER VM
# -----------------------------------------------------------------------------
# The Linux counterpart of restore_databases.sh. Same job, same shape, same
# Blob Storage container -- retargeted at the RHEL host's filesystem.
#
# Terraform stages the .bak files in Blob Storage (bootstrap/storage.tf:46-55),
# dbdrive-configuration.yml formats /u02-/u05, and sql-server-on-rhel.yml creates
# the mssql-owned data and log subdirectories. This connects the three: it creates
# the Azure Blob credential on the instance and restores each backup straight out
# of Blob Storage with RESTORE DATABASE ... FROM URL.
#
# WHAT RUNS WHERE
#   sqlcmd runs HERE, on the operator's machine, against <linux ip>,1433 -- the
#   same way the Windows script drives its two nodes. That path exists because
#   network.tf's azurerm_network_security_rule.linux_sql opens 1433 from
#   local.client_ip; in the guest, sql-server-on-rhel.yml:47-53 already opened it
#   in firewalld and :146-149 waits for the engine to listen.
#
# WHY THERE IS NO access_key OPTION HERE
#   The Windows script ships both credential types because the lab is DP-300 study
#   material and seeing both is the point. On Linux that choice does not exist.
#   Microsoft's "SQL Server backup to URL" article, under "Support on Linux,
#   containers, and SQL Managed Instance enabled by Azure Arc":
#
#     "If the SQL Server instance is hosted on Linux ... The only supported backup
#      to URL for Azure Blob Storage is to block blobs, using the Shared Access
#      Signature."
#
#   The access_key branch is still rendered by --dry-run so the two credential
#   forms can be compared side by side, but preflight refuses to execute with it.
#   A blunt refusal beats a RESTORE that fails looking like a network fault.
#
# IDEMPOTENCY
#   A database that already exists is SKIPPED, never overwritten, so this is safe
#   to re-run after a partial failure. FORCE_RESTORE=1 opts into REPLACE.
#
# PREREQUISITES
#   - terraform apply has run in BOTH roots (bootstrap first), so the .bak blobs
#     exist and backups_container_sas_token is populated
#   - sql-server-on-rhel.yml has run: engine installed, sa enabled, 1433 listening,
#     and /u02/sqldata + /u03/sqllog created mssql-owned (:410)
#   - sqlcmd (mssql-tools18), az (logged in), and terraform on PATH
#
# USAGE
#   ./restore_databases_linux.sh                 # restore what is missing
#   ./restore_databases_linux.sh --dry-run       # print the SQL, connect to nothing
#   FORCE_RESTORE=1 ./restore_databases_linux.sh # overwrite existing (REPLACE)
# =============================================================================

DRY_RUN=0
if [ "${1:-}" = "--dry-run" ]; then
  DRY_RUN=1
elif [ -n "${1:-}" ]; then
  echo -e "\033[31munknown argument: $1 (expected --dry-run or no arguments)\033[0m" >&2
  exit 1
fi

# Same BASH_SOURCE idiom as db_sharding.sh:30-32 -- every terraform call in this
# repo assumes terraform_flat/ is the working directory, because the state is there.
TF_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
cd "$TF_DIR"

# =============================================================================
# ---- Configuration ----------------------------------------------------------
# Every value defaults to the Terraform state that created the estate, with a
# ${VAR:-...} override so a DBA can point this somewhere else for one run without
# editing Terraform. The override also short-circuits the terraform call, which is
# what lets --dry-run work with no Azure session:
#   LINUX_VM_IP=1.2.3.4 KEY_VAULT_NAME=kv STORAGE_ACCOUNT=dp300ds \
#     ./restore_databases_linux.sh --dry-run
# =============================================================================

# ---- Authentication method ----
AUTH_METHOD="${AUTH_METHOD:-sas}"
#AUTH_METHOD="${AUTH_METHOD:-access_key}"   # NOT supported on Linux -- see banner

# ---- SQL Server VM ----
# One host, unlike the Windows script's pair. Read before the guard below so a
# disabled Linux track is reported rather than crashing on a null output.
LINUX_VM_IP="${LINUX_VM_IP:-$(terraform output -raw linux_vm_public_ip 2>/dev/null || echo "")}"
SQL_PORT="${SQL_PORT:-1433}"

# ---- SQL Server credentials ----
# sa is the login sql-server-on-rhel.yml configures via mssql-conf; its password is
# vault_mssql_sa_password, which vm-config.sh:118 feeds from admin_password -- the
# same value stored in Key Vault as sql-admin-password (security.tf:131-133).
SQL_LOGIN="${SQL_LOGIN:-sa}"
KEY_VAULT_NAME="${KEY_VAULT_NAME:-$(terraform output -raw key_vault_name)}"
SQL_PASSWORD_SECRET_NAME="${SQL_PASSWORD_SECRET_NAME:-sql-admin-password}"

# ---- Azure Storage ----
STORAGE_ACCOUNT="${STORAGE_ACCOUNT:-$(terraform output -raw storage_account_name)}"
BLOB_CONTAINER="${BLOB_CONTAINER:-backups}"

# ---- Backup files to restore ----
# bootstrap/storage.tf uploads everything in docs/db_files/ -- including two
# .bacpac files and a .zip, which are not backup sets. Name only the .bak files.
BACKUP_FILES=(
  "WideWorldImporters-Full.bak"
  "WideWorldImportersDW-Full.bak"
)

# ---- SQL Server DATA and LOG directories ----
# XFS mounts from dbdrive-configuration.yml:7-22 (/u02 PRD_DATA01, /u03 PRD_LOG01),
# with the mssql-owned subdirectories created by sql-server-on-rhel.yml:410 and
# named at :36-37. The engine runs as the mssql user and will NOT create these
# itself -- a missing directory surfaces as an access-denied restore failure.
SQL_DATA_DIR="${SQL_DATA_DIR:-/u02/sqldata}"
SQL_LOG_DIR="${SQL_LOG_DIR:-/u03/sqllog}"

# ---- Behaviour ----
FORCE_RESTORE="${FORCE_RESTORE:-0}"

# Database name per backup file, derived once so the restore loop and the
# verification step cannot drift apart.
DB_NAMES=()
for BAK in "${BACKUP_FILES[@]}"; do
  DB="${BAK%-Full.bak}"
  DB="${DB%.bak}"
  DB_NAMES+=("$DB")
done

# =============================================================================
# [1/6] Preflight
# =============================================================================

echo -e "\033[36m[1/6] Checking prerequisites...\033[0m"

# The Linux track is optional (variables.tf:72). linux_vm_public_ip is a one()
# output, so it is null when the track is off and `terraform output -raw` fails.
# Exit 0, not 1, matching db_sharding.sh's "feature disabled" guard -- a lab built
# without the RHEL VM has not gone wrong, it just has nothing to restore to.
if [ -z "$LINUX_VM_IP" ] || [ "$LINUX_VM_IP" = "null" ]; then
  echo -e "\033[33mNo Linux VM in this estate — nothing to restore.\033[0m"
  echo "Set enable_linux_vm = true in terraform.tfvars and re-apply, then re-run."
  exit 0
fi

# sqlcmd: prefer the homebrew mssql-tools18 build, which is what the rest of the
# repo is verified against (deploy_shard_schema.sh:102-108).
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

if ! command -v az >/dev/null 2>&1; then
  echo -e "\033[31maz is required (reads the sa password from Key Vault) but was not found on PATH.\033[0m" >&2
  exit 1
fi
echo "  found az: $(command -v az)"

case "$AUTH_METHOD" in
  sas) ;;
  access_key)
    if [ "$DRY_RUN" -eq 0 ]; then
      echo -e "\033[31mAUTH_METHOD=access_key cannot work against SQL Server on Linux.\033[0m" >&2
      echo "  Microsoft, 'SQL Server backup to URL' — Support on Linux, containers, and" >&2
      echo "  SQL Managed Instance enabled by Azure Arc:" >&2
      echo "    \"The only supported backup to URL for Azure Blob Storage is to block" >&2
      echo "     blobs, using the Shared Access Signature.\"" >&2
      echo "  Use AUTH_METHOD=sas. Re-run with --dry-run to see the access_key SQL anyway." >&2
      exit 1
    fi
    echo -e "\033[33m  auth method: access_key — unsupported on Linux, rendered for comparison only\033[0m"
    ;;
  *)
    echo -e "\033[31mAUTH_METHOD must be 'sas' or 'access_key', got: $AUTH_METHOD\033[0m" >&2
    exit 1
    ;;
esac
[ "$AUTH_METHOD" = "sas" ] && echo "  auth method: sas"

if [ -z "$STORAGE_ACCOUNT" ]; then
  echo -e "\033[31mstorage_account_name is empty. Has bootstrap been applied?\033[0m" >&2
  exit 1
fi

# The container URL doubles as the SAS credential NAME, and SQL Server matches it
# to the RESTORE url by exact string. Built from the account name rather than from
# the primary_blob_endpoint output, because that output ends in a trailing slash --
# concatenating it yields a doubled slash, the credential silently fails to match,
# and the restore dies with no hint that a slash was the cause.
CONTAINER_URL="https://${STORAGE_ACCOUNT}.blob.core.windows.net/${BLOB_CONTAINER}"
echo "  target:    ${LINUX_VM_IP},${SQL_PORT}"
echo "  container: $CONTAINER_URL"
echo "  data dir:  $SQL_DATA_DIR"
echo "  log dir:   $SQL_LOG_DIR"

# =============================================================================
# [2/6] Secrets
# =============================================================================

echo
echo -e "\033[36m[2/6] Reading secrets...\033[0m"

SAS_TOKEN=""
STORAGE_KEY=""

# A dry run prints statements and connects to nothing, so it has no use for a real
# secret. Not reading one keeps --dry-run usable with no Azure session, and means
# rehearsing never pulls a credential onto the machine. The placeholders below are
# only ever echoed through the redacting sed.
if [ "$DRY_RUN" -eq 1 ]; then
  SAS_TOKEN="<not-read-in-dry-run>"
  STORAGE_KEY="<not-read-in-dry-run>"
  export SQLCMDPASSWORD=""
  echo "  [dry-run] no secrets read — Key Vault and Terraform outputs left untouched"
elif [ "$AUTH_METHOD" = "sas" ]; then
  SAS_TOKEN="${SAS_TOKEN:-$(terraform output -raw backups_container_sas_token)}"
  # Terraform hands back the token with a leading '?'. SQL Server rejects a
  # '?'-prefixed secret with "Operating system error 50 (The request is not
  # supported.)" -- which reads like a network fault, not a malformed secret.
  SAS_TOKEN="${SAS_TOKEN#\?}"
  if [ -z "$SAS_TOKEN" ]; then
    echo -e "\033[31mbackups_container_sas_token is empty. Run terraform apply in bootstrap, then in this root.\033[0m" >&2
    exit 1
  fi
  echo "  SAS token: ${#SAS_TOKEN} chars (value not printed)"
fi

# Exported, not passed as -P: sqlcmd reads SQLCMDPASSWORD from the environment,
# which keeps the password out of the process table and out of shell history.
# sql-server-on-rhel.yml:487-492 drives sqlcmd on the VM the same way.
if [ "$DRY_RUN" -eq 0 ]; then
  SQL_PASSWORD="$(az keyvault secret show \
    --vault-name "$KEY_VAULT_NAME" \
    --name "$SQL_PASSWORD_SECRET_NAME" \
    --query value -o tsv)"
  export SQLCMDPASSWORD="$SQL_PASSWORD"
  echo "  sa password: retrieved from Key Vault '$KEY_VAULT_NAME' (never written to disk)"
fi

# =============================================================================
# Credential shape. Only this section differs between the two auth methods; the
# restore logic below reads $CREDENTIAL_SQL and $CRED_OPTION and exists once.
#
# sas         the credential NAME must be the container URL, and the engine finds
#             it by matching that name against the RESTORE url. No CREDENTIAL
#             option is used, or permitted.
# access_key  the credential name is arbitrary and RESTORE must name it
#             explicitly. Rendered here for comparison only -- see the banner.
#
# CRED_OPTION is a WITH *option*, not a suffix on the FROM clause. Appending it
# after the URL as `FROM URL = N'...', CREDENTIAL = N'...'` parses as a SECOND
# BACKUP DEVICE and fails with a media-set error that says nothing about
# credentials, which is why the two statements assemble it differently below.
#
# ALTER WHEN PRESENT, NEVER "IF NOT EXISTS ... CREATE".
#   An earlier version skipped creation whenever a credential of the same name
#   already existed, which made a bad secret PERMANENT -- every re-run silently
#   reused it. That is exactly how the estate stayed stuck on an sp=rl token the
#   engine rejects with OS error 13. It is wrong in the happy path too:
#   time_rotating.lab_sas_window re-mints the SAS every 168 hours, so a
#   create-once credential goes stale after a week. ALTER CREDENTIAL rewrites
#   IDENTITY and SECRET in place; SECRET is always supplied because omitting it
#   sets the stored secret to NULL.
# =============================================================================

if [ "$AUTH_METHOD" = "sas" ]; then
  CREDENTIAL_NAME="$CONTAINER_URL"
  CRED_OPTION=""
  CREDENTIAL_IDENTITY="SHARED ACCESS SIGNATURE"
  CREDENTIAL_SECRET="$SAS_TOKEN"
else
  CREDENTIAL_NAME="LabAzureStorageCredential"
  CRED_OPTION="CREDENTIAL = N'${CREDENTIAL_NAME}'"
  CREDENTIAL_IDENTITY="$STORAGE_ACCOUNT"
  CREDENTIAL_SECRET="$STORAGE_KEY"
fi

CREDENTIAL_SQL="USE master;
IF EXISTS (SELECT 1 FROM sys.credentials WHERE name = N'${CREDENTIAL_NAME}')
    ALTER CREDENTIAL [${CREDENTIAL_NAME}]
        WITH IDENTITY = '${CREDENTIAL_IDENTITY}',
             SECRET = '${CREDENTIAL_SECRET}';
ELSE
    CREATE CREDENTIAL [${CREDENTIAL_NAME}]
        WITH IDENTITY = '${CREDENTIAL_IDENTITY}',
             SECRET = '${CREDENTIAL_SECRET}';"

# =============================================================================
# [3/6] Restore
# =============================================================================

echo
echo -e "\033[36m[3/6] Restoring on ${LINUX_VM_IP}...\033[0m"

FAILED=()
RESTORED=0
SKIPPED=0

# -C trusts the server certificate. It is not optional: sqlcmd 18's -N now defaults
# to mandatory encryption (it was optional through SQL Server 2022), and SQL Server
# on Linux presents the self-signed certificate it generates at setup.
# -b makes sqlcmd exit non-zero on a SQL error, so `if` below means what it says.
SQLCMD=("$SQLCMD_BIN" -S "${LINUX_VM_IP},${SQL_PORT}" -U "$SQL_LOGIN" -C -b -l 30)

if [ "$DRY_RUN" -eq 1 ]; then
  echo -e "\033[33m  [dry-run] would create or refresh the credential:\033[0m"
  # shellcheck disable=SC2001  # indenting every line needs a ^ anchor; ${//} cannot
  echo "$CREDENTIAL_SQL" | sed "s/SECRET = '.*'/SECRET = '<redacted>'/" | sed 's/^/    /'
else
  echo -e "\033[33m  connecting...\033[0m"
  if ! "${SQLCMD[@]}" -Q "SET NOCOUNT ON; SELECT 1;" >/dev/null 2>&1; then
    echo -e "\033[31m  cannot connect to ${LINUX_VM_IP}:${SQL_PORT} as $SQL_LOGIN\033[0m" >&2
    echo "  check: the NSG rule Allow-SQL-Client-IP covers your CURRENT public IP," >&2
    echo "         mssql-server is running, and firewalld allows 1433 in the guest" >&2
    exit 1
  fi

  echo -e "\033[33m  creating or refreshing the Azure Blob credential...\033[0m"
  if ! "${SQLCMD[@]}" -d master -Q "$CREDENTIAL_SQL" >/dev/null; then
    echo -e "\033[31m  failed to create credential '$CREDENTIAL_NAME'\033[0m" >&2
    exit 1
  fi
  echo -e "\033[32m    credential ready: $CREDENTIAL_NAME\033[0m"
fi

for i in "${!BACKUP_FILES[@]}"; do
  BAK="${BACKUP_FILES[$i]}"
  DB_NAME="${DB_NAMES[$i]}"
  BACKUP_URL="${CONTAINER_URL}/${BAK}"

  echo
  echo -e "\033[33m  [*] $DB_NAME\033[0m"
  echo "      source: $BACKUP_URL"

  if [ "$DRY_RUN" -eq 0 ]; then
    # Idempotency gate. Nothing below runs if the database is already here and
    # FORCE_RESTORE was not asked for.
    if EXISTS_RAW="$("${SQLCMD[@]}" -d master -h -1 -W -Q \
      "SET NOCOUNT ON; SELECT CASE WHEN DB_ID(N'${DB_NAME}') IS NULL THEN 'absent' ELSE 'present' END;" 2>/dev/null)"; then
      EXISTS="$(printf '%s' "$EXISTS_RAW" | tr -d '[:space:]')"
    else
      EXISTS="absent"
    fi

    if [ "$EXISTS" = "present" ] && [ "$FORCE_RESTORE" != "1" ]; then
      echo -e "\033[32m      database already exists — skipping\033[0m"
      echo "      (drop it first, or re-run with FORCE_RESTORE=1 to overwrite)"
      SKIPPED=$((SKIPPED + 1))
      continue
    fi
  fi

  # -- Determine the logical file names inside the backup set ------------------
  # Parsed here rather than with `INSERT INTO #tmp EXEC('RESTORE FILELISTONLY
  # ...')`, the shape sql-server-on-rhel.yml:434-480 uses for AdventureWorks. That
  # form needs a temp table whose column list matches the engine build exactly --
  # 24 columns on SQL Server 2022, different elsewhere -- and it breaks with a
  # column-count mismatch the moment the engine adds one. Reading two columns out
  # of the result set does not care what the other twenty-two are.
  FILELIST_WITH=""
  if [ -n "$CRED_OPTION" ]; then
    FILELIST_WITH=" WITH ${CRED_OPTION}"
  fi
  FILELIST_SQL="SET NOCOUNT ON;
RESTORE FILELISTONLY FROM URL = N'${BACKUP_URL}'${FILELIST_WITH};"

  if [ "$DRY_RUN" -eq 1 ]; then
    echo "      would run:"
    # shellcheck disable=SC2001  # indenting every line needs a ^ anchor; ${//} cannot
    echo "$FILELIST_SQL" | sed 's/^/        /'
    echo "      then, with MOVE clauses derived from its LogicalName/Type columns:"
    echo "        RESTORE DATABASE [${DB_NAME}]"
    echo "        FROM URL = N'${BACKUP_URL}'"
    if [ -n "$CRED_OPTION" ]; then
      echo "        WITH ${CRED_OPTION},"
      echo "             MOVE N'<data>' TO N'${SQL_DATA_DIR}/<data>.mdf',"
    else
      echo "        WITH MOVE N'<data>' TO N'${SQL_DATA_DIR}/<data>.mdf',"
    fi
    echo "             MOVE N'<log>'  TO N'${SQL_LOG_DIR}/<log>.ldf',"
    if [ "$FORCE_RESTORE" = "1" ]; then
      echo "             RECOVERY, STATS = 10, REPLACE;"
    else
      echo "             RECOVERY, STATS = 10;"
    fi
    continue
  fi

  echo "      reading the backup file list..."
  if ! FILELIST="$("${SQLCMD[@]}" -d master -h -1 -W -s"|" -Q "$FILELIST_SQL" 2>&1)"; then
    echo -e "\033[31m      RESTORE FILELISTONLY failed\033[0m" >&2
    # shellcheck disable=SC2001  # indenting every line needs a ^ anchor; ${//} cannot
    echo "$FILELIST" | sed 's/^/        /' >&2
    echo "      check: the blob exists and the SAS is still inside its validity window" >&2
    FAILED+=("$DB_NAME (filelistonly)")
    continue
  fi

  # Column 1 is LogicalName, column 3 is Type: D = data, L = log, F = full-text,
  # S = FILESTREAM. Each destination is rebuilt from the mount the Ansible play
  # formatted for that role -- the paths recorded inside the backup are Microsoft's
  # own Windows build-machine paths (D:\Data\...), which cannot exist on RHEL, so
  # every file must be MOVEd whether or not it is changing role.
  MOVES=""
  SEEN_DATA=0
  while IFS='|' read -r LOGICAL_NAME _PHYSICAL FILE_TYPE _REST; do
    LOGICAL_NAME="$(printf '%s' "${LOGICAL_NAME:-}" | sed 's/^ *//; s/ *$//')"
    FILE_TYPE="$(printf '%s' "${FILE_TYPE:-}" | tr -d '[:space:]')"

    if [ -z "$LOGICAL_NAME" ] || [ -z "$FILE_TYPE" ]; then
      continue
    fi

    if [ "$FILE_TYPE" = "L" ]; then
      DEST="${SQL_LOG_DIR}/${LOGICAL_NAME}.ldf"
    elif [ "$FILE_TYPE" = "S" ]; then
      # FILESTREAM / memory-optimized container. Its destination is a DIRECTORY
      # that SQL Server creates, not a file -- so no extension. This matters for
      # WideWorldImporters specifically: the Full (as opposed to Standard) backup
      # carries the WWI_InMemory_Data filegroup, and an .ndf suffix here produces
      # a directory literally named "....ndf".
      DEST="${SQL_DATA_DIR}/${LOGICAL_NAME}"
    elif [ "$SEEN_DATA" -eq 0 ]; then
      DEST="${SQL_DATA_DIR}/${LOGICAL_NAME}.mdf"
      SEEN_DATA=1
    else
      DEST="${SQL_DATA_DIR}/${LOGICAL_NAME}.ndf"
    fi

    if [ -n "$MOVES" ]; then
      MOVES="${MOVES},"
    fi
    MOVES="${MOVES}
    MOVE N'${LOGICAL_NAME}' TO N'${DEST}'"
    echo "        ${LOGICAL_NAME} (${FILE_TYPE}) -> ${DEST}"
  done <<< "$FILELIST"

  if [ -z "$MOVES" ]; then
    echo -e "\033[31m      no files were parsed out of RESTORE FILELISTONLY\033[0m" >&2
    FAILED+=("$DB_NAME (empty filelist)")
    continue
  fi

  REPLACE_CLAUSE=""
  if [ "$FORCE_RESTORE" = "1" ]; then
    REPLACE_CLAUSE=", REPLACE"
    echo -e "\033[33m      FORCE_RESTORE=1 — restoring WITH REPLACE\033[0m"
  fi

  RESTORE_WITH_CRED=""
  if [ -n "$CRED_OPTION" ]; then
    RESTORE_WITH_CRED="${CRED_OPTION},"
  fi

  RESTORE_SQL="RESTORE DATABASE [${DB_NAME}]
FROM URL = N'${BACKUP_URL}'
WITH ${RESTORE_WITH_CRED}${MOVES},
    RECOVERY,
    STATS = 10${REPLACE_CLAUSE};"

  # -t 3600: a 121 MB restore over HTTPS comfortably exceeds sqlcmd's default query
  # timeout, and a timeout here leaves the database stuck RESTORING.
  echo "      restoring (this takes a few minutes)..."
  if "${SQLCMD[@]}" -d master -t 3600 -Q "$RESTORE_SQL"; then
    echo -e "\033[32m      restored $DB_NAME\033[0m"
    RESTORED=$((RESTORED + 1))
  else
    echo -e "\033[31m      failed to restore $DB_NAME\033[0m" >&2
    echo "      if this is an access-denied error, check that $SQL_DATA_DIR and" >&2
    echo "      $SQL_LOG_DIR exist and are owned by mssql (sql-server-on-rhel.yml:410)" >&2
    FAILED+=("$DB_NAME (restore)")
  fi
done

# =============================================================================
# [4/6] Verify placement
# =============================================================================

echo
echo -e "\033[36m[4/6] Verifying file placement...\033[0m"

if [ "$DRY_RUN" -eq 1 ]; then
  echo "  [dry-run] skipped"
else
  for DB_NAME in "${DB_NAMES[@]}"; do
    PLACEMENT_SQL="SET NOCOUNT ON;
SELECT d.state_desc + ' | ' + mf.type_desc + ' | ' + mf.physical_name
FROM sys.master_files AS mf
JOIN sys.databases AS d ON d.database_id = mf.database_id
WHERE d.name = N'${DB_NAME}'
ORDER BY mf.file_id;"
    echo "    $DB_NAME"
    if ! "${SQLCMD[@]}" -d master -h -1 -W -Q "$PLACEMENT_SQL" 2>/dev/null | sed 's/^/      /'; then
      echo "      (could not read sys.master_files)"
    fi
  done
fi

# =============================================================================
# [5/6] Summary
# =============================================================================

echo
echo -e "\033[36m[5/6] Summary\033[0m"
echo "  host:      ${LINUX_VM_IP},${SQL_PORT}"
echo "  restored:  $RESTORED"
echo "  skipped:   $SKIPPED (already present)"
echo "  failed:    ${#FAILED[@]}"

# =============================================================================
# [6/6] Exit
# =============================================================================

echo
if [ ${#FAILED[@]} -gt 0 ]; then
  echo -e "\033[31m[6/6] Completed with failures:\033[0m" >&2
  for F in "${FAILED[@]}"; do
    echo -e "\033[31m  - $F\033[0m" >&2
  done
  exit 1
fi

echo -e "\033[32m[6/6] All databases are in place on the RHEL node.\033[0m"
