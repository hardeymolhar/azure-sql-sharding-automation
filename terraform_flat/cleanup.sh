#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# terraform_flat — working-directory reset
# -----------------------------------------------------------------------------
# Run this BEFORE ./init.sh. init.sh is not re-runnable on its own:
#
#   * it APPENDS `resource_group_name = "$primary_rg"` to terraform.tfvars with
#     `>>`, so a second run leaves the attribute defined twice and HCL refuses
#     to parse the file;
#   * it OVERWRITES backend.tf with a live azurerm backend block, so its own
#     first `terraform plan` is no longer the local-backend plan it assumes.
#
# This script undoes exactly those two mutations, drops the state/plan/lock
# artifacts (worthless past a timed lab), and leaves the directory freshly
# initialized on the local backend -- that last step is not optional, because
# init.sh never runs `terraform init` itself: its "Initializing..." banner sits
# above a `plan`, so without .terraform/ it fails on its first command.
#
#   ./cleanup.sh            confirm before discarding local state
#   ./cleanup.sh --force    no prompt, for unattended runs
#
# Scope: every path below is relative to this directory. Unlike
# scripts/shell/tfcleanup.sh, which sweeps the whole repo from the project root,
# this can never reach terraform/ or bootstrap/ state.
# =============================================================================

# Resolve shell directory
CLEAN_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"

cd "$CLEAN_DIR"

FORCE=0
if [ "${1:-}" = "--force" ]; then
  FORCE=1
fi

# -----------------------------------------------------------------------------
# Guard: local state is the only record of what is deployed in Azure.
# -----------------------------------------------------------------------------
if [ -f terraform.tfstate ] && [ "$FORCE" -eq 0 ]; then
  echo -e "\033[33mterraform.tfstate exists in $CLEAN_DIR\033[0m"
  echo "Deleting it orphans any live Azure resources -- 'terraform destroy' will no longer be possible."
  read -r -p "Continue? [y/N] " reply || reply=""
  case "$reply" in
  [Yy]) ;;
  *)
    echo "Aborted."
    exit 1
    ;;
  esac
fi


# Restore backend.tf to its default local-backend configuration so the next
# bootstrap starts from a clean state.
if [ -f backend.tf ]; then
  cat > backend.tf <<'EOF'

EOF
  echo "  backend.tf: restored default backend configuration"
fi



echo -e "\033[33mResetting Terraform variables...\033[0m"

# init.sh appends resource_group_name with `>>`. Delete every copy (not just
# one) so repeated init.sh runs still leave exactly one line behind. The `^`
# anchor spares the commented discussion of the variable higher up the file.
if [ -f terraform.tfvars ]; then
  sed -i '' '/^resource_group_name[[:space:]]*=/d' terraform.tfvars
  echo "  terraform.tfvars: removed appended resource_group_name"
fi


echo -e "\033[33mRemoving Terraform state, plan and lock artifacts...\033[0m"

for artifact in terraform.tfstate terraform.tfstate.backup tfplan .terraform.lock.hcl; do
  if [ -e "$artifact" ]; then
    rm -f "$artifact"
    echo "  removed $artifact"
  fi
done

if [ -d .terraform ]; then
  rm -rf .terraform
  echo "  removed .terraform/"
fi

# backend.tf is fully commented out again, so this configures the LOCAL backend:
# no Azure auth needed (survives an expired az login), no state and no prior
# backend record on disk, therefore no migration prompt.
# echo -e "\033[33mRe-initializing Terraform (local backend)...\033[0m"
# terraform init

echo -e "\033[32mCleanup complete. Next: ./init.sh\033[0m"



# -----------------------------------------------------------------------------
# Deployment context: inherited, not re-derived.
# -----------------------------------------------------------------------------
# bootstrap/cleanup.sh writes .bootstrap-env immediately after it migrates its
# state, carrying the two facts this root must agree with it on: the resource
# group and the storage account holding bootstrap.tfstate.
#
# This used to be a bare `source env.conf`, which re-ran
# `az group list --query "[0].name"` a second time. ARM does not order that list
# and this sandbox has three RGs, so the two scripts could resolve DIFFERENT
# groups from the same command -- after which the storage lookup below returned
# nothing and `storage_account_name = ""` went into backend.tf.
#
# env.conf remains the fallback for running this root standalone.
if [ -f .bootstrap-env ]; then
  # shellcheck disable=SC1091
  source .bootstrap-env
  echo "  context from .bootstrap-env: rg=$primary_rg account=${STORAGE_ACCOUNT:-<unset>}"
else
  # shellcheck disable=SC1091
  source env.conf
  STORAGE_ACCOUNT=""
  echo "  no .bootstrap-env; derived rg=$primary_rg from env.conf"
fi

# The account that actually holds bootstrap.tfstate is authoritative in the
# remote-state block bootstrap/cleanup.sh regenerated in data.tf. Fall back to it
# when running standalone, rather than guessing with `az ... | [0]`.
if [ -z "${STORAGE_ACCOUNT:-}" ]; then
  STORAGE_ACCOUNT=$(awk '/data "terraform_remote_state" "bootstrap"/,0' data.tf |
    awk -F'"' '/storage_account_name/ {print $2; exit}')
