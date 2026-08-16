# =============================================================================
# OUTPUTS — the contract this root publishes to terraform_flat/
# -----------------------------------------------------------------------------
# This root owns every storage resource in the estate. The flat root one level up
# owns none of them, but its outputs.tf still has to report the account, the
# containers and the lab archive to vm-config.sh and both Ansible plays.
#
# Terraform roots cannot reference each other's managed resources, so everything
# the flat root needs has to leave here as an OUTPUT and be read back through
# `data "terraform_remote_state" "bootstrap"` (see terraform_flat/data.tf). An
# output that is missing here is a "Reference to undeclared resource" error there
# — which is exactly how this file came to be incomplete.
#
# Anything added below is part of a published interface. Renaming an output is a
# breaking change for the flat root and for `terraform output -raw` in
# vm-config.sh; add a new one instead.
# =============================================================================

# -----------------------------------------------------------------------------
# Storage account
# -----------------------------------------------------------------------------

output "storage_account_id" {
  description = "Storage account resource ID."
  value       = azurerm_storage_account.bootstrap.id
}

output "storage_account_name" {
  description = "Storage account name. Globally unique; generated as dp300<suffix> by locals.tf."
  value       = azurerm_storage_account.bootstrap.name
}

output "primary_blob_endpoint" {
  description = "Blob service endpoint, e.g. https://dp300xx.blob.core.windows.net/."
  value       = azurerm_storage_account.bootstrap.primary_blob_endpoint
}

output "primary_connection_string" {
  description = "Account connection string, for tooling that authenticates with the account key rather than Entra ID."
  value       = azurerm_storage_account.bootstrap.primary_connection_string
  sensitive   = true
}

# -----------------------------------------------------------------------------
# Containers
# -----------------------------------------------------------------------------
# Maps keyed by the for_each key, which is also the container name:
#   terraform-state-files, lab-resources, xevents, backups
#
# Published as maps rather than four scalar outputs so that adding a container to
# the for_each set in storage.tf needs no change here and no change downstream.
# The flat root indexes them by name — container_names["backups"].

output "container_names" {
  description = "Container names keyed by purpose. Keys: terraform-state-files, lab-resources, xevents, backups."
  value       = { for k, c in azurerm_storage_container.containers : k => c.name }
}

output "container_ids" {
  description = "Container resource IDs keyed by purpose. Needed by anything declaring a blob against a container this root owns."
  value       = { for k, c in azurerm_storage_container.containers : k => c.id }
}

# -----------------------------------------------------------------------------
# DP-300 lab archive
# -----------------------------------------------------------------------------

output "lab_archive_uploaded" {
  description = "Whether the DP-300 lab archive was present locally and uploaded. False on a checkout without docs/lab-files/."
  value       = local.lab_archive_available
}

output "lab_blob_url" {
  description = "Blob URL of the lab archive WITHOUT a SAS. Empty string when the archive was not uploaded."
  value       = try(azurerm_storage_blob.lab_archive[0].url, "")
}

output "lab_blob_sas_url" {
  description = <<-EOT
    Full HTTPS URL with SAS for the DP-300 lab archive. Replaces vm-config.sh's
    `az storage blob generate-sas`. The SAS window is pinned by time_rotating (see
    data.tf), so this value is stable between rotations instead of changing on
    every plan.

    Falls back to an EMPTY STRING, not null, when the archive was not uploaded:
    `terraform output -raw` errors on a null value, which under `set -euo pipefail`
    would kill vm-config.sh on any checkout without docs/lab-files/. An empty
    string lets the run continue and the playbook skip the download — the same
    outcome the original script had when SAS generation produced nothing.
  EOT
  value       = try("${azurerm_storage_blob.lab_archive[0].url}${data.azurerm_storage_account_blob_container_sas.lab_archive.sas}", "")
  sensitive   = true
}

# -----------------------------------------------------------------------------
# Database backups
# -----------------------------------------------------------------------------

output "backups_container_sas_token" {
  description = <<-EOT
    Read+list SAS token for the `backups` container, used as the SECRET of the
    SQL Server credential that restore_databases.sh creates on both Windows nodes.

    This is a bare TOKEN, not a URL, and unlike lab_blob_sas_url it is NOT joined
    to a blob: a SQL Server SAS credential is scoped to the container, and its
    NAME must equal the container URL exactly. The consumer builds that URL itself.

    The token arrives with a leading `?`. Consumers must strip it -- SQL Server
    fails a `?`-prefixed secret with "Operating system error 50 (The request is
    not supported.)", which reads like a network fault rather than a bad secret.
  EOT
  value       = data.azurerm_storage_account_blob_container_sas.backups.sas
  sensitive   = true
}

# -----------------------------------------------------------------------------
# Database data and log containers
# -----------------------------------------------------------------------------
# Same contract as backups_container_sas_token above: a bare TOKEN, not a URL,
# still carrying its leading `?`. Each is the SECRET of a SQL Server credential
# whose NAME is that container's URL -- one credential per container, because the
# engine matches credential name to URL by exact string.
#
# create_blob_credentials.sh is the consumer. It creates all three credentials on
# both Windows nodes and restores nothing.

output "data_container_sas_token" {
  description = <<-EOT
    rwdl SAS token for the `data` container (SQL Server .mdf files), used as the
    SECRET of the SQL Server credential create_blob_credentials.sh creates on both
    Windows nodes.

    This is a bare TOKEN, not a URL, and unlike lab_blob_sas_url it is NOT joined
    to a blob: a SQL Server SAS credential is scoped to the container, and its
    NAME must equal the container URL exactly. The consumer builds that URL itself.

    The token arrives with a leading `?`. Consumers must strip it -- SQL Server
    fails a `?`-prefixed secret with "Operating system error 50 (The request is
    not supported.)", which reads like a network fault rather than a bad secret.
  EOT
  value       = data.azurerm_storage_account_blob_container_sas.data.sas
  sensitive   = true
}


output "log_container_sas_token" {
  description = <<-EOT
    rwdl SAS token for the `log` container (SQL Server .ldf files), used as the
    SECRET of the SQL Server credential create_blob_credentials.sh creates on both
    Windows nodes.

    This is a bare TOKEN, not a URL, and unlike lab_blob_sas_url it is NOT joined
    to a blob: a SQL Server SAS credential is scoped to the container, and its
    NAME must equal the container URL exactly. The consumer builds that URL itself.

    The token arrives with a leading `?`. Consumers must strip it -- SQL Server
    fails a `?`-prefixed secret with "Operating system error 50 (The request is
    not supported.)", which reads like a network fault rather than a bad secret.
  EOT
  value       = data.azurerm_storage_account_blob_container_sas.log.sas
  sensitive   = true
}

