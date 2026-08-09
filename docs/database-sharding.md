

# Phase 1 — Standing Up the Shard Map Manager

> Part 1 of a hands-on build: horizontally scaling an Azure SQL banking ledger across five shard databases.

---

## Project objective

Build a working, horizontally sharded Azure SQL Database environment for a multi-tenant banking ledger, using the common production pattern of **one Azure SQL logical server hosting multiple shard databases**. This is intra-server sharding, not sharding by spreading databases across different SQL servers. The goal is to document the architectural reasoning at every step — not just the commands.

The finished system will:

- Distribute customer transaction data across **five Azure SQL databases on the same logical server** instead of one database
- Route each query to the correct database automatically, using the customer ID
- Support adding capacity by adding databases, not by buying a bigger one
- Run entirely on the **Basic tier**, proving the pattern works without premium spend

**Why this project exists.** Vertical scaling — buying more vCores — eventually stops working. A single Azure SQL database has one primary replica, and every write in the system funnels through it. When write throughput hits that ceiling, sharding adds capacity by adding databases, each with its own primary. This project keeps those databases under one logical SQL server because that is the simpler and common production starting point: one server-level management boundary, multiple database-level write primaries, and no extra cross-server routing complexity until the workload actually needs it.

---

# Project Architecture

## The scenario

A multi-tenant banking platform serving business customers. Each customer has accounts; each account generates transactions. The ledger table grows continuously and is write-dominated.

| Requirement | Design consequence |
|---|---|
| High sustained write throughput | Rules out single-database scaling — need multiple write primaries |
| ~90% of queries filter by customer | A customer-keyed shard key means most queries touch exactly one shard |
| Per-customer independent restore | Each shard is a separate database with its own backup chain |
| Constrained budget / permissions | Basic tier only — 5 DTU, 2 GB per database |

---

## Architecture at a glance

```
                    Application
                         |
                         | 1. "I need customer 1001"
                         v
              ┌─────────────────────┐
              │  Shard Map Manager  │   demo-db-smm
              │  (routing catalog)  │   Basic, 2 GB
              └─────────────────────┘
                         |
                         | 2. "That's on shard-00"
                         v
    ┌────────┬────────┬────────┬────────┬────────┐
    │shard-00│shard-01│shard-02│shard-03│shard-04│
    │  2 GB  │  2 GB  │  2 GB  │  2 GB  │  2 GB  │
    └────────┴────────┴────────┴────────┴────────┘
              All on sqlserver-stg-ind-49
```

```mermaid
flowchart LR

    P0["<b>1. Create</b><br/>Terraform builds<br/>6 databases"]
    P1["<b>2. Set up routing</b><br/>Build the directory<br/>that finds customers"]
    P2["<b>3. Add tables</b><br/>Same tables copied<br/>to all 5 databases"]
    P3["<b>4. Assign customers</b><br/>Each customer given<br/>a home database"]
    P4["<b>5. Go live</b><br/>App looks up customer,<br/>connects to their database"]

    P0 --> P1 --> P2 --> P3 --> P4

    subgraph RESULT["What you end up with"]
        direction LR
        DIR["<b>Directory</b><br/>demo-db-smm<br/><br/>Customer 1001 → DB 1<br/>Customer 1002 → DB 3"]
        DIR --> DB1["<b>Database 1</b>"]
        DIR --> DB2["<b>Database 2</b>"]
        DIR --> DB3["<b>Database 3</b>"]
        DIR --> DB4["<b>Database 4</b>"]
        DIR --> DB5["<b>Database 5</b>"]
    end

    P4 --> RESULT

    classDef step fill:#1f3a5f,stroke:#4a90d9,color:#e8f0fa
    classDef dir fill:#2d4a2b,stroke:#5fa85a,color:#e8f5e8
    classDef db fill:#3d3520,stroke:#c9a227,color:#faf3e0

    class P0,P1,P2,P3,P4 step
    class DIR dir
    class DB1,DB2,DB3,DB4,DB5 db
```


Six databases total: five that hold data, one that holds the routing map.

![Azure portal: five shard databases plus the routing catalog, all Basic tier on one logical server](/docs/images/db-sharding.png)