fi

if [ -z "$STORAGE_ACCOUNT" ]; then
  echo -e "\033[31mCould not determine the bootstrap storage account.\033[0m" >&2
  echo "Run terraform_flat/bootstrap/cleanup.sh --force first -- it creates the account," >&2
  echo "migrates bootstrap.tfstate into it, and writes .bootstrap-env." >&2
  exit 1
fi


# -----------------------------------------------------------------------------
# PREFLIGHT: the blob the plan below is about to read
# -----------------------------------------------------------------------------
# data.tf:46's terraform_remote_state is a hard read dependency -- locals.tf:68
# aliases its outputs as local.bootstrap and outputs.tf consumes them at fourteen
# sites, so the plan cannot proceed without it. When that blob is unreadable
# terraform reports it from inside statefile.Read as
#
#   error loading the remote state: 2 problems:
#   - ... could not be parsed as JSON: syntax error at byte offset 15705.
#   - ... does not have a "version" attribute ...
#
# Both lines are one failed json.Unmarshal, and the offset is just where Go's
# scanner gave up -- it names no file, no account and no container. Check the
# blob here, where the message can name all three.
echo -e "\e[33mPreflight: bootstrap remote state...\e[0m"
STATE_PROBE="$(mktemp)"
trap 'rm -f "$STATE_PROBE"' EXIT

if ! az storage blob download \
  --account-name "$STORAGE_ACCOUNT" \
  --container-name "terraform-state-files" \
  --name "bootstrap.tfstate" \
  --file "$STATE_PROBE" \
  --auth-mode key \
  --overwrite \
  --only-show-errors >/dev/null 2>&1; then
  echo -e "\033[31mCannot read terraform-state-files/bootstrap.tfstate from $STORAGE_ACCOUNT.\033[0m" >&2
  echo "Either the blob does not exist (bootstrap/cleanup.sh has not run against this" >&2
  echo "sandbox) or the storage firewall is refusing this client IP." >&2
  exit 1
fi

if ! jq -e '.version' "$STATE_PROBE" >/dev/null 2>&1; then
  echo -e "\033[31mterraform-state-files/bootstrap.tfstate in $STORAGE_ACCOUNT is not a valid state file.\033[0m" >&2
  echo "  size: $(wc -c <"$STATE_PROBE" | tr -d ' ') bytes" >&2
  echo "This is the condition that surfaces as 'error loading the remote state' during the" >&2
  echo "plan below. The account has blob versioning enabled (bootstrap/storage.tf:15), so a" >&2
  echo "good earlier copy may be recoverable:" >&2
  echo "  az storage blob list -c terraform-state-files --account-name $STORAGE_ACCOUNT --include v -o table" >&2
  exit 1
fi
echo "  bootstrap.tfstate parses: format version $(jq -r '.version' "$STATE_PROBE"), $(jq -r '.resources | length' "$STATE_PROBE") resources"


echo -e "\e[33mUpdating Terraform variables...\e[0m"



cat <<EOF >> terraform.tfvars
resource_group_name = "$primary_rg"
EOF

echo -e "\e[33mInitializing Terraform deployment...\e[0m"
terraform init


echo -e "\e[33mPlanning Terraform deployment...\e[0m"
terraform plan -out=tfplan -var-file=terraform.tfvars --parallelism=3 -var="resource_group_name=$primary_rg"

echo -e "\e[33mApplying Terraform configuration to set up backend storage...\e[0m"
terraform apply tfplan

# $STORAGE_ACCOUNT was resolved and proven readable in the preflight above. The
# `az storage account list --query "[?starts_with(name,'dp300')].name | [0]"`
# that used to sit here was a second, independent guess at the same fact -- and
# `[0]` over an unordered ARM list is what let this root's backend and
# data.tf's remote-state pointer end up on different accounts.
cat <<EOF > backend.tf
terraform {
  backend "azurerm" {

    resource_group_name  = "$primary_rg"
    storage_account_name = "$STORAGE_ACCOUNT"
    container_name       = "terraform-state-files"
    key                  = "flat_directory.tfstate"
  }
}
EOF


echo -e "\e[33mInitializing Terraform with the new backend...\e[0m"
# -force-copy, not `printf "yes\n" |`: the pipe answers one prompt and then
# closes stdin, so a destination blob that already holds state makes terraform
# read EOF part-way through the migration. See bootstrap/cleanup.sh for the
# same change.
terraform init -upgrade -migrate-state -force-copy


echo -e "\e[33mDeploying Shard Schema...\e[0m"
./deploy_shard_schema.sh


# The five exports that used to sit here (az '[0]' lookups plus a hardcoded
# database name, and no SQL_PASSWORD for the program that required one) now live
# in db_sharding.sh, which sources every value from `terraform output` and lets
# the app fetch its credential from Key Vault. Runs after the backend migration
# above, so the outputs it reads resolve against the migrated state.

echo -e "\e[33mInitializing Shard Map Manager...\e[0m"

./db_sharding.sh


echo -e "\e[33mExecuting vmconfig.sh...\e[0m"

./vm-config.sh


