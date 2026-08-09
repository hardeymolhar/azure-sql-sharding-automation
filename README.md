# Azure SQL Sharding Automation

Automated deployment of a horizontally sharded **Azure SQL Database** estate — five shard
databases plus a Shard Map Manager routing catalog on one logical server — provisioned with
Terraform, bootstrapped with the Elastic Database Client Library (.NET), and schema-deployed
at scale with `sqlcmd` over an Entra access token. Credentials come from Azure Key Vault, not
the operator's environment.

## Where to read

| Document | What it covers |
|---|---|
| [`terraform_flat/README.md`](terraform_flat/README.md) | The build, phase by phase: architecture, decision records, verification evidence (screenshots + recordings) |
| [`docs/database-sharding.md`](docs/database-sharding.md) | The full sharding deep-dive: shard-key design, list-map routing, Key Vault credential path, running Phases 1–2 |

## Run order

```bash
az login

# 1. Bootstrap root — remote-state storage + lab-archive upload. Not optional:
#    the main root reads this state via terraform_remote_state and plan FAILS
#    without it (see terraform_flat/data.tf for the full rationale).
cd terraform_flat/bootstrap && ./cleanup.sh

# 2. Main root — the full estate (VNet, Key Vault + CMKs, VMs, Azure SQL,
#    shard databases + catalog, monitoring). cleanup.sh chains into the shard
#    map bootstrap (db_sharding.sh) and VM configuration (vm-config.sh).
cd .. && ./cleanup.sh

# 3. Shard schema — idempotent DDL across every shard via sqlcmd + Entra token.
./deploy_shard_schema.sh
```

`vm-config.sh` regenerates the repo-root `inventory.ini` from `terraform output` and runs the
five Ansible playbooks (RHEL disks/packages, Windows disks, SQL Server on RHEL and Windows).
The committed [`inventory.ini.example`](inventory.ini.example) shows its shape; the real file
carries the live admin password and is gitignored.

## Prerequisites

- `terraform`, `az` (logged in), `ansible`, `.NET SDK`, `jq`, `sqlcmd` (mssql-tools18)
- An SSH keypair at the path set by `ssh_public_key_path`/`ssh_private_key_path`
  (see [`terraform_flat/terraform.tfvars.example`](terraform_flat/terraform.tfvars.example) —
  copy to `terraform.tfvars` and set `admin_password` before applying)
- `ansible-galaxy collection install -r ansible/requirements.yml`

> **Sandbox note.** Built in a time-boxed, identity-restricted Azure sandbox. The bootstrap
> remote-state pointers in `terraform_flat/data.tf` name that sandbox's resource group and
> storage account — repoint them (and `backend.tf`) at your own bootstrap before applying.
