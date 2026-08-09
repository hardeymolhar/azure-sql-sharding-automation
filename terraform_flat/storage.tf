# =============================================================================
# STORAGE — replaces storage.sh (db-deploy.sh STEP 2)
# -----------------------------------------------------------------------------
# THE CENTRAL PROBLEM THIS FILE SOLVES
#
# storage.sh creates the account OPEN (--default-action Allow, storage.sh:38),
# does all its data-plane work through that open window (containers, a 119 MB blob
# upload, a stored access policy), then LOCKS IT DOWN at the very end
# (--default-action Deny, storage.sh:337-343). Between those two states it relies
# on a bare `sleep 60` (storage.sh:89) to hope the firewall change has propagated.
#
# A sleep is not a dependency. Here the same sequence is expressed as a real edge
# in Terraform's graph:
#
#   azurerm_storage_account          (no network_rules block -> born Allow)
#     -> azurerm_storage_container   (data plane, needs the open window)
#     -> azurerm_storage_blob        (data plane, 119 MB upload)
#     -> terraform_data.xevent_policy (data plane, CLI shim)
#     -> azurerm_storage_account_network_rules  (Deny — closes the window)
#
# The lockdown resource physically cannot run before its depends_on completes, so
# the race the sleep was papering over cannot occur.
#
# This is only expressible because azurerm_storage_account_network_rules is a
# SEPARATE resource that is mutually exclusive with an inline network_rules{}
# block. Adding network_rules{} to the account below would deadlock the graph:
# the account would be born Deny and the data-plane resources could never reach it.
# =============================================================================

resource "azurerm_storage_account" "main" {
  name                = var.storage_account_name
  resource_group_name = var.resource_group_name
  location            = var.location

  account_tier             = "Standard"
  account_replication_type = "LRS"
  account_kind             = "StorageV2"

  https_traffic_only_enabled      = true
  min_tls_version                 = "TLS1_2"
  allow_nested_items_to_be_public = false
  public_network_access_enabled   = true

  # Load-bearing, not incidental. azurerm_storage_container, azurerm_storage_blob
  # and data.azurerm_storage_account_blob_container_sas all authenticate with the
  # account key, and primary_connection_string is empty without it. Disabling this
  # would break the lab-archive SAS that both Ansible plays depend on.
  shared_access_key_enabled = true

  # storage.sh:251-254 and :288-292, applied declaratively rather than as two
  # separate `blob-service-properties update` calls guarded by `show` queries.
  blob_properties {
    versioning_enabled = true

    delete_retention_policy {
      days = var.blob_soft_delete_days
    }
  }

  # DELIBERATELY NO network_rules{} BLOCK — see the header. The account is born
  # with Azure's default (Allow) so data-plane provisioning can complete, and
  # azurerm_storage_account_network_rules.lockdown below closes it afterwards.

  tags = var.tags
}

# -----------------------------------------------------------------------------
# Containers
# -----------------------------------------------------------------------------

# SQL backups and the DP-300 lab archive.
resource "azurerm_storage_container" "backups" {
  name                  = var.backup_container_name
  storage_account_id    = azurerm_storage_account.main.id
  container_access_type = "private"
}

# Extended Events target. The XEvent session inside SQL Server writes trace files
# here via a database-scoped credential backed by the stored access policy below.
resource "azurerm_storage_container" "xevents" {
  name                  = var.xevent_container_name
  storage_account_id    = azurerm_storage_account.main.id
  container_access_type = "private"
}

resource "azurerm_storage_container" "tfstate" {
  name                  = "tfstate"
  storage_account_id    = azurerm_storage_account.main.id
  container_access_type = "private"
}

