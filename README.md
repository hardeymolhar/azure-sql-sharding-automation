

# AZURE SQL DATABASE SHARDING

A horizontally sharded, multi-write-primary Azure SQL platform — built and verified end-to-end on Basic tier.

> **Fictional scenario.** Available RBAC permits Basic-tier databases only, so this
> simulates a sharded platform rather than sizing one for production. Every
> routing and rebalancing mechanism behaves identically at any service tier.

---

```mermaid
flowchart LR
    APP["Application<br/>customer_id"]
    MAP["Range Shard Map"]
    
    APP --> MAP

    MAP --> S0["Shard 00<br/>1–2M"]
    MAP --> S1["Shard 01<br/>2–4M"]
    MAP --> S2["Shard 02<br/>4–6M"]
    MAP --> S3["Shard 03<br/>6–8M"]
    MAP --> S4["Shard 04<br/>8–10M"]
```

![Azure portal: five shard databases plus the routing catalog, all Basic tier on one logical server](/docs/images/db-sharding.png)

*Captured from the Azure portal after `terraform apply`: `demo-db-shard-00` through `demo-db-shard-04` (the five shards), `demo-db-smm` (the routing catalog), and the original single `demo-db` — every one of them `Basic: 5 DTUs`, in Central India, on the one logical server `sqlserver-stg-ind-49`. This is the intra-server layout the diagram above describes, actually running.*

---

## At a glance

| | |
|---|---|
| **Application** | Single SaaS payment platform |
| **Customers** | Millions |
| **Shard key** | `customer_id` |
| **Mapping** | Range Shard Map |
| **Shards** | 5 Azure SQL databases |
| **Logical server** | 1 |
| **Database tier** | Basic — 5 DTU / 2 GB |
| **Provisioning** | Terraform |
| **Routing** | Microsoft Elastic Database Client Library |
| **Secrets** | Azure Key Vault |

✓ **5 write primaries** — no single write bottleneck \
✓ **Routing independently verified** — two readers that share no code \
✓ **Identical schema on every shard** — one idempotent DDL file, applied five times \
✓ **Zero secrets in the repo** — credential resolved from Key Vault, in memory only

---

## The scenario

A SaaS payment processing platform serving millions of customers. Each customer
owns its own users, payment batches, and transaction history. The platform scales
horizontally by distributing customers across multiple Azure SQL databases. A Range
Shard Map maps contiguous bands of `customer_id` to each shard, letting the
application route every request by key.

```mermaid
flowchart TD
    A["SaaS Payment Platform"] --> B["Millions of Customers"]
    B --> C["customer_id<br/>Shard Key"]
    C --> D["Range Shard Map"]

    D --> S0["Shard 0<br/>Customer IDs 1–2M"]
    D --> S1["Shard 1<br/>Customer IDs 2M–4M"]
    D --> S2["Shard 2<br/>Customer IDs 4M–6M"]
    D --> S3["Shard 3<br/>Customer IDs 6M–8M"]
    D --> S4["Shard 4<br/>Customer IDs 8M–10M"]
```


## Why a Range Shard Map

```mermaid
flowchart TD
    A["What is the placement unit?"]
    A --> B["Tenant"]
    A --> C["Customer"]

    B --> D["Independent placement required?"]
    C --> E["Independent placement required?"]

    D -->|Yes| F["List Shard Map"]
    D -->|No| G["Range Shard Map"]
    
    E -->|Yes| H["List Shard Map"]
    E -->|No| I["Range Shard Map"]

    I --> J["THIS PROJECT"]
```
This platform is a single SaaS application serving millions of customers. customer_id is therefore the natural placement key. Because individual customer placement is not required, customers can be grouped into contiguous ranges, making Range Shard Map the simpler routing model.

```
Customer IDs

1 ─────── 2M ─────── 4M ─────── 6M ─────── 8M ─────── 10M
   Shard 0     Shard 1     Shard 2     Shard 3     Shard 4
```

Each shard owns one contiguous band. The routing catalog stays five rows wide
no matter how many millions of customers exist, and a new customer needs no
mapping write at all — an ID that falls inside a registered band routes from
the moment it is issued.

## Why Sharding

```mermaid
flowchart LR
    A["Growing write workload"]
    A --> B["Single Azure SQL DB"]
    B --> C["One write primary"]
    C --> D["Primary becomes<br/>throughput ceiling"]

    A --> E["Horizontal scaling"]
    E --> F["Multiple Azure SQL DBs"]
    F --> G["Multiple write primaries"]
    G --> H["Aggregate write capacity"]
```


Sharding addresses aggregate write capacity by distributing customers across independent database primaries rather than continually scaling a single database vertically.

---

## Architecture — from infrastructure to operations

