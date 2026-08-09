

# AZURE SQL DATABASE SHARDING


## The scenario

> Fictional scenario. Available RBAC permits Basic-tier databases only, so this
> simulates a sharded platform rather than sizing one for production. Every
> routing and rebalancing mechanism behaves identically at any service tier.

A SaaS payment processing platform serving many business customers. Each customer
owns its own users, payment batches, and transaction history. The platform scales
horizontally by distributing customers across multiple Azure SQL databases. A List
Shard Map maps each `customer_id` to its shard, letting the application route
requests and relocate customers as demand changes.

| Requirement | Design consequence |
|---|---|
| Write throughput beyond one primary's ceiling | Multiple write primaries — the one thing no single database provides. |
| ~90% of requests target a single customer | `customer_id` as shard key, so most queries hit exactly one shard. |
| Per-customer restore and placement | Each customer lives on one shard, so restore and relocation are scoped to them. |
| Growing customer base | Add shards rather than scale one database vertically. |
| Constrained budget and RBAC | Basic tier (5 DTU, 2 GB) across multiple low-cost databases. |

### Why not Hyperscale

Hyperscale is the right answer for most databases that outgrow their tier — 128 TB,
read replicas, no application changes. It loses here on three points:

- **Writes still funnel through one primary.** Named replicas scale reads only. A
  payment ledger is write-dominated, so the ceiling remains.
- **One database, one restore timeline.** Recovering one customer would rewind all
  of them. Each shard has its own PITR.
- **Placement is per-database.** Moving a customer to different compute, tier, or
  region needs a database boundary. Row-level security partitions visibility, not
  resources.

Reverse any of these — read-heavy, no engineering capacity, or size alone as the
problem — and Hyperscale wins.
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

    S1["<b>1. Provision</b><br/>5 shard databases<br/>+ 1 catalog database<br/><br/><i>Terraform</i>"]

    S2["<b>2. Deploy schema</b><br/>Same tables on every shard<br/>Verify shards are identical,<br/>not merely non-empty<br/><br/><i>bash + sqlcmd + access token</i>"]

    S3["<b>3. Bootstrap the catalog</b><br/>Create Shard Map Manager<br/>Create shard map<br/>Register shards<br/>Create tenant mappings<br/>Register schema info<br/><br/><i>C# / Elastic DB Client Library</i>"]

    S4["<b>4. Populate data</b><br/>Every row routed by its mapping<br/>Never bulk-load into a shard<br/>directly<br/><br/><i>application / client library</i>"]

    S5["<b>5. Verify routing</b><br/>Write and read back by key<br/>Confirm the row landed where<br/>the catalog predicted<br/><br/><i>ConnectionOptions.Validate</i>"]

    S6["<b>6. Operate</b><br/>Monitor storage per shard<br/>Cross-shard reads<br/>Rebalance when a shard runs hot<br/><br/><i>Elastic Query · split-merge</i>"]

    S1 --> S2 --> S3 --> S4 --> S5 --> S6

    subgraph RESULT["What you end up with"]
        direction LR
        DIR["<b>Catalog</b><br/>demo-db-smm<br/><br/>Customer 1001 → Shard 0<br/>Customer 1002 → Shard 2"]
        DIR --> D0["<b>Shard 0</b>"]
        DIR --> D1["<b>Shard 1</b>"]
        DIR --> D2["<b>Shard 2</b>"]
        DIR --> D3["<b>Shard 3</b>"]
        DIR --> D4["<b>Shard 4</b>"]
    end

    S6 --> RESULT

    classDef step fill:#1f3a5f,stroke:#4a90d9,color:#e8f0fa
    classDef dir fill:#2d4a2b,stroke:#5fa85a,color:#e8f5e8
    classDef db fill:#3d3520,stroke:#c9a227,color:#faf3e0

    class S1,S2,S3,S4,S5,S6 step
    class DIR dir
    class D0,D1,D2,D3,D4 db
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


Six sharding databases total: five that hold data, one that holds the routing map.

![Azure portal: five shard databases plus the routing catalog, all Basic tier on one logical server](/docs/images/db-sharding.png)

*Captured from the Azure portal after `terraform apply`: `demo-db-shard-00` through `demo-db-shard-04` (the five shards), `demo-db-smm` (the routing catalog), and the original single `demo-db` — every one of them `Basic: 5 DTUs`, in Central India, on the one logical server `sqlserver-stg-ind-49`. This is the intra-server layout the diagrams above describe, actually running.*

---

## Phase 1 - Create the Shard Map Manager — a catalog database holding the routing map and register the five shard databases with it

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

### Verifying it worked

One claim — *all five shards are registered* — checked twice, by two readers that share no code.