# -----------------------------------------------------------------------------
# DP-300 lab archive
# -----------------------------------------------------------------------------
# ~119 MB, and docs/lab-files/ is gitignored — so the file is present on the
# author's machine and absent in CI and on a fresh clone. The fileexists() guard
# is what keeps this root plannable everywhere: without it, `terraform plan` hard
# fails anywhere the archive is missing, which would make the verification gate
# unrunnable in CI.
#
# NOTE the idiom mismatch, which is a provider constraint and not an oversight:
# azurerm_storage_container above takes storage_account_id (the modern form),
# but azurerm_storage_blob in 4.75.0 still REQUIRES storage_account_name +
# storage_container_name. Do not "fix" this to match its sibling.
resource "azurerm_storage_blob" "lab_archive" {
  count = local.lab_archive_available ? 1 : 0

  name                   = local.lab_blob_name
  storage_account_name   = azurerm_storage_account.main.name
  storage_container_name = azurerm_storage_container.backups.name
  type                   = "Block"
  source                 = var.lab_archive_path

  # Without content_md5 Terraform only diffs the source *path* string, so replacing
  # the archive with a different file of the same name would never re-upload. The
  # cost is hashing 119 MB on each plan.
  content_md5 = filemd5(var.lab_archive_path)

  # The provider default of 30 minutes is tight for 119 MB on a domestic uplink.
  timeouts {
    create = "60m"
  }
}

# -----------------------------------------------------------------------------
# XEvent stored access policy — ESCAPE HATCH
# -----------------------------------------------------------------------------
# GAP: azurerm 4.75.0 has NO resource for a storage container stored access
# policy. Verified by enumerating every resource schema in the provider binary,
# not inferred from documentation.
#
# Why this matters enough to shim rather than drop: an ad-hoc SAS cannot be
# revoked once issued, whereas a SAS derived from a stored access policy is
# revoked the moment the policy is deleted or its expiry is moved. The XEvent
# database-scoped credential is long-lived, so revocability is the whole point.
#
# What you are buying with terraform_data + local-exec, stated honestly:
#   - ordering IS graph-managed (it runs after the container, before the lockdown)
#   - the policy is NOT in state, so Terraform will never detect drift on it
#   - it requires `az` on PATH and an active `az login`
#   - `terraform destroy` does not remove it explicitly; it dies with the container
#
# triggers_replace keeps it from re-running on every apply — only a change to one
# of these five values re-executes the command.
resource "terraform_data" "xevent_stored_access_policy" {
  count = var.enable_cli_shims ? 1 : 0

  triggers_replace = [
    azurerm_storage_account.main.name,
    azurerm_storage_container.xevents.name,
    var.xevent_policy_name,
    var.xevent_policy_expiry,
    "racwdl",
  ]

  provisioner "local-exec" {
    command = <<-EOT
      az storage container policy create \
        --account-name "${azurerm_storage_account.main.name}" \
        --container-name "${azurerm_storage_container.xevents.name}" \
        --name "${var.xevent_policy_name}" \
        --permissions racwdl \
        --expiry "${var.xevent_policy_expiry}" \
        --account-key "${azurerm_storage_account.main.primary_access_key}" \
        --output none
    EOT
  }

  depends_on = [azurerm_storage_container.xevents]
}

# -----------------------------------------------------------------------------
# FIREWALL LOCKDOWN — the final step, exactly as in storage.sh:337-343
# -----------------------------------------------------------------------------
# End state: public network access stays Enabled, but the account is reachable
# only from the client IP, the two workload subnets, and trusted Azure services.
# "Reachable but firewalled" rather than "unreachable" — the SQL auditing and
# XEvent paths need AzureServices bypass.
#
# OPERATIONAL HAZARD worth knowing before you hit it: once this applies, a later
# `terraform apply` from a DIFFERENT client IP fails while refreshing the
# container/blob resources, because the provider's data-plane read is now blocked.
# The failure is in the refresh, not in a resource definition. Rescue:
#
#   terraform apply -var=storage_default_action=Allow   # reopen
#   terraform apply                                     # re-lock from the new IP
resource "azurerm_storage_account_network_rules" "lockdown" {
  storage_account_id = azurerm_storage_account.main.id

  default_action = var.storage_default_action
  bypass         = ["AzureServices"]
  ip_rules       = [local.client_ip]

  # Both subnets, matching storage.sh:201-219 — including azurerm_subnet.win,
  # which has no NICs in it today but is granted access for parity with the script.
  virtual_network_subnet_ids = [
    azurerm_subnet.main.id,
    azurerm_subnet.win.id,
  ]

  # This is the edge that replaces `sleep 60`. Every data-plane operation must
  # complete before the window closes.
  depends_on = [
    azurerm_storage_container.backups,
    azurerm_storage_container.xevents,
    azurerm_storage_blob.lab_archive,
    terraform_data.xevent_stored_access_policy,
  ]
}
