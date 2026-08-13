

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

    MAP --> S0["Shard 00<br/>1–400k"]
    MAP --> S1["Shard 01<br/>400k–800k"]
    MAP --> S2["Shard 02<br/>800k–1.2M"]
    MAP --> S3["Shard 03<br/>1.2M–1.6M"]
    MAP --> S4["Shard 04<br/>1.6M–2M"]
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

    D --> S0["Shard 0<br/>Customer IDs 1–400k"]
    D --> S1["Shard 1<br/>Customer IDs 400k–800k"]
    D --> S2["Shard 2<br/>Customer IDs 800k–1.2M"]
    D --> S3["Shard 3<br/>Customer IDs 1.2M–1.6M"]
    D --> S4["Shard 4<br/>Customer IDs 1.6M–2M"]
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
This platform is a single SaaS application serving millions of customers, making `customer_id` the natural placement key. Because individual customer placement is not required and customers can be distributed naturally into contiguous `customer_id` ranges, a **Range Shard Map** provides the simpler routing model. A **List Shard Map** would be more appropriate if individual customers or tenants needed to be placed and moved independently.

The distinction I'd remember
Multi-tenant: if the tenant is the unit you need to place independently, use the tenant as the shard key and List mapping is a natural fit.

Single-tenant: if customers are simply the population being distributed across databases and individual customer placement isn't required, customer_id ranges make Range mapping the natural fit.

Customer IDs (range shard map, [low, high) — half-open)

0 ────── 400k ────── 800k ────── 1.2M ────── 1.6M ────── 2M
  Shard 0    Shard 1     Shard 2     Shard 3     Shard 4

[0, 400k)  [400k, 800k)  [800k, 1.2M)  [1.2M, 1.6M)  [1.6M, 2M)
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