*Captured from the Azure portal after `terraform apply`: `demo-db-shard-00` through `demo-db-shard-04` (the five shards), `demo-db-smm` (the routing catalog), and the original single `demo-db` — every one of them `Basic: 5 DTUs`, in Central India, on the one logical server `sqlserver-stg-ind-49`. This is the intra-server layout the diagrams above describe, actually running.*

---

## Phase 1 - Create the Shard Map Manager — a catalog database holding the routing map and register the five shard databases with it

**Create the Shard Map Manager — a catalog database holding the routing map and register the five shard databases with it.**

That is the entire scope. Phase 1 creates no application tables and moves no data. It builds the directory that later phases depend on.

### Why routing comes first

Routing comes first because the application needs one reliable answer before it can read or write data: **which database owns this customer?** In this design, that answer comes from the Shard Map Manager, a catalog database that acts as the source of truth for customer-to-database mappings.

The Shard Map Manager makes the shard set *reconfigurable*: moving a customer updates the catalog once, and every application instance reads the same routing answer.

### The mental model: it's an index

The shard map behaves exactly like a database index, one level up:

| Index | Shard map |
|---|---|
| Index key | Shard key (`CustomerId = 1001`) |
| Row locator | Shard location (`demo-db-shard-00`) |
| Index seek | Data-dependent routing |
| Buffer pool caching pages | Client library caching the map in memory |

You hand it a key, it returns a location. The difference is that the location is a *database on a server* rather than a page in a file.

---

## Key decisions and why

### Decision 1 — Shard key: `CustomerId`

The shard key determines which database a row lives in. It is the single most consequential choice in the project, and it is effectively permanent: changing it later means redistributing every row.

`CustomerId` was chosen against four criteria:

1. **High cardinality** — thousands of distinct values, so data spreads evenly. A key like `AccountType` (3 values) could never fill more than three shards.
2. **Matches the dominant query pattern** — ~90% of queries filter by customer, so those queries hit exactly one shard. A key misaligned with query patterns forces every read to fan out across all five databases.
3. **Even write distribution** — banking activity is spread across the customer base, so no single shard absorbs a disproportionate share of inserts.
4. **Aligns with the isolation requirement** — one customer's data lives entirely in one database, which is what makes per-customer restore possible.

**The anti-pattern deliberately avoided:** sharding on a timestamp or an auto-incrementing ID. Both are monotonically increasing, so every new row lands on whichever shard owns the current range. One shard runs hot while four sit idle — all the complexity of sharding, none of the benefit.

### Decision 2 — List map, not range map

| Map type | Maps | Best for |
|---|---|---|
| **List** | One key value → one shard | Discrete entities: customers, tenants, devices |
| Range | A span of values → one shard | Continuous values, typically dates |

Customers are discrete entities, so a list map is correct. It also gives finer control: any individual customer can be relocated to any shard without disturbing the others — the mechanism that resolves hot shards later.

### Decision 3 — Basic tier as a constraint, not a compromise

Basic caps at 5 DTU and 2 GB per database, with no scale-up option. That constraint is instructive rather than limiting:

- It makes vertical scaling genuinely unavailable, so sharding is the only path to more capacity — the real-world condition the pattern exists for
- Five shards give ~10 GB total capacity and 25 DTU aggregate throughput from databases costing roughly $5/month each
- Every sharding concept — routing, rebalancing, hot shards, capacity planning — behaves identically to premium tiers

The one design consequence: **shard count is driven by size, not compute.** With a 2 GB ceiling, capacity planning means watching storage, not DTU.

### Decision 4 — The bootstrap credential comes from Key Vault, not the environment

**Context.** The bootstrap has to authenticate to the catalog database before it can create anything, and it has to do so with **SQL authentication**. That constraint is not a preference: the Elastic Database Client Library builds its own `SqlConnection` objects internally from the connection string you hand `ShardMapManagerFactory`, so there is no seam to inject a token into. The Entra-token pattern used elsewhere in this repo — acquire an access token, assign it to `SqlConnection.AccessToken` — is unavailable here because the application never touches the connection object.

So a password must reach the process. The question is *how*.

**Decision.** The bootstrap program fetches the SQL admin password from **Azure Key Vault at startup**, using the operator's own Azure identity via `DefaultAzureCredential`. The password is never an environment variable, a command-line argument, or a file on disk.

