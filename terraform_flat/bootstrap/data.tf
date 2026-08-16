# =============================================================================
# DATA SOURCES
# -----------------------------------------------------------------------------
# These replace the four commands env.conf executed at *source* time — a design
# that made every script's behaviour depend on the shell environment rather than
# on declared inputs, and that failed outright when `az vm list-ip-addresses`
# was called for a VM that did not exist yet (env.conf:72-76).
# =============================================================================

# Tenant ID, subscription ID and the object ID of whoever is running Terraform.
# Replaces env.conf's `az ad signed-in-user show --query id`.
data "azurerm_client_config" "current" {}

# The public IP Terraform is running from. Replaces env.conf's
# `curl -4 -s https://api.ipify.org`. Every NSG rule, the Key Vault and storage
# IP allowlists, and the SQL server firewall rule are scoped to this single
# address — the estate is never opened to 0.0.0.0/0.
data "http" "client_ip" {
  url = "https://api.ipify.org"
}

# -----------------------------------------------------------------------------
# Shared Access Signature for the DP-300 lab archive
# -----------------------------------------------------------------------------
# Replaces vm-config.sh:76-93, which shelled out to `az storage account keys list`
# + GNU/BSD `date` arithmetic + `az storage blob generate-sas`.
#
# WHY time_rotating AND NOT timestamp():
#   The obvious `start = timestamp()` recomputes on every plan, so the SAS — and
#   therefore any output derived from it — shows a diff on every single run, which
#   trains reviewers to ignore diffs. time_rotating pins the window to a stored
#   value and advances it exactly once per rotation period, so the SAS is stable
#   between rotations and still never goes stale. The modular root's
#   terraform/modules/vm/data.tf has the timestamp() problem; this root does not.
#
# This data source performs NO network call: the SAS is computed locally from the
# account key. That matters because the storage account is firewalled to Deny by
# the time outputs are read.
resource "time_rotating" "lab_sas_window" {
  rotation_hours = var.lab_blob_sas_hours
}

data "azurerm_storage_account_blob_container_sas" "lab_archive" {
  connection_string = azurerm_storage_account.bootstrap.primary_connection_string
  container_name    = azurerm_storage_container.containers["lab-resources"].name
  https_only        = true

  start  = time_rotating.lab_sas_window.rfc3339
  expiry = time_rotating.lab_sas_window.rotation_rfc3339

  # Matches vm-config.sh's `--permissions rw`. The Windows play uses win_get_url
  # and the RHEL play uses get_url, so read is what is actually exercised; write
  # is preserved from the original for parity.
  permissions {
    read   = true
    write  = true
    add    = false
    create = false
    delete = false
    list   = false
  }
}

# -----------------------------------------------------------------------------
# Shared Access Signature for the database backup container
# -----------------------------------------------------------------------------
# Consumed by terraform_flat/restore_databases.sh as the SECRET of a SQL Server
# credential, so that both Windows nodes can RESTORE ... FROM URL straight out of
# Blob Storage instead of streaming a 121 MB .bak over the Ansible connection.
#
# WHY SAS AND NOT THE ACCOUNT KEY: the credential type decides the blob type the
# engine expects. Microsoft's "SQL Server backup to URL" article states it flatly
# -- "If the storage key is used in the credential, page blob is used; if the
# Shared Access Signature is used, block blob is used." storage.tf uploads these
# with type = "Block", so an account-key credential would look for page blobs that
# are not there. SAS is the only credential that can read what we upload.
#
# PERMISSIONS ARE rwdl, NOT THE read+list THIS BLOCK ORIGINALLY CARRIED.
#
# The instinct that this container is only a restore SOURCE, so a read-only token
# is enough, is wrong -- and it cost a debugging session to establish. With
# sp=rl the .bak was readable by curl from the VM, yet both RESTORE HEADERONLY
# and RESTORE FILELISTONLY failed on every instance with:
#
#   Msg 3201 ... Cannot open backup device '<url>'.
#   Operating system error 13(The data is invalid.)
#
# The SQL error log named the failing component: BackupDiskFile::OpenMedia. The
# engine's device-open path is shared between BACKUP and RESTORE and needs more
# than read, so Azure rejects the request and the engine surfaces it as the
# generic "data is invalid" rather than a permissions error -- which is what
# makes this failure so hard to read. Widening to rwdl fixed it immediately.
#
# rwdl is also what every Microsoft example for this feature mints: the
# PowerShell sample in "SQL Server backup to URL" and the stored access policy in
# the Azure Blob tutorial both use rwld.
#
# The exposure is bounded: container-scoped, https-only, and time-boxed to the
# rotation window below -- the same grant the lab_archive SAS above already has.
#
# Reuses time_rotating.lab_sas_window rather than declaring a second rotator --
# one window for both SASs keeps the rotation story single-valued, and the
# comment above explains why a rotator beats timestamp().
#
# Like its sibling, this performs NO network call: the SAS is computed locally
# from the account key.
data "azurerm_storage_account_blob_container_sas" "backups" {
  connection_string = azurerm_storage_account.bootstrap.primary_connection_string
  container_name    = azurerm_storage_container.containers["backups"].name
  https_only        = true

  start  = time_rotating.lab_sas_window.rfc3339
  expiry = time_rotating.lab_sas_window.rotation_rfc3339

  permissions {
    read   = true
    write  = true
    add    = false
    create = false
    delete = true
    list   = true
  }
}


# -----------------------------------------------------------------------------
# SAS for the `data` container (SQL Server .mdf files)
# -----------------------------------------------------------------------------
# Lowercase throughout -- container name, block label and output name all read
# "data", so there is one word to follow from storage.tf to the credential the
# script creates. Azure requires the container name to be lowercase anyway
# (valid DNS label), and the sibling labels above are lowercase too.
#
# Same rwdl permission set as the backups token above, and for the same reason
# documented there -- the engine's device-open path needs more than read, and a
# read-only token fails as "Operating system error 13 (The data is invalid.)".
data "azurerm_storage_account_blob_container_sas" "data" {
  connection_string = azurerm_storage_account.bootstrap.primary_connection_string
  container_name    = azurerm_storage_container.containers["data"].name
  https_only        = true

  start  = time_rotating.lab_sas_window.rfc3339
  expiry = time_rotating.lab_sas_window.rotation_rfc3339

  permissions {
    read   = true
    write  = true
    add    = false
    create = false
    delete = true
    list   = true
  }
}


# -----------------------------------------------------------------------------
# SAS for the `log` container (SQL Server .ldf files)
# -----------------------------------------------------------------------------
# Mirrors the `data` block above exactly; see it for why everything is lowercase
# and why the permissions are rwdl.
data "azurerm_storage_account_blob_container_sas" "log" {
  connection_string = azurerm_storage_account.bootstrap.primary_connection_string
  container_name    = azurerm_storage_container.containers["log"].name
  https_only        = true

  start  = time_rotating.lab_sas_window.rfc3339
  expiry = time_rotating.lab_sas_window.rotation_rfc3339

  permissions {
    read   = true
    write  = true
    add    = false
    create = false
    delete = true
    list   = true
  }
}