[![Download Shard Schema MP4](https://img.shields.io/badge/Download_MP4-Shard_Schema-0078D4?style=for-the-badge&logo=microsoftazure)](/docs/videos/sharding.mp4?raw=1)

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

![The bootstrap creating the catalog, registering all five shards with their range mappings, and validating the result](/docs/videos/dotnet-confirmation.gif)

[![Download DotNet Confirmation MP4](https://img.shields.io/badge/Download_MP4-DotNet_Confirmation-512BD4?style=for-the-badge&logo=dotnet)](/docs/videos/dotnet-confirmation.mp4?raw=1)

To independently verify the bootstrap results, the `__ShardManagement` database is queried in Azure SQL. The catalog confirms that the shard map was created successfully and that all five shard registrations persisted as expected.

![Querying the __ShardManagement catalog in demo-db-smm: CustomerShardMap, its five registered shards, and the five range mappings](/docs/videos/schema-confirmation.gif)

[![Download Schema Confirmation MP4](https://img.shields.io/badge/Download_MP4-Schema_Confirmation-0078D4?style=for-the-badge&logo=microsoftazure)](/docs/videos/Schema_Confirmation.mp4?raw=1)

---

## Phase 4 — Data Dependent Routing

Phase 3 built the routing catalog; Phase 4 proves it works by loading real data through it. The loader in [`terraform_flat/ShardSeeder/`](/terraform_flat/ShardSeeder/) never decides where a customer's data goes — for every customer, it asks the routing catalog, gets pointed to the correct one of the five databases, and writes that customer's users, payment batches, and transactions there, double-checking the placement each time. Once loading finishes, a separate, independent check re-reads every database from scratch to confirm every row landed exactly where the catalog said it should — and the whole process can be safely paused and resumed without losing or duplicating data. It even survives the lab being rebuilt: before skipping a database its local progress notes call complete, the loader checks the data is actually there — if the databases came back empty, it discards the stale notes and reloads them automatically.

Here's how a single write finds its home — the routing catalog from Phase 3, consulted live on every call:

```mermaid
flowchart TD

    APP["<b>1. The seeder wants to write rows</b> <br/> <b>for customer 1,234,567</b> <br/> <br/> <i>it does not know — or say —</i> <br/> <i>which database that is</i>"]

    CRED["<b>2. OpenConnectionForKey(1234567, …)</b> <br/> the connection string it hands over <br/> carries login credentials ONLY <br/> <br/> <i>no server name, no database name —</i> <br/> <i>two blanks only the map can fill</i>"]

    subgraph SMM["demo-db-smm — the routing catalog"]
        direction TB
        M1["<b>3. ShardMappingsGlobal</b> <br/> which band owns key 1,234,567? <br/> <br/> <i>answer: [1.2M, 1.6M) → that band's ShardId</i>"]
        M2["<b>4. ShardsGlobal</b> <br/> where does that shard live? <br/> <br/> <i>answer: this server, demo-db-shard-03</i>"]
        M1 --> M2
    end

    INJ["<b>5. The map fills the blanks</b> <br/> server + database injected into <br/> the connection — by the map, never the program"]

    SH3["<b>6. demo-db-shard-03</b> <br/> the write lands here — <br/> the only database the connection can reach"]

    APP --> CRED --> M1
    M2 --> INJ --> SH3

    classDef step fill:#1f3a5f,stroke:#4a90d9,color:#e8f0fa
    classDef store fill:#2d4a2b,stroke:#5fa85a,color:#e8f5e8
    classDef result fill:#3a2d4a,stroke:#9a6fc9,color:#f0e8fa

    class APP,CRED,INJ step
    class M1,M2 store
    class SH3 result
```

The connection string is the safety feature ([`ShardingCredentials.cs`](/terraform_flat/ShardSeeder/ShardingCredentials.cs)): with no server and no database in it, the program *cannot* pick a database even by accident — it never gets to decide. The map resolves the key and injects both, on every single write.

> [!IMPORTANT]
> **Verification strategy:** the same doctrine as Phase 3, applied to data instead of metadata. The seeder re-reads every shard through five checks of its own, then the portal query editor — a reader that shares no code with the seeder — confirms the same rows from outside.

```bash
cd terraform_flat
./db_sharding.sh    # runs the Phase 3 bootstrap (a no-op once complete), then seeds

# or drive the seeder directly — same environment variables, exported by db_sharding.sh
dotnet run --project ./ShardSeeder/ShardSeeder.csproj
```

### Verifying it worked

One claim — *every row landed on the shard the map assigns it* — checked twice, by two readers that share no code.

The seeder audits itself after loading ([`Verification.cs`](/terraform_flat/ShardSeeder/Verification.cs)): row counts, band conformance — an exact count of rows falling *outside* the bands the map assigns that shard, which must be 0 — foreign-key orphans, the deliberate distribution mix, and a DDR spot-check that asks the map cold for three sampled keys and asserts that `DB_NAME()` on the routed connection matches the database the load targeted.

![ShardSeeder verify re-reading all five shards: row counts, band conformance, FK integrity, and the DDR spot-check](/docs/videos/seeder-confirmation.gif)

[![Download Seeder Confirmation MP4](https://img.shields.io/badge/Download_MP4-Seeder_Confirmation-512BD4?style=for-the-badge&logo=dotnet)](/docs/videos/seeder-confirmation.mp4?raw=1)

*`dotnet run --project ./ShardSeeder/ShardSeeder.csproj -- verify`, re-run after the load. It authenticates the way every phase does — `Credential retrieved from Key Vault (never written to the environment)` — attaches to `CustomerShardMap`, and walks all five shards. Each reports the same shape: `currencies: 7 (expected 7 from the DDL seed)`, `transactions: 10,000 (expected 10,000)`, `band conformance (transactions): 0 rows outside own bands`, both `FK integrity` lines at `0 orphaned rows`, and three `DDR: customer … →` lines — on `demo-db-shard-00` the sampled keys `1`, `200,000`, and `399,200` all route back to the database the load targeted. The run closes on `[✓] All verification checks passed on 5 shard(s)`.*

The portal is the outsider. The seeder could in principle fake every line above; it cannot fake rows sitting in tables when a reader it has never met queries them:

![Portal query editor on demo-db-shard-00 and demo-db-shard-04: row counts and MIN/MAX of customer_id, all inside each shard's band](/docs/videos/data-confirmation.gif)

[![Download Data Confirmation MP4](https://img.shields.io/badge/Download_MP4-Data_Confirmation-0078D4?style=for-the-badge&logo=microsoftazure)](/docs/videos/data-confirmation.mp4?raw=1)

*Recorded against **`demo-db-shard-00` and `demo-db-shard-04`, not all five** — the console clip above covers every shard; this is the outsider double-checking the two ends of the keyspace. On shard-00 the counts come back `10000` transactions, `988` users, `500` bulk batches, and `MIN(customer_id)`/`MAX(customer_id)` read `1` and `399200` — inside its band `[1, 400,000)`. The same queries on shard-04 return the same counts (`993` users) but ids `1600000` and `1999200` — inside `[1,600,000, 2,000,000)`. Identical schema, identical shape, disjoint keyspaces: that displacement is data-dependent routing made visible.*

### A lesson this phase taught us

One morning, every table came back empty — and the loader insisted its work was already done.

**What failed:** the lab environment gets rebuilt, and a rebuild hands back brand-new, empty databases. The loader keeps a small notebook file on the laptop where it ticks off finished work. The notebook still said "all done," so the loader believed it and skipped every database. The verification step immediately caught the lie: *"you say it's done, but there's nothing here."*

**Why:** the notebook lives on the laptop and the data lives in Azure. Rebuild the lab and the data disappears — but the notebook doesn't. Two records of the same fact, and only one of them got erased.

**What changed:** the loader no longer trusts its notebook. Before skipping a database, it peeks inside and looks for the very first row it claims to have written. Row there — skip, as before. Row missing — it tears out the stale page and reloads that database from scratch, no human needed. The deeper lesson is the same one this whole project keeps repeating: never trust a claim you can check — and the verification step, the thing that refused to believe the notebook, is what turned a silent gap into a loud, fixable one.


## Phase 5 — Verify routing and placement

The claim to prove: every row landed on the shard its band designates.

The reason it needs its own phase is that a routing bug doesn't throw. A seeder with inverted logic writes to the wrong shard, reads back from that same wrong shard, and reports success — perfectly self-consistent and completely wrong. Row counts can't detect it.

So Phase 5 is the outside reader. Query each shard directly, with the seeder not running:

```sql
SELECT MIN(customer_id) AS lo,
       MAX(customer_id) AS hi,
       COUNT(DISTINCT customer_id) AS customers,
       COUNT(*) AS rows
FROM dbo.tbl_transactions;
```

Then compare each shard's observed bounds against the band the catalog assigns it. Shard-02 owns [800k, 1.2M) — if its observed range fits inside that, no row escaped the map. A customer_id outside its shard's band is an orphan: data that physically exists but that the application will never look for again.

### Verifying it worked

Two readers again — but here the asymmetry between them *is* the point. The first is the seeder reporting on its own work. The second never runs the seeder's code at all.

The insider first. [`db_sharding.sh`](/terraform_flat/db_sharding.sh) drives the whole chain and closes on the line that seeds the shards — `dotnet run --project ./ShardSeeder/ShardSeeder.csproj` — visible in the editor above the terminal as it runs:

![db_sharding.sh bootstrapping the Shard Map Manager, then ShardSeeder reporting counts, band conformance, FK integrity and DDR routing for each shard](/docs/videos/dotnet-seed-confirmation.gif)

[![Download DotNet Seed Confirmation MP4](https://img.shields.io/badge/Download_MP4-DotNet_Seed_Confirmation-512BD4?style=for-the-badge&logo=dotnet)](/docs/videos/dotnet-seed-confirmation.mp4?raw=1)
[![View the seeder source](https://img.shields.io/badge/View_Source-ShardSeeder-24292E?style=for-the-badge&logo=github)](/terraform_flat/ShardSeeder/Program.cs)

*`./db_sharding.sh`, run from `terraform_flat`. It opens on Phase 1 — `Credential retrieved from Key Vault (never written to the environment)`, `Shard map 'CustomerShardMap' created`, then shards 0 through 4 each reporting `(created)` — and hands straight over to the seeder, whose per-shard audit fills the rest of the clip. Every shard reports the same shape against its own band: `demo-db-shard-02 — bands [800,000, 1,200,000)` returns `transactions: 10,000 (expected 10,000)`, `users: 992`, `bulk batches: 500`, and the line that carries the phase — `band conformance (transactions): 0 rows outside own bands (ids 800,000–1,199,200)`. The observed id range is quoted inline, inside the band, on every shard. Both `FK integrity` lines read `0 orphaned rows`, and three `DDR:` lines re-ask the map cold for sampled keys — `customer 800,000 → demo-db-shard-02`, `1,000,000 → demo-db-shard-02`, `1,199,200 → demo-db-shard-02`. The seeder is the code under test here, which is exactly why its verdict is not the last word: the source it runs is one click away above.*

Every number in that clip came from the program that wrote the rows. This one didn't:

![Azure portal query editor running the Phase 5 bounds query against demo-db-shard-00 and demo-db-shard-01](/docs/videos/range-map-confirmation.gif)

[![Download Range Map Confirmation MP4](https://img.shields.io/badge/Download_MP4-Range_Map_Confirmation-0078D4?style=for-the-badge&logo=microsoftazure)](/docs/videos/range-map-confirmation.mp4?raw=1)

*The query above, run from the portal query editor with the seeder stopped — the same four aggregates under fuller aliases (`Minimum_Customer_ID`, `Maximum_Customer_ID`, `Unique_Customers`, `Total_Rows`). Recorded against **`demo-db-shard-00` and `demo-db-shard-01`, not all five** — the console clip covers every shard; this is the outsider checking the first two bands by hand. `demo-db-shard-00` comes back `1` and `399200` across `500` customers and `10000` rows — inside its band `[1, 400,000)`. `demo-db-shard-01` comes back `400000` and `799200`, same `500` customers, same `10000` rows — inside `[400,000, 800,000)`. Two adjacent bands and no overlap at the seam: shard-00 stops at 399,200, shard-01 starts at 400,000. Nothing in the databases knows about that boundary — it exists only in the catalog, and the data honours it anyway. That is the whole claim of this phase, checked by a reader that shares no code with the writer.*

---

## Production considerations

- **Placement is band-level, not per-customer.** Relocating a single hot customer means `SplitMapping` on its band first — the granularity traded away by choosing Range over List.
- **The keyspace has a ceiling.** Bands cover customer IDs 1–2M. IDs beyond 2M need a new band (and shard) registered *before* they are issued, or routing fails.
- **Sequential ID issuance skews growth.** New signups land in whichever band is currently filling, so the top shard grows fastest until a new band is added — monitor per-shard storage, not just DTU.
- **Basic tier limits recovery and capacity.** PITR is capped at 7 days and each shard at 2 GB, so capacity planning here means watching storage.
- **Resources are isolated per shard.** Each database owns its 5 DTUs. If shared utilization mattered more than isolation, the same shards could sit in an elastic pool drawing on one budget.
- **Cross-shard operations need extra tooling.** Reads that span shards go through Elastic Query; rebalancing bands goes through the split-merge service.
- **Known follow-up:** the five shard names are hardcoded in the bootstrap's `Program.cs` even though Terraform exposes them as an output — changing `shard_count` would create databases the bootstrap never registers. (The Phase 4 seeder is immune: it reads its targets from the map at run time.)