```mermaid
flowchart LR

    W["<b>1. Register</b><br/>CreateShard x5 writes<br/>one row per shard<br/><br/><i>the claim to be tested</i>"]

    CAT["<b>demo-db-smm</b><br/>__ShardManagement.ShardsGlobal<br/><br/><i>the only thing that actually<br/>knows the answer</i>"]

    subgraph SELF["Check 1 — the program checks itself"]
        direction TB
        R["<b>2. Read back</b><br/>GetShards() re-queries<br/>the catalog<br/><br/><i>a round trip, not an echo<br/>of what was just submitted</i>"]
        C["<b>3. Report</b><br/>Total shards in map: 5<br/>each resolved to its server<br/><br/><i>evidence: the .NET clip below</i>"]
        R --> C
    end

    subgraph OUTSIDE["Check 2 — an outsider checks the database"]
        direction TB
        Q["<b>4. Query directly</b><br/>portal query editor,<br/>SELECT against the catalog<br/><br/><i>the program never runs</i>"]
        V["<b>5. Confirm</b><br/>1 shard map + 5 shard rows<br/><br/><i>evidence: the portal clip below</i>"]
        Q --> V
    end

    OUT["<b>Verified</b><br/>Two readers that share no code<br/>return the same answer<br/><br/><i>a bug in the bootstrap could fake<br/>Check 1, but never Check 2</i>"]

    W --> CAT
    CAT --> R
    CAT --> Q
    C --> OUT
    V --> OUT

    classDef step fill:#1f3a5f,stroke:#4a90d9,color:#e8f0fa
    classDef store fill:#2d4a2b,stroke:#5fa85a,color:#e8f5e8
    classDef result fill:#3a2d4a,stroke:#9a6fc9,color:#f0e8fa

    class W,R,C,Q,V step
    class CAT store
    class OUT result
```

The bootstrap — [`terraform_flat/ShardingDemo/`](/terraform_flat/ShardingDemo/) — verifies itself. After registering the shards, it reads them back from the shard catalog. The reported shard count is therefore a round-trip validation through `ShardsGlobal`, confirming that the registrations were persisted rather than simply echoing the input provided to the bootstrap.

![ShardingDemo creating the catalog, registering all five shards, and validating the result](/docs/videos/dotnet-confirmation.gif)