**Rationale.** Terraform already writes this exact password to Key Vault as the secret `sql-admin-password`, and already grants the deploying identity `Get` on secrets. The secure path existed and was simply unused — the bootstrap was reading `SQL_PASSWORD` from the environment, a variable **nothing in the repository ever set**, so every run began with a human pasting the SQL admin password into a terminal.

**Alternatives considered:**

| Approach | Why rejected |
|---|---|
| `export SQL_PASSWORD=...` before the run *(the previous behaviour)* | The password lands in `~/.zsh_history`, in the environment of every child process the shell spawns, and in `ps -e` output. It also has no single source of truth — the value in the operator's shell can silently drift from the one the server was created with. |
| `az keyvault secret show` in the shell, then export | Reads from the right place, but immediately puts the plaintext back into the process environment. It moves the fetch without removing the exposure. |
| Entra-only authentication, no password at all | Genuinely better — but not reachable from here. The client library owns connection construction, so there is nowhere to supply a token. This becomes possible only if the bootstrap stops using the library's factory. |
| Managed identity instead of the interactive identity | Requires a role assignment or access policy for a separate principal. The sandbox is identity-restricted and cannot grant RBAC roles to other identities, which is why the vault runs on the access-policy model to begin with. |

**Consequences.** Gained: the SQL admin password no longer exists anywhere in the operator's shell, and the value used is by construction the one Terraform provisioned. Sacrificed: the bootstrap now has two runtime dependencies it did not have before — an unexpired `az login`, and Key Vault data-plane reachability from the machine running it. Accepted risk: the vault denies traffic by default and permits only the public IP captured at `terraform apply` time, so **a changed IP breaks the bootstrap with a 403** even though nothing about the identity changed. That is the single most likely failure mode, and the program prints the specific remedy when it sees a 403 rather than surfacing a bare exception.

**Operational impact.** The bootstrap is now a script — [`terraform_flat/db_sharding.sh`](../terraform_flat/db_sharding.sh) — rather than an undocumented sequence a human performs. It sources every value from `terraform output`, so there is nothing to keep in sync by hand, and it is safe to re-run because every step in the program is try-get-then-create. See **Running Phase 1** below.

### A mistake worth recording: the credential that leaked anyway

The first version of the bootstrap ended by printing a "Next Steps" block containing the catalog connection string, so the next phase could copy it. That connection string embedded the password, which meant **every run wrote the SQL admin password to stdout** — and into the log of the deploy script that called it.

- **Root cause.** A connection string was treated as a *display artifact* — a convenient thing to hand the reader — when it is a *credential*. The two roles were never separated, so making it useful to print automatically made it unsafe to print.
- **Why it mattered more after this change, not less.** Sourcing the password from Key Vault while still echoing it to the console would have been purely cosmetic security: the secret would travel a safer path and then be published at the end of it. Fixing the print was not an optional extra to this work; without it the work has no effect.
- **The guardrail.** Anything printed is built through the *same* connection-string helper with a placeholder in the password position, rather than by redacting the real string after the fact. Redaction can be forgotten or defeated by a formatting change; a string constructed without the secret cannot leak it. The output now reads `Password=<from Key Vault secret: sql-admin-password>`, which is also more useful — it tells the reader *where to get it*, not just that something was hidden.

### Decision 5 — Schema deployment uses sqlcmd + an Entra access token, not the .NET app

