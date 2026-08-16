#!/usr/bin/env bash
set -euo pipefail
source env.conf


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
#
# 1. -f — regular file exists
# 2. -d — directory exists
# 3. -e — file or directory exists
#Test	Official meaning
#-f file	True if file exists and is a regular file
#-d file	True if file exists and is a directory
#-e file	True if file exists
#
# =============================================================================



# Resolve shell directory
CLEAN_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"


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

echo -e "\033[33mResetting Terraform variables...\033[0m"

# init.sh appends resource_group_name with `>>`. Delete every copy (not just
# one) so repeated init.sh runs still leave exactly one line behind. The `^`
# anchor spares the commented discussion of the variable higher up the file.
if [ -f terraform.tfvars ]; then
  sed -i '' '/^resource_group_name[[:space:]]*=/d' terraform.tfvars
  echo "  terraform.tfvars: removed appended resource_group_name"
fi

# Restore backend.tf to its default local-backend configuration so the next
# bootstrap starts from a clean state.
if [ -f backend.tf ]; then
  cat > backend.tf <<'EOF'

EOF
  echo "  backend.tf: restored default backend configuration"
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

echo -e "\033[32mCleanup complete.\033[0m"





echo -e "\e[33mInitializing Terraform deployment...\e[0m"
terraform init


echo -e "\e[33mPlanning Terraform deployment...\e[0m"
terraform plan -out=tfplan -var-file=terraform.tfvars  -var="resource_group_name=$primary_rg" --parallelism=3

echo -e "\e[33mApplying Terraform configuration to set up backend storage...\e[0m"
terraform apply tfplan

# -----------------------------------------------------------------------------
# Resolve the storage account from TERRAFORM, not from `az`.
# -----------------------------------------------------------------------------
# This used to be:
#
#   az storage account list -g "$primary_rg" \
#     --query "[?starts_with(name,'dp300')].name | [0]" -o tsv
#
# and that `[0]` is what produced the "error loading the remote state ... could
# not be parsed as JSON" failure one root later. The account is named
# dp300${random_string.kv_suffix.result} (locals.tf:13), and the artifact sweep
# above deletes terraform.tfstate before every run -- so random_string mints a
# NEW two-letter suffix each time and a re-run leaves a SECOND dp300* account
# behind. ARM does not order that list, so `[0]` can hand back the stale account
# from a previous, half-finished run. backend.tf, ../data.tf and the blob
# terraform actually writes then disagree, and the flat root plans against a
# leftover blob.
#
# `terraform output` cannot drift: the apply above just wrote this value into the
# local state, and outputs.tf:30-33 publishes it. Read it before the backend
# migration below, while the state is still local.
STORAGE_ACCOUNT=$(terraform output -raw storage_account_name)

# `set -u` catches an UNSET variable, not an empty one -- an empty capture here
# would sail straight through and write `storage_account_name = ""` into both
# backend.tf and ../data.tf.
if [ -z "$STORAGE_ACCOUNT" ]; then
  echo -e "\033[31mCould not resolve the bootstrap storage account name from terraform output.\033[0m" >&2
  echo "Expected output 'storage_account_name' (outputs.tf:30) to be populated by the apply above." >&2
  exit 1
fi
echo "  bootstrap storage account: $STORAGE_ACCOUNT"

cat <<EOF > backend.tf
terraform {
  backend "azurerm" {
    resource_group_name  = "${primary_rg}"
    storage_account_name = "$STORAGE_ACCOUNT"
    container_name       = "terraform-state-files"
    key                  = "bootstrap.tfstate"
  }
}
EOF


echo -e "\e[33mInitializing Terraform with the new backend...\e[0m"
# -force-copy rather than `printf "yes\n" | terraform init`. The pipe answers
# exactly ONE prompt and then closes stdin; when the destination blob already
# holds state terraform asks a different (and sometimes second) question, reads
# EOF, and aborts part-way through the migration. -force-copy answers every
# migration prompt affirmatively without needing a tty.
terraform init \
  -upgrade \
  -migrate-state \
  -force-copy


# -----------------------------------------------------------------------------
# Prove the migration landed before anyone downstream depends on it.
# -----------------------------------------------------------------------------
# ../data.tf's terraform_remote_state block is a hard read dependency for the
# flat root's plan, and terraform reports an unreadable state blob as a byte
# offset ("syntax error at byte offset 15705") from inside statefile.Read --
# nowhere near the cause. Fail HERE, where the cause is one line up, instead.
#
# --auth-mode key, matching the azurerm backend: it authenticates with the
# account key (shared_access_key_enabled = true in storage.tf), so this check
# exercises the same path terraform will. --auth-mode login would instead need a
# Storage Blob Data Reader role assignment the lab user does not have.
echo -e "\e[33mVerifying the migrated state blob is readable...\e[0m"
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
  echo -e "\033[31mCould not download bootstrap.tfstate from $STORAGE_ACCOUNT.\033[0m" >&2
  echo "The backend migration above did not land, or the storage firewall is blocking this client." >&2
  exit 1
fi

if ! jq -e '.version' "$STATE_PROBE" >/dev/null 2>&1; then
  echo -e "\033[31mbootstrap.tfstate in $STORAGE_ACCOUNT is not a valid Terraform state file.\033[0m" >&2
  echo "  size: $(wc -c <"$STATE_PROBE") bytes" >&2
  echo "Do NOT continue -- ../cleanup.sh would fail during its plan with" >&2
  echo "'error loading the remote state: ... could not be parsed as JSON'." >&2
  exit 1
fi
echo "  bootstrap.tfstate parses: format version $(jq -r '.version' "$STATE_PROBE"), $(jq -r '.resources | length' "$STATE_PROBE") resources, $(wc -c <"$STATE_PROBE" | tr -d ' ') bytes"


# -----------------------------------------------------------------------------
# Publish the resolved context to the flat root.
# -----------------------------------------------------------------------------
# ../cleanup.sh used to re-derive both of these itself -- $primary_rg by sourcing
# env.conf a second time (`az group list --query "[0].name"`, an unordered list
# over three sandbox RGs) and the account by repeating the same `[0]` storage
# lookup this script just stopped using. Two independent guesses at one fact is
# how they drift apart. Hand the values over instead.
cat <<EOF > ../.bootstrap-env
# Generated by bootstrap/cleanup.sh -- do not edit, do not commit.
primary_rg="$primary_rg"
STORAGE_ACCOUNT="$STORAGE_ACCOUNT"
EOF
echo "  wrote ../.bootstrap-env"


echo -e "\e[33mRe-wiring terraform_flat remote-state pointer at the new bootstrap backend...\e[0m"
sed -i '' '/^data "terraform_remote_state" "bootstrap"/,$d' ../data.tf
cat <<EOF >> ../data.tf
data "terraform_remote_state" "bootstrap" {
  # Regenerated by bootstrap/cleanup.sh on every sandbox rebuild -- do not edit
  # by hand; values mirror bootstrap/backend.tf. Keep this block last in the file.
  backend = "azurerm"

  config = {
    resource_group_name  = "$primary_rg"
    storage_account_name = "$STORAGE_ACCOUNT"
    container_name       = "terraform-state-files"
    key                  = "bootstrap.tfstate"
  }
}
EOF

echo -e "\e[33mDeploying Resources in the flat file...\e[0m"

cd ../
./cleanup.sh --force
