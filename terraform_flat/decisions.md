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


**Why this project exists.** Vertical scaling — buying more vCores — eventually stops working. A single Azure SQL database has one primary replica, and every write in the system funnels through it. When write throughput hits that ceiling, sharding adds capacity by adding databases, each with its own primary. This project keeps those databases under one logical SQL server because that is the simpler and common production starting point: one server-level management boundary, multiple database-level write primaries, and no extra cross-server routing complexity until the workload actually needs it.


Shard Map: Range
The platform is a single SaaS application serving millions of customers. Because customers are not independent tenants and the primary requirement is horizontal distribution across databases, customer_id ranges provide a natural routing model. List mapping would add individual-key placement flexibility that this architecture does not currently require.


## Mental Model

1. What is the placement unit?
Tenant? Customer? Something else?
2. Does that unit need independent placement?
Yes → List
No → consider Range
3. Can the key be naturally partitioned into ranges?
Yes → Range becomes particularly attractive.

## Why Range Shard Maps

### Decision Matrix

```text
What is the placement unit?
          │
     ┌────┴─────┐
   Tenant     Customer
     │            │
     ▼            ▼
Need individual placement?
     │            │
     ▼            ▼
   List       Yes → List
               No → Range
```

### Design Principle

1. **Identify the business entity that defines placement** — tenant or customer.
2. **Choose the mapping granularity** based on whether that entity requires individual placement or can be distributed using ranges.

### Decision for This Architecture

This platform is a **single SaaS application serving millions of customers**. There is no tenant hierarchy, so **customer is the natural placement unit**.

However, the architecture does **not require individual customer placement**. Customers can be distributed across shards using contiguous `customer_id` ranges:

```text
Customer ID Range       Shard
────────────────────────────────
1 – 2,000,000           Shard 1
2,000,001 – 4,000,000   Shard 2
4,000,001 – 6,000,000   Shard 3
6,000,001 – 8,000,000   Shard 4
8,000,001 – 10,000,000  Shard 5
```

**Decision:** Use a **Range Shard Map** because the customer population can be naturally partitioned into ranges, while individual customer placement is not a requirement.

This reduces mapping metadata and provides a straightforward routing model:

**`customer_id → range → shard → database`**