```mermaid
flowchart LR

    A["<b>1. Provision infrastructure</b><br/>
    Create 5 shard databases + 1 catalog database<br/>
    on the Azure SQL logical server<br/><br/>
    <i>Terraform</i>"]

    B["<b>2. Deploy identical schema</b><br/>
    Apply the same idempotent DDL to every shard<br/>
    Create tables, indexes, constraints and seed data<br/><br/>
    <i>Bash + SQLCMD + access token</i>"]

    C["<b>3. Build the routing catalog</b><br/>
    Create the Range Shard Map<br/>
    Register all 5 shards<br/>
    Register customer-ID ranges<br/><br/>
    <i>.NET + Elastic Database Client Library</i>"]

    D["<b>4. Route and populate data</b><br/>
    Resolve customer_id → range → shard<br/>
    Write customer data to its owning database<br/><br/>
    <i>Application + shard map</i>"]

    E["<b>5. Verify routing and placement</b><br/>
    Read data back through the routing layer<br/>
    Query the catalog independently<br/>
    Confirm data landed on the expected shard<br/><br/>
    <i>.NET + direct SQL validation</i>"]

    A --> B --> C --> D --> E

    classDef step fill:#1f3a5f,stroke:#4a90d9,color:#e8f0fa
    class A,B,C,D,E step
```

The deployment follows five stages: provision the database infrastructure, standardize the schema across all shards, build the Range Shard Map and register its ranges, route application writes through the map, and independently verify both routing metadata and physical data placement.

---

## Phase 2 — Schema deployment

One command deploys the same idempotent schema to every shard, authenticating with an Entra access token from the current `az login` session.

```bash
cd terraform_flat
./deploy_shard_schema.sh
```

`deploy_shard_schema.sh` calls `sqlcmd -i schema/shard-tables.sql` against every shard, running the same idempotent DDL on each. The DDL itself is guarded throughout (every `CREATE`/`ALTER` protected by `IF OBJECT_ID(...) IS NULL` / `IndexProperty(...) IS NULL`), so a fresh run creates tables, indexes, and foreign keys; a second run skips them cleanly.

### Verifying it worked

![deploy_shard_schema.sh applying the schema to all five shards in a single run](/docs/images/sharding-confirmation.png)

*One invocation, five databases. The script walks `demo-db-shard-00` through `demo-db-shard-04` in order, reporting `(7 rows affected)` against each — that is the `MERGE` seeding the seven currency rows into `tbl_currencies` — and closes on `Schema deployed to every shard.` The `schema:` line at the top names the single file being applied.*

That file is [`schema/shard-tables.sql`](/terraform_flat/schema/shard-tables.sql), applied unmodified to every shard by [`deploy_shard_schema.sh`](/terraform_flat/deploy_shard_schema.sh). One script for all five is not just convenience — it is what makes the shards interchangeable. The routing layer can send a customer to any of them precisely because none of them differs.

The portal confirms what actually landed:

![Azure portal: the deployed tables, columns and indexes on demo-db-shard-00](/docs/videos/sharding.gif)