**Context.** Phase 2 needs to run a fixed, idempotent DDL script identically against five databases. `ShardingDemo` already exists and already authenticates to Azure SQL — but its `SqlConnection` is built and owned entirely inside the Elastic Database Client Library (Decision 4 already established there's no seam to inject anything beyond a password-bearing connection string), and it talks SQL auth to *one* database (the catalog), never Entra auth to *five* (the shards). Extending it would mean either bolting on a second, unrelated connection path, or hand-parsing `GO` batch separators inside C# — `GO` is a client-side sqlcmd/SSMS directive, not T-SQL, so `SqlClient` doesn't understand it natively.

**Decision.** Deploy schema with `sqlcmd` driven by a bash loop, authenticating with an Entra ID access token (`az account get-access-token` + `-G -P <token-file>`), not SQL login/password.

**Rationale.** `sqlcmd -i` understands `GO` batches natively. The repo already has this exact token-acquisition pattern proven working in `scripts/shell/test-env/identity.sh`, so this is reuse, not a new mechanism. It sidesteps Key Vault entirely: Decision 4 needed Key Vault only because the client library forces SQL auth; `sqlcmd` has no such constraint, so Phase 2 authenticates with the *same* `az login` session already used for every other operator action, no password anywhere in the chain, and no dependency on Key Vault's separate IP-allowlist. `terraform.tfvars`' `entra_admin_login`/`entra_admin_object_id` already point the SQL server's Entra admin at the applying identity's object ID (`database.tf`'s `azuread_administrator`, `locals.tf:70-71`'s `coalesce`), so the token this script fetches already carries full DDL rights on every database on the server — no additional grant needed.

**Alternatives considered:**

| Approach | Why rejected |
|---|---|
| Extend ShardingDemo to also run the DDL | The client library owns the SQL-auth connection; the DDL needs a second, unrelated connection path bolted onto a program built around one connection to one database, plus hand-parsed `GO` batches. |
| SQL login/password via Key Vault (extend Decision 4's pattern to sqlcmd) | Works, but re-introduces the exact 403-on-IP-drift failure mode Decision 4 accepted for a reason that doesn't apply here — sqlcmd has no constraint forcing SQL auth, so paying that cost again is needless. |
| A new small C# console app mirroring ShardingDemo's shape | Solves "one connection, five databases" correctly, but needs its own `.csproj`, its own `Azure.Identity`/`SqlClient` wiring, and its own build step, for a task that is a five-line bash loop around a tool (`sqlcmd`) already installed by Ansible on every SQL Server target this repo builds. |
| PowerShell (`Invoke-Sqlcmd`) | No PowerShell precedent for looping DDL across databases exists in this repo either, and this operator flow is already bash-first (macOS bash + `az` CLI), matching `db_sharding.sh` and `identity.sh` — a second scripting language for one script is an unforced inconsistency. |

**Consequences.** Gained: Phase 2 depends on nothing but an `az login` session and the `sqlcmd` binary already required elsewhere in the repo — no Key Vault reachability, no SQL password, no new .NET project. Sacrificed: the failure surface shifts from Key Vault's explicit, well-labeled 403 to a SQL-level "Login failed" from `sqlcmd` itself when the `az` session is expired or wrong-identity — a less specific message. Accepted risk: DDL rights depend entirely on the signed-in identity being the SQL server's configured Entra admin; a session signed in as a *different* Entra identity authenticates successfully but fails every `CREATE TABLE` with a permissions error rather than a clean auth failure — more confusing than Decision 4's 403.

**Operational impact.** The deploy is now a script — [`terraform_flat/deploy_shard_schema.sh`](../terraform_flat/deploy_shard_schema.sh) — sourcing the server FQDN and shard list from `terraform output`, unlike `ShardingDemo/Program.cs`'s own hardcoded shard names (this doc's existing "Known follow-up" note under Phase 1), so nothing here can drift from Terraform's actual shard set. Safe to re-run because the DDL is idempotent. See **Running Phase 2** below.

---

## What Phase 1 actually built

### Infrastructure (Terraform)

Six Basic-tier databases on `sqlserver-stg-ind-49`: five shards and one catalog — [captured from the portal above](#architecture-at-a-glance).

Two choices worth noting:

- **`for_each`, not `count`, for the shards.** With `count`, removing one shard renumbers the rest, and Terraform destroys and recreates live databases. `for_each` keys each shard by name, so removing one touches only that one. On stateful resources this distinction is the difference between a config change and data loss.
- **The catalog is an ordinary database.** There is no "Shard Map Manager" resource type in Azure. `demo-db-smm` is a plain `azurerm_mssql_database` that becomes the catalog only because the client library writes its schema into it.

### The catalog schema (.NET)

Terraform deploys empty databases. The **Elastic Database Client Library** creates the routing schema:

```csharp
// The credential is fetched at startup, not supplied by the caller.
// DefaultAzureCredential resolves to the operator's `az login` session.
var secretClient = new SecretClient(new Uri(keyVaultUrl), new DefaultAzureCredential());
KeyVaultSecret secret = await secretClient.GetSecretAsync("sql-admin-password");
var catalogConnString = BuildConnectionString(server, smmDatabase, login, secret.Value);

// Creates the __ShardManagement schema inside demo-db-smm
var smm = ShardMapManagerFactory.CreateSqlShardMapManager(catalogConnString);

// Defines the map: name + key type, locked in at creation
var shardMap = smm.CreateListShardMap<int>("CustomerShardMap");

// Registers each shard database as a valid destination
foreach (var db in shardDatabases)
    shardMap.CreateShard(new ShardLocation(server, db));
```

`CreateSqlShardMapManager` is DDL disguised as a constructor — it connects to the catalog database and creates the schema. Nothing is stored locally; **the configuration lives in Azure SQL, not in the application.** Any other service that needs to route only needs the catalog connection string.

The same separation now holds for the **credential**: it lives in Key Vault, not in the application's environment. What the operator supplies is a *vault URI and a secret name* — pointers, not secrets — and the process resolves them to a password it holds only in memory, only for as long as it needs it. Both halves of "what this program needs to know" are therefore external and authoritative: the routing map is in Azure SQL, the credential is in Key Vault, and nothing consequential is passed in by hand.

### The tables created

Inside `demo-db-smm`, under the `__ShardManagement` schema:

| Table | Purpose |
|---|---|
| `ShardMapsGlobal` | Map definitions — one row per shard map |
| `ShardsGlobal` | The shard registry — one row per database |
| `ShardMappingsGlobal` | **The routing index** — shard key → shard |
| `ShardMapManagerGlobal` | Schema version stamp, for client compatibility checks |
| `ShardedDatabaseSchemaInfosGlobal` | Which tables are sharded and on which column (used by rebalancing tools) |
| `OperationsLogGlobal` | Write-ahead log making map changes crash-recoverable |

A matching set of `*Local` tables is created on **each shard**, holding only that shard's own mappings. These exist for verification: when the application connects using a cached map entry, the library asks the shard directly whether it still owns that key. If the customer was moved and the cache is stale, the mismatch is caught at connection time rather than silently returning wrong data.

**The routing pairing is a two-hop join:** `ShardMappingsGlobal` maps a key to a `ShardId`, and `ShardsGlobal` resolves that `ShardId` to a server and database. The indirection means a shard can be relocated by updating one row, without rewriting thousands of mappings.

---

## Running Phase 1

```bash
cd terraform_flat
./db_sharding.sh
```

That is the whole procedure. The script takes no arguments and needs no environment variables, because both of the things it used to demand from the operator now come from authoritative sources: configuration from `terraform output`, and the credential from Key Vault.

`cleanup.sh` calls it automatically after the Terraform apply and backend migration. Running it by hand afterwards is safe and does not require re-applying anything.

### What it needs from you

| Prerequisite | Why | How to check |
|---|---|---|
| `terraform apply` has completed in `terraform_flat/` | The script reads `admin_username`, `sql_server_fqdn`, `shard_map_manager_name`, and `key_vault_uri` from state | `terraform output -raw key_vault_uri` |
| `az login` **as the identity that ran the apply** | Terraform grants secret access to `data.azurerm_client_config.current.object_id` — the signed-in principal at apply time, and no other | `az account show --query user.name -o tsv` |
| Your current public IP is in the vault's allow-list | The vault denies by default and permits only the IP captured at apply time | `az keyvault secret show --vault-name <vault> --name sql-admin-password --query "attributes.enabled"` |

The identity requirement is stricter than it may look, and it is worth understanding *why* rather than treating it as a quirk. The vault runs on the **access-policy** model rather than RBAC, because the sandbox this project is built in cannot grant RBAC roles to other identities. The practical consequence: **there is no role you can assign to fix an access failure.** Either you are the principal named in the access policy, or you re-apply Terraform so that the policy names you.

### Why sharding may report nothing to do

If `enable_phase5_sql` or `enable_sharding` is false, the shard map manager database does not exist and the script exits cleanly with an explanation rather than failing against a missing database. Enable both in `terraform.tfvars` and re-apply.

### Verifying it worked

The program verifies itself: after registering the shards it reads them back out of the catalog and prints the result, so a successful run ends with

```
[*] Validating Shard Map Manager...
    Total shards in map: 5
```

That count is a genuine round-trip — it comes from `ShardsGlobal` inside `demo-db-smm`, not from the list the program just submitted. To confirm independently, query the catalog database directly:

```sql
SELECT name FROM sys.tables WHERE SCHEMA_NAME(schema_id) = '__ShardManagement';
SELECT ServerName, DatabaseName FROM __ShardManagement.ShardsGlobal;   -- expect 5 rows
```

![Querying the __ShardManagement catalog in demo-db-smm: the shard map and all five registered shards](/docs/videos/schema-confirmation.gif)

[![Watch Schema Confirmation](https://img.shields.io/badge/Watch-Schema_Confirmation-0078D4?style=for-the-badge&logo=microsoftazure)](/docs/videos/Schema_Confirmation.mp4)

*Recorded against the deployed catalog in the Azure portal's query editor. The object explorer shows the six `__ShardManagement` tables the client library created inside `demo-db-smm` — the same six listed above. `SELECT * FROM __ShardManagement.ShardMapsGlobal` returns exactly one map, `CustomerShardMap`, with `ShardMapType` and `KeyType` both `1` (list map, integer key — Decision 2). `SELECT * FROM __ShardManagement.ShardsGlobal` then returns **five rows**, one per registered shard, each `Readable = True` and pointing at `sqlserver-stg-ind-49`. Nothing here was typed by the bootstrap program at display time; these are the rows it wrote, read back out of the catalog.*

Re-running is the other useful check. A second run should report `Connected to existing Shard Map Manager` and `(already exists)` against each shard, confirming the bootstrap is idempotent and safe to leave in the deploy path.

### When it fails

| Symptom | Cause | Fix |
|---|---|---|
| `Key Vault denied the request (403)` | Almost always **IP drift** — the vault's `ip_rules` hold the public IP captured at apply time, and yours has changed. Less often, you are signed in as a different principal than the one in the access policy. | Re-apply Terraform to re-capture the IP, or sign in as the original identity |
| `Key Vault authentication failed` | No usable credential in the chain — the `az` session is absent or expired | `az login` |
| `Secret 'sql-admin-password' not found` | The vault exists but the apply did not finish | Re-run `terraform apply` |
| `Login failed for user 'sqladmin'` | The vault's secret and the server's actual password have diverged — possible if the password was changed outside Terraform | Re-apply, or update the secret to match |

### One trap when touching the project file

The bootstrap pins `Azure.Identity` to a **newer** version than the rest of the repository's .NET projects, and that inconsistency is deliberate. Recent `Azure.Core` defines `DefaultAzureCredential` and `AuthenticationFailedException` itself; older `Azure.Identity` releases predate that move and define the same types independently. Pair the two and every use fails to compile as `CS0433 — exists in both`. "Restoring consistency" by matching the repo-wide pin will break the build unless `Azure.Core` is held back to match. The reasoning is recorded in `ShardingDemo.csproj` next to the pin itself.

### Known follow-up

The five shard database names are still **hardcoded in the program** even though Terraform exposes them as the `shard_database_names` output. They currently agree exactly, so nothing is broken — but changing `shard_count` in `terraform.tfvars` would create databases the bootstrap never registers, and the failure would be silent. Wiring that output through is the natural next cleanup.

---

## Running Phase 2

```bash
cd terraform_flat
./deploy_shard_schema.sh
```

That is the whole procedure. The script takes no arguments and needs no environment variables, because both of the things it used to demand from the operator now come from authoritative sources: server FQDN and shard database names from `terraform output`, and an Entra access token from the current `az login` session (no Key Vault involvement).

`deploy_shard_schema.sh` calls `sqlcmd -i schema/shard-tables.sql` against every shard, running the same idempotent DDL on each. The DDL itself is guarded throughout (every `CREATE`/`ALTER` protected by `IF OBJECT_ID(...) IS NULL` / `IndexProperty(...) IS NULL`), so a fresh run creates tables, indexes, and foreign keys; a second run skips them cleanly.

### What it needs from you

| Prerequisite | Why | How to check |
|---|---|---|
| `terraform apply` completed with sharding enabled | reads `sql_server_fqdn` and `shard_database_names` from state | `terraform output -json shard_database_names` |
| `az login` **as the SQL server's configured Entra admin** | `sqlcmd` authenticates with an Entra token from this session; DDL rights come from being the Entra admin (`database.tf`'s `azuread_administrator`), not from any Key Vault grant | `az account show --query user.name -o tsv` |
| `entra_admin_login` is non-empty in `terraform.tfvars` | empty (the shipped default) skips the `azuread_administrator` block entirely — no Entra admin exists, every connection fails auth | check `terraform.tfvars` |
| `jq` and `sqlcmd` on PATH | parse `shard_database_names`; run the DDL | `jq --version`; `command -v sqlcmd` |

Unlike Phase 1, there is **no Key Vault dependency and no IP-allowlist dependency** here. The only Entra-related failure mode is an expired or wrong-identity `az login` session, not a network ACL. Decision 5 explains why this phase doesn't need Key Vault (Key Vault was only required because the Elastic Database Client Library forces SQL auth; `sqlcmd` has no such constraint).

### Why it may report nothing to do

If `enable_phase5_sql` or `enable_sharding` is false, the shard database list is empty and the script exits cleanly with an explanation rather than failing against non-existent databases. Enable both in `terraform.tfvars` and re-apply.

### Verifying it worked

The program verifies itself: after running the DDL against each shard, it reports the results per shard, so a successful run shows:

```
[*] demo-db-shard-00
    done
[*] demo-db-shard-01
    done
[*] demo-db-shard-02
    done
[*] demo-db-shard-03
    done
[*] demo-db-shard-04
    done

Schema deployed to every shard.
```

To confirm independently, query each shard for the tables, foreign keys, and reference data:

```sql
SELECT 'tables=' + CAST(COUNT(*) AS varchar(3)) FROM sys.tables;
SELECT 'fks=' + CAST(COUNT(*) AS varchar(3)) FROM sys.foreign_keys;
SELECT 'indexes=' + CAST(COUNT(*) AS varchar(3))
  FROM sys.indexes
  WHERE object_id = OBJECT_ID('dbo.tbl_transactions')
    AND name IS NOT NULL;
SELECT 'currencies=' + CAST(COUNT(*) AS varchar(3)) FROM dbo.tbl_currencies;
```

Expect per shard: **tables=4** (tbl_currencies, tbl_users, tbl_bulk_transactions, tbl_transactions), **fks=3** (the three composite foreign keys on tbl_transactions), **indexes=7** (PK + UX_transactions_reference + 5 secondary indexes on tbl_transactions), **currencies=7** (the MERGE statement seeds seven currency codes).

Re-running the script is the idempotency check: a second run should report the same success with no errors, and every CREATE/ALTER in the DDL should skip cleanly (confirmed via the same COUNT queries — the counts don't increase).

### When it fails

| Symptom | Cause | Fix |
|---|---|---|
| `Login failed for user '<token principal>'` | `az login` session is signed in as a different identity than the SQL server's configured Entra admin, or no Entra admin is configured at all | Check `entra_admin_login` is set in `terraform.tfvars`; `az login` as the correct identity; or re-apply Terraform as the identity that should be admin |
| Auth succeeds but every `CREATE TABLE` fails with a permissions error | Signed-in identity ≠ the identity Terraform granted admin to (`entra_admin_object_id`) | Re-apply Terraform as the identity that should be admin, or set `entra_admin_object_id` explicitly in `terraform.tfvars` and re-apply |
| `az account get-access-token` fails or no token acquired | No current `az login` session, or it expired | `az login` |
| One or more shards report `FAILED`, others succeed | Transient connectivity to that shard, or a per-shard T-SQL error (e.g. FK constraint unmet) | Re-run — the DDL is idempotent per shard. If a shard persists failing, check the T-SQL error message and verify the referenced parent table was created first (though our DDL order should handle this). |
| `sqlcmd: command not found` | Neither mssql-tools18 nor a PATH `sqlcmd` is installed | Install mssql-tools18 (see `ansible/playbooks/vm-pkg.yml:70-82` for the pattern) or Homebrew `sqlcmd` on macOS |

---