[![Watch DotNet Confirmation](https://img.shields.io/badge/Watch-DotNet_Confirmation-512BD4?style=for-the-badge&logo=dotnet)](/docs/videos/dotnet-confirmation.mp4)

To independently verify the bootstrap results, the `__ShardManagement` database is queried in Azure SQL. The catalog confirms that the shard map was created successfully and that all five shard registrations persisted as expected.

![Querying the __ShardManagement catalog in demo-db-smm: the shard map and all five registered shards](/docs/videos/schema-confirmation.gif)

[![Watch Schema Confirmation](https://img.shields.io/badge/Watch-Schema_Confirmation-0078D4?style=for-the-badge&logo=microsoftazure)](/docs/videos/Schema_Confirmation.mp4)


## What Phase 1 actually built

```mermaid
flowchart LR

    subgraph SUPPLY["What the operator supplies"]
        PTR["Vault URI<br/>Secret name<br/><br/><i>pointers, not secrets</i>"]
    end

    KV["<b>Azure Key Vault</b><br/>sql-admin-password"]
    MEM["Password resolved<br/>in memory only"]

    subgraph BUILD["Build steps"]
        direction TB
        TF["<b>Terraform</b><br/>creates 6 empty databases<br/><br/><i>for_each, not count —<br/>removing one shard must not<br/>renumber and recreate the rest</i>"]
        NET["<b>.NET — Elastic DB Client Library</b><br/>CreateSqlShardMapManager<br/>CreateListShardMap&lt;int&gt;<br/>CreateShard x5<br/><br/><i>DDL disguised as a constructor</i>"]
        TF --> NET
    end

    subgraph SMM["demo-db-smm — an ordinary Azure SQL database"]
        direction TB
        NOTE["<i>No 'Shard Map Manager' resource type exists.<br/>This is a plain database that became the catalog<br/>only because the library wrote its schema into it.</i>"]
        T1["<b>ShardMappingsGlobal</b><br/>the routing index — key → ShardId"]
        T2["<b>ShardsGlobal</b><br/>shard registry — ShardId → server + database"]
        T3["ShardMapsGlobal<br/><i>map definitions</i>"]
        T4["ShardMapManagerGlobal<br/><i>schema version stamp</i>"]
        T5["ShardedDatabaseSchemaInfosGlobal<br/><i>what to move when rebalancing</i>"]
        T6["OperationsLogGlobal<br/><i>write-ahead log for crash recovery</i>"]
        T1 -->|"two-hop join"| T2
    end

    subgraph SHARDS["The 5 shard databases"]
        direction TB
        LOCAL["<b>__ShardManagement *Local tables</b><br/>each shard holds only its own mappings<br/><br/><i>used to verify a cached route is still valid —<br/>a moved customer is caught at connect time<br/>instead of silently returning wrong data</i>"]
    end

    PTR --> KV --> MEM --> NET
    TF --> SMM
    TF --> SHARDS
    NET -->|"writes __ShardManagement schema"| SMM
    NET -->|"registers each shard,<br/>creating its local store"| SHARDS

    OUT["<b>Result</b><br/>Routing map lives in Azure SQL.<br/>Credential lives in Key Vault.<br/>Nothing consequential is passed in by hand."]

    SMM --> OUT
    SHARDS --> OUT

    classDef supply fill:#3d3520,stroke:#c9a227,color:#faf3e0
    classDef secret fill:#4a2030,stroke:#c95f7a,color:#fae8ee
    classDef build fill:#1f3a5f,stroke:#4a90d9,color:#e8f0fa
    classDef store fill:#2d4a2b,stroke:#5fa85a,color:#e8f5e8
    classDef note fill:#2a2a2a,stroke:#666,color:#cccccc
    classDef result fill:#3a2d4a,stroke:#9a6fc9,color:#f0e8fa

    class PTR supply
    class KV,MEM secret
    class TF,NET build
    class T1,T2,T3,T4,T5,T6,LOCAL store
    class NOTE note
    class OUT result
```

Those three calls in the `.NET` node are the whole of the bootstrap. The project is two files — [`Program.cs`](/terraform_flat/ShardingDemo/Program.cs) and its `.csproj` — in [`terraform_flat/ShardingDemo/`](/terraform_flat/ShardingDemo/).

### Where the SQL admin password comes from

The bootstrap retrieves the SQL administrator password directly from Azure Key Vault using `DefaultAzureCredential`, which authenticates with the operator's current `az login` session. Terraform provisions the secret and grants the deploying identity permission to read it, so no SQL password is stored in the repository, configuration files, or environment variables.

```csharp
var secretClient = new SecretClient(new Uri(keyVaultUrl), new DefaultAzureCredential());
KeyVaultSecret secret = await secretClient.GetSecretAsync(secretName);
```

This replaces an earlier approach that relied on a `SQL_PASSWORD` environment variable. The password now exists only in memory for the lifetime of the connection and is never printed or written to disk.



## Running Phase 2

```bash
cd terraform_flat
./deploy_shard_schema.sh
```

That is the whole procedure. The script takes no arguments and needs no environment variables, because both of the things it used to demand from the operator now come from authoritative sources: server FQDN and shard database names from `terraform output`, and an Entra access token from the current `az login` session (no Key Vault involvement).

`deploy_shard_schema.sh` calls `sqlcmd -i schema/shard-tables.sql` against every shard, running the same idempotent DDL on each. The DDL itself is guarded throughout (every `CREATE`/`ALTER` protected by `IF OBJECT_ID(...) IS NULL` / `IndexProperty(...) IS NULL`), so a fresh run creates tables, indexes, and foreign keys; a second run skips them cleanly.

### Verifying it worked

![deploy_shard_schema.sh applying the schema to all five shards in a single run](/docs/images/sharding-confirmation.png)

*One invocation, five databases. The script walks `demo-db-shard-00` through `demo-db-shard-04` in order, reporting `(7 rows affected)` against each — that is the `MERGE` seeding the seven currency rows into `tbl_currencies` — and closes on `Schema deployed to every shard.` The `schema:` line at the top names the single file being applied.*

That file is [`schema/shard-tables.sql`](/terraform_flat/schema/shard-tables.sql), applied unmodified to every shard by [`deploy_shard_schema.sh`](/terraform_flat/deploy_shard_schema.sh). One script for all five is not just convenience — it is what makes the shards interchangeable. The routing layer can send a customer to any of them precisely because none of them differs.

The portal confirms what actually landed:

![Azure portal: the deployed tables, columns and indexes on demo-db-shard-00](/docs/videos/sharding.gif)

[![Watch Shard Schema](https://img.shields.io/badge/Watch-Shard_Schema-0078D4?style=for-the-badge&logo=microsoftazure)](/docs/videos/sharding.mp4)

*Recorded against **`demo-db-shard-00` alone, not all five** — the loop is what the screenshot above proves; this is a closer look at one of its results, kept to a single database for brevity. The tree holds the four tables the script creates — `tbl_bulk_transactions`, `tbl_currencies`, `tbl_transactions`, `tbl_users` — and `tbl_transactions` carries all seven of its indexes: `PK_tbl_transactions` clustered, five `IX_transactions_*`, and the filtered `UX_transactions_reference`. Worth noticing that `customer_id` leads both `tbl_transactions` and `tbl_users`. The shard key is the first column of every table and every index, which is what keeps a customer-filtered query inside one shard instead of fanning out across all five.*