[![Watch Shard Schema](https://img.shields.io/badge/Watch-Shard_Schema-0078D4?style=for-the-badge&logo=microsoftazure)](/docs/videos/sharding.mp4)

*Recorded against **`demo-db-shard-00` alone, not all five** — the loop is what the screenshot above proves; this is a closer look at one of its results, kept to a single database for brevity. The tree holds the four tables the script creates — `tbl_bulk_transactions`, `tbl_currencies`, `tbl_transactions`, `tbl_users` — and `tbl_transactions` carries all seven of its indexes: `PK_tbl_transactions` clustered, five `IX_transactions_*`, and the filtered `UX_transactions_reference`. Worth noticing that `customer_id` leads both `tbl_transactions` and `tbl_users`. The shard key is the first column of every table and every index, which is what keeps a customer-filtered query inside one shard instead of fanning out across all five.*

---

## Phase 3 — Shard Map Manager

Before any data moves, the application needs one reliable answer: *which database owns this customer?* Phase 3 builds the catalog that answers it — the Shard Map Manager, the source of truth for range-to-shard mappings. Updating the catalog once re-routes every application instance; no application tables are created and no data moves in this phase.

> [!IMPORTANT]
> **Verification strategy:** the routing catalog is validated by two independent readers — the .NET client re-reading its own writes, and a direct SQL query against the catalog. Two readers that share no code must return the same answer.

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

The bootstrap — [`terraform_flat/RangeShardingDemo/`](/terraform_flat/RangeShardingDemo/) — verifies itself. After registering the shards, it reads them back from the shard catalog. The reported shard count is therefore a round-trip validation through `ShardsGlobal`, confirming that the registrations were persisted rather than simply echoing the input provided to the bootstrap.

![The bootstrap creating the catalog, registering all five shards, and validating the result](/docs/videos/dotnet-confirmation.gif)

[![Watch DotNet Confirmation](https://img.shields.io/badge/Watch-DotNet_Confirmation-512BD4?style=for-the-badge&logo=dotnet)](/docs/videos/dotnet-confirmation.mp4)

To independently verify the bootstrap results, the `__ShardManagement` database is queried in Azure SQL. The catalog confirms that the shard map was created successfully and that all five shard registrations persisted as expected.

![Querying the __ShardManagement catalog in demo-db-smm: the shard map and all five registered shards](/docs/videos/schema-confirmation.gif)

[![Watch Schema Confirmation](https://img.shields.io/badge/Watch-Schema_Confirmation-0078D4?style=for-the-badge&logo=microsoftazure)](/docs/videos/Schema_Confirmation.mp4)


## Implementation details

<details>
<summary><b>Shard Map Manager internals — how the catalog is actually built</b></summary>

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
        NET["<b>.NET — Elastic DB Client Library</b><br/>CreateSqlShardMapManager<br/>CreateRangeShardMap&lt;int&gt;<br/>CreateShard x5<br/>CreateRangeMapping x5<br/><br/><i>DDL disguised as a constructor</i>"]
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

Those four calls in the `.NET` node are the whole of the bootstrap. The project is two files — [`Program.cs`](/terraform_flat/RangeShardingDemo/Program.cs) and its `.csproj` — in [`terraform_flat/RangeShardingDemo/`](/terraform_flat/RangeShardingDemo/).

</details>

---

## Security

```mermaid
flowchart LR
    OP["Operator supplies<br/>vault URI + secret name<br/><i>pointers, not secrets</i>"]
    KV["Azure Key Vault<br/>sql-admin-password"]
    MEM["Password resolved<br/>in memory only"]
    SQL["SqlConnection<br/>to the catalog"]

    OP --> KV --> MEM --> SQL

    classDef secret fill:#4a2030,stroke:#c95f7a,color:#fae8ee
    class KV,MEM secret
```

The bootstrap retrieves the SQL administrator password directly from Azure Key Vault using `DefaultAzureCredential`, which authenticates with the operator's current `az login` session. Terraform provisions the secret and grants the deploying identity permission to read it, so no SQL password is stored in the repository, configuration files, or environment variables.

```csharp
var secretClient = new SecretClient(new Uri(keyVaultUrl), new DefaultAzureCredential());
KeyVaultSecret secret = await secretClient.GetSecretAsync(secretName);
```

This replaces an earlier approach that relied on a `SQL_PASSWORD` environment variable. The password now exists only in memory for the lifetime of the connection and is never printed or written to disk.

---

## Design decisions

| Decision | Choice | Why |
|---|---|---|
| Shard key | `customer_id` | ~90% of queries filter by customer, so most requests touch exactly one shard |
| Map type | Range | Fixed shard set, no per-customer placement requirement — the catalog stays 5 rows wide |
| Database tier | Basic (5 DTU / 2 GB) | Cost and RBAC constraint; every routing mechanism behaves identically at any tier |
| Shard provisioning | Terraform `for_each`, not `count` | Removing one shard must not renumber and recreate the others |
| Bootstrap credential | Key Vault at runtime | The client library forces SQL auth; env vars leak via shell history and `ps` |
| Schema deployment | `sqlcmd` + Entra access token | Understands `GO` batches natively; no Key Vault or SQL password in the chain |

---

## Validation

| Check | Method | Result |
|---|---|---|
| 5 shards registered | .NET `GetShards()` round-trip through the catalog | `Total shards in map: 5` — [video](/docs/videos/dotnet-confirmation.mp4) |
| Same claim, independent reader | Direct SQL against `__ShardManagement` in the portal | 1 shard map + 5 shard rows — [video](/docs/videos/Schema_Confirmation.mp4) |
| 5 range mappings in place | `GetMappings()` read-back printed by the bootstrap | Each band resolves to its shard: `[1, 2M) -> demo-db-shard-00` … |
| Identical schema on every shard | One DDL file applied by [`deploy_shard_schema.sh`](/terraform_flat/deploy_shard_schema.sh) | Per shard: 4 tables, 3 FKs, 7 indexes on `tbl_transactions`, 7 currency rows — [screenshot](/docs/images/sharding-confirmation.png) |
| Idempotency | Re-run the bootstrap and the DDL | Every step reports "already exists"/skips — TryGet-then-Create + guarded DDL |

---

## Production considerations

- **Placement is band-level, not per-customer.** Relocating a single hot customer means `SplitMapping` on its band first — the granularity traded away by choosing Range over List.
- **The keyspace has a ceiling.** Bands cover customer IDs 1–10M. IDs beyond 10M need a new band (and shard) registered *before* they are issued, or routing fails.
- **Sequential ID issuance skews growth.** New signups land in whichever band is currently filling, so the top shard grows fastest until a new band is added — monitor per-shard storage, not just DTU.
- **Basic tier limits recovery and capacity.** PITR is capped at 7 days and each shard at 2 GB, so capacity planning here means watching storage.
- **Resources are isolated per shard.** Each database owns its 5 DTUs. If shared utilization mattered more than isolation, the same shards could sit in an elastic pool drawing on one budget.
- **Cross-shard operations need extra tooling.** Reads that span shards go through Elastic Query; rebalancing bands goes through the split-merge service.
- **Known follow-up:** the five shard names are hardcoded in `Program.cs` even though Terraform exposes them as an output — changing `shard_count` would create databases the bootstrap never registers.