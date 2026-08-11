using System.Text;
using Microsoft.Azure.SqlDatabase.ElasticScale.ShardManagement;
using Microsoft.Data.SqlClient;

namespace ShardSeeder;

internal sealed record SeederOptions(
    string Command,
    int RowsPerShard,
    int UsersPerShard,
    int ChunkRows,
    int MasterSeed,
    IReadOnlyList<string> ShardFilter,
    bool NoVerify,
    bool Reset,
    bool Detailed);

/// <summary>
/// One shard as the map describes it: its location, and the customer-ID band(s)
/// currently mapped onto it. Bands come from GetMappings() at run time — never
/// hardcoded — so a split/merged map changes the seeding plan automatically.
/// </summary>
internal sealed record ShardTarget(
    ShardLocation Location,
    string Database,
    IReadOnlyList<(int Low, int High)> Bands)
{
    public string FormatBands() =>
        string.Join(", ", Bands.Select(b => $"[{b.Low:N0}, {b.High:N0})"));
}

/// <summary>
/// The deterministic generation plan for one shard — a pure function of
/// (bands, options), no I/O. Everything the seeder writes derives from here,
/// which is what makes interrupted runs resumable: replaying a chunk always
/// regenerates byte-identical rows.
/// </summary>
internal sealed class ShardPlan
{
    public ShardTarget Shard { get; }

    /// <summary>Low bound of the shard's first band — the shard's stable discriminant
    /// in references, batch ids, and RNG seeds.</summary>
    public int BandLow { get; }

    /// <summary>Customer IDs this shard's rows draw from, evenly strided across its bands.</summary>
    public IReadOnlyList<int> CustomerPool { get; }

    readonly int _masterSeed;

    public ShardPlan(ShardTarget shard, SeederOptions opts)
    {
        Shard = shard;
        BandLow = shard.Bands[0].Low;
        _masterSeed = opts.MasterSeed;
        CustomerPool = BuildPool(shard.Bands, opts.UsersPerShard);
    }

    static IReadOnlyList<int> BuildPool(IReadOnlyList<(int Low, int High)> bands, int count)
    {
        long width = 0;
        foreach (var (lo, hi) in bands) width += (long)hi - lo;

        var pool = new List<int>(count);
        var seen = new HashSet<int>();
        for (var k = 0; k < count; k++)
        {
            var id = Locate(bands, width * k / count);
            if (seen.Add(id)) pool.Add(id);
        }
        return pool;
    }

    static int Locate(IReadOnlyList<(int Low, int High)> bands, long offset)
    {
        foreach (var (lo, hi) in bands)
        {
            var w = (long)hi - lo;
            if (offset < w) return (int)(lo + offset);
            offset -= w;
        }
        return bands[^1].High - 1;
    }

    public IReadOnlyList<string> UsernamesFor(int customerId)
    {
        var n = 1 + (int)(Mix((uint)customerId ^ (uint)_masterSeed) % 3);
        var names = new string[n];
        for (var j = 0; j < n; j++) names[j] = $"usr_{customerId}_{j}";
        return names;
    }

    public string BatchIdFor(int customerId) => $"BATCH-{BandLow}-{customerId}";

    public string ReferenceFor(long ordinal) => $"TXN-{BandLow}-{ordinal:D9}";

    public Random RngForChunk(int chunkIndex)
    {
        var h = Mix((uint)_masterSeed);
        h = Mix(h ^ (uint)BandLow);
        h = Mix(h ^ (uint)chunkIndex);
        return new Random((int)(h & 0x7FFFFFFF));
    }

    // SplitMix32. Never string.GetHashCode() here — it is randomized per process,
    // which would silently break resume determinism.
    static uint Mix(uint x)
    {
        x += 0x9E3779B9u;
        x ^= x >> 16; x *= 0x21F0AAADu;
        x ^= x >> 15; x *= 0x735A2D97u;
        x ^= x >> 15;
        return x;
    }
}

/// <summary>
/// The load loop. Per shard, FK parents first: users → bulk batches →
/// transactions in checkpointed chunks. Every write travels over a connection
/// obtained THROUGH the shard map (OpenConnectionForKey with Validate) and every
/// generated row's key is asserted against GetMappingForKey — the map is the
/// only router on the write path, per the bootstrap's Phase-3 guidance.
/// </summary>
internal sealed class Seeder
{
    readonly RangeShardMap<int> _map;
    readonly IReadOnlyList<ShardTarget> _targets;
    readonly SeederOptions _opts;
    readonly string _credsOnlyConnString;
    readonly Func<ShardTarget, string> _adminConnString;
    readonly CheckpointStore _checkpoints;
    readonly RetryPolicy _retry;

    public Seeder(RangeShardMap<int> map, IReadOnlyList<ShardTarget> targets, SeederOptions opts,
                  string credsOnlyConnString, Func<ShardTarget, string> adminConnString,
                  CheckpointStore checkpoints, RetryPolicy retry)
    {
        _map = map;
        _targets = targets;
        _opts = opts;
        _credsOnlyConnString = credsOnlyConnString;
        _adminConnString = adminConnString;
        _checkpoints = checkpoints;
        _retry = retry;
    }

    public async Task<int> RunAsync(CancellationToken ct)
    {
        if (_checkpoints.ExistedOnDisk && !_checkpoints.ParametersMatch(_opts))
        {
            Console.WriteLine($"[✗] Checkpoint {_checkpoints.Path} was written with different parameters");
            Console.WriteLine($"    ({_checkpoints.ParameterSummary()}). Resuming under new parameters would");
            Console.WriteLine("    remap ordinals to different references and collide with committed rows.");
            Console.WriteLine("    Rerun with the same arguments, or run --reset to start over.");
            return 1;
        }

        Console.WriteLine($"[*] Seeding {_opts.RowsPerShard:N0} transaction rows per shard "
                          + $"({_opts.UsersPerShard:N0} customers, chunks of {_opts.ChunkRows:N0})...\n");

        foreach (var shard in _targets)
        {
            await SeedShardAsync(shard, ct);
        }

        Console.WriteLine($"\n[✓] Seeding complete: {_targets.Count} shard(s) × {_opts.RowsPerShard:N0} transaction rows\n");
        return 0;
    }

    async Task SeedShardAsync(ShardTarget shard, CancellationToken ct)
    {
        var cp = _checkpoints.GetOrNew(shard.Database);
        if (cp.CompletedUtc is not null)
        {
            // The checkpoint lives on this machine; the databases do not. A lab
            // rebuild recreates the shards empty while the checkpoint still says
            // complete — so never trust "complete" without asking the shard.
            // Chunk 0's first reference is deterministic, making this one seek.
            var plan0 = new ShardPlan(shard, _opts);
            var confirmed = await _retry.ExecuteAsync($"{shard.Database}: checkpoint probe", async ct2 =>
            {
                using var conn = OpenRouted(plan0);
                return await ChunkAlreadyCommittedAsync(
                    conn, plan0, 0, Math.Min(_opts.ChunkRows, _opts.RowsPerShard), 0, ct2);
            }, ct);

            if (confirmed)
            {
                Console.WriteLine($"[✓] {shard.Database}: already complete (checkpoint confirmed against data) — skipping");
                return;
            }

            // Self-heal rather than stop: reseeding from scratch is safe because
            // users/batches are IF NOT EXISTS, every chunk re-probes before
            // writing, and a shard that truly diverged still surfaces a
            // unique-key violation with --reset guidance instead of bad data.
            Console.WriteLine($"[!] {shard.Database}: checkpoint says complete, but the first seeded row is missing —");
            Console.WriteLine("    the shard was likely recreated since (lab rebuild). Discarding the stale");
            Console.WriteLine("    checkpoint and reseeding this shard.");
            cp = ShardCheckpoint.New(shard.Database);
            _checkpoints.Save(cp);
        }

        Console.WriteLine($"[*] {shard.Database} — bands {shard.FormatBands()}");
        var plan = new ShardPlan(shard, _opts);

        // Route assertion, memoized per distinct key: the shard map — not this
        // program's arithmetic — is the authority on where a customer lives.
        var validated = new HashSet<int>();
        void AssertRoute(int customerId)
        {
            if (!validated.Add(customerId)) return;
            var mapping = _map.GetMappingForKey(customerId);
            if (!mapping.Shard.Location.Equals(shard.Location))
            {
                throw new InvalidOperationException(
                    $"Shard map routes customer {customerId} to {mapping.Shard.Location.Database}, "
                    + $"but this load targets {shard.Database}. Map and generation plan have diverged.");
            }
        }

        if (!cp.UsersDone)
        {
            var count = await _retry.ExecuteAsync($"{shard.Database}: users",
                ct2 => SeedUsersAsync(plan, AssertRoute, ct2), ct);
            cp = cp with { UsersDone = true };
            _checkpoints.Save(cp);
            Console.WriteLine($"    [✓] users: {count:N0} rows ensured");
        }

        if (!cp.BatchesDone)
        {
            var count = await _retry.ExecuteAsync($"{shard.Database}: bulk batches",
                ct2 => SeedBulkBatchesAsync(plan, AssertRoute, ct2), ct);
            cp = cp with { BatchesDone = true };
            _checkpoints.Save(cp);
            Console.WriteLine($"    [✓] bulk batches: {count:N0} rows ensured");
        }

        var totalChunks = (_opts.RowsPerShard + _opts.ChunkRows - 1) / _opts.ChunkRows;
        for (var chunk = cp.NextChunk; chunk < totalChunks; chunk++)
        {
            var firstOrdinal = (long)chunk * _opts.ChunkRows;
            var rowsInChunk = (int)Math.Min(_opts.ChunkRows, _opts.RowsPerShard - firstOrdinal);

            try
            {
                await _retry.ExecuteAsync($"{shard.Database}: chunk {chunk + 1}/{totalChunks}",
                    ct2 => LoadChunkAsync(plan, AssertRoute, chunk, totalChunks, rowsInChunk, firstOrdinal, ct2), ct);
            }
            catch (Exception ex) when (RetryPolicy.IsUniqueViolation(ex))
            {
                Console.WriteLine($"    [✗] Unique-key violation loading {shard.Database} — the checkpoint no longer");
                Console.WriteLine("        matches the committed rows (these references already exist). Not transient.");
                Console.WriteLine("        Run --reset to clear seeded data and the checkpoint, then rerun.");
                throw;
            }

            cp = cp with { NextChunk = chunk + 1 };
            _checkpoints.Save(cp);

            var written = Math.Min((long)(chunk + 1) * _opts.ChunkRows, _opts.RowsPerShard);
            Console.WriteLine($"    [✓] chunk {chunk + 1}/{totalChunks} committed ({written:N0}/{_opts.RowsPerShard:N0} rows)");
        }

        cp = cp with { CompletedUtc = DateTime.UtcNow.ToString("O") };
        _checkpoints.Save(cp);
        Console.WriteLine($"[✓] {shard.Database}: complete\n");
    }

    /// <summary>
    /// Data-dependent routing for a whole-shard operation: any key from the
    /// plan's pool routes to this shard, and Validate makes the elastic client
    /// confirm the mapping against the shard's local map at connect time.
    /// </summary>
    SqlConnection OpenRouted(ShardPlan plan) =>
        _map.OpenConnectionForKey(plan.CustomerPool[0], _credsOnlyConnString, ConnectionOptions.Validate);

    async Task<int> SeedUsersAsync(ShardPlan plan, Action<int> assertRoute, CancellationToken ct)
    {
        var rows = new List<(int CustomerId, string Username)>();
        foreach (var customerId in plan.CustomerPool)
        {
            assertRoute(customerId);
            foreach (var username in plan.UsernamesFor(customerId))
            {
                rows.Add((customerId, username));
            }
        }

        using var conn = OpenRouted(plan);
        using var txn = conn.BeginTransaction();

        foreach (var batch in Batched(rows, 100))
        {
            using var cmd = conn.CreateCommand();
            cmd.Transaction = txn;
            cmd.CommandTimeout = 120;

            var sb = new StringBuilder();
            var i = 0;
            foreach (var (customerId, username) in batch)
            {
                sb.AppendLine($"IF NOT EXISTS (SELECT 1 FROM dbo.tbl_users WHERE customer_id = @c{i} AND username = @u{i})");
                sb.AppendLine($"    INSERT dbo.tbl_users (customer_id, username, full_name, email, created_by)");
                sb.AppendLine($"    VALUES (@c{i}, @u{i}, @f{i}, @e{i}, N'ShardSeeder');");
                cmd.Parameters.AddWithValue($"@c{i}", customerId);
                cmd.Parameters.AddWithValue($"@u{i}", username);
                cmd.Parameters.AddWithValue($"@f{i}", $"Seed User {customerId}");
                cmd.Parameters.AddWithValue($"@e{i}", $"{username}@example.test");
                i++;
            }
            cmd.CommandText = sb.ToString();
            await cmd.ExecuteNonQueryAsync(ct);
        }

        txn.Commit();
        return rows.Count;
    }

    async Task<int> SeedBulkBatchesAsync(ShardPlan plan, Action<int> assertRoute, CancellationToken ct)
    {
        using var conn = OpenRouted(plan);
        using var txn = conn.BeginTransaction();

        foreach (var batch in Batched(plan.CustomerPool, 100))
        {
            using var cmd = conn.CreateCommand();
            cmd.Transaction = txn;
            cmd.CommandTimeout = 120;

            var sb = new StringBuilder();
            var i = 0;
            foreach (var customerId in batch)
            {
                assertRoute(customerId);
                sb.AppendLine($"IF NOT EXISTS (SELECT 1 FROM dbo.tbl_bulk_transactions WHERE customer_id = @c{i} AND batch_id = @b{i})");
                sb.AppendLine($"    INSERT dbo.tbl_bulk_transactions (customer_id, batch_id, batch_reference, batch_status, created_by)");
                sb.AppendLine($"    VALUES (@c{i}, @b{i}, @r{i}, N'Completed', N'ShardSeeder');");
                cmd.Parameters.AddWithValue($"@c{i}", customerId);
                cmd.Parameters.AddWithValue($"@b{i}", plan.BatchIdFor(customerId));
                cmd.Parameters.AddWithValue($"@r{i}", $"REF-{plan.BatchIdFor(customerId)}");
                i++;
            }
            cmd.CommandText = sb.ToString();
            await cmd.ExecuteNonQueryAsync(ct);
        }

        txn.Commit();
        return plan.CustomerPool.Count;
    }

    async Task LoadChunkAsync(ShardPlan plan, Action<int> assertRoute, int chunk, int totalChunks,
                              int rowsInChunk, long firstOrdinal, CancellationToken ct)
    {
        using var conn = OpenRouted(plan);

        if (await ChunkAlreadyCommittedAsync(conn, plan, chunk, rowsInChunk, firstOrdinal, ct))
        {
            Console.WriteLine($"    [✓] chunk {chunk + 1}/{totalChunks}: already committed (resume probe) — skipping");
            return;
        }

        using var txn = conn.BeginTransaction();

        // CheckConstraints: the default silently disables FKs during the load and
        // leaves them untrusted afterwards — poison for a demo about integrity.
        // External transaction (not UseInternalTransaction): one chunk is one
        // all-or-nothing commit, which the checkpoint contract depends on.
        using var bulk = new SqlBulkCopy(conn, SqlBulkCopyOptions.CheckConstraints, txn)
        {
            DestinationTableName = "dbo.tbl_transactions",
            BatchSize = rowsInChunk,
            BulkCopyTimeout = 300,
            EnableStreaming = true,
        };
        foreach (var name in TransactionDataReader.ColumnNames)
        {
            bulk.ColumnMappings.Add(name, name); // `id` (IDENTITY) is not a reader column, so it is never mapped
        }

        using var reader = new TransactionDataReader(plan, chunk, rowsInChunk, firstOrdinal, assertRoute);
        await bulk.WriteToServerAsync(reader, ct);
        txn.Commit();
    }

    /// <summary>
    /// Crash-window probe: if the process died after COMMIT but before the
    /// checkpoint write, the chunk's rows exist while NextChunk still points at
    /// it. The chunk's first non-null reference is fully deterministic, so one
    /// unique-index seek answers "did this chunk already land?".
    /// </summary>
    static async Task<bool> ChunkAlreadyCommittedAsync(SqlConnection conn, ShardPlan plan, int chunk,
                                                       int rowsInChunk, long firstOrdinal, CancellationToken ct)
    {
        (int CustomerId, string Reference)? first = null;
        using (var probe = new TransactionDataReader(plan, chunk, rowsInChunk, firstOrdinal))
        {
            while (probe.Read())
            {
                if (probe.CurrentReference is not null)
                {
                    first = (probe.CurrentCustomerId, probe.CurrentReference);
                    break;
                }
            }
        }
        if (first is null) return false;

        using var cmd = conn.CreateCommand();
        cmd.CommandTimeout = 60;
        cmd.CommandText = "SELECT COUNT(*) FROM dbo.tbl_transactions WHERE customer_id = @c AND transaction_reference = @r;";
        cmd.Parameters.AddWithValue("@c", first.Value.CustomerId);
        cmd.Parameters.AddWithValue("@r", first.Value.Reference);
        return (int)(await cmd.ExecuteScalarAsync(ct))! > 0;
    }

    public async Task<int> ResetAsync(CancellationToken ct)
    {
        Console.WriteLine("[*] Resetting seeded data (FK-reverse order; DELETE — FK parents cannot be truncated)...\n");

        foreach (var shard in _targets)
        {
            await _retry.ExecuteAsync($"{shard.Database}: reset", async ct2 =>
            {
                using var conn = new SqlConnection(_adminConnString(shard));
                await conn.OpenAsync(ct2);
                using var cmd = conn.CreateCommand();
                cmd.CommandTimeout = 600;
                cmd.CommandText = "DELETE FROM dbo.tbl_transactions; DELETE FROM dbo.tbl_bulk_transactions; DELETE FROM dbo.tbl_users;";
                await cmd.ExecuteNonQueryAsync(ct2);
            }, ct);
            Console.WriteLine($"    [✓] {shard.Database}: cleared");
        }

        _checkpoints.Delete();
        Console.WriteLine($"\n[✓] Reset complete — checkpoint removed ({_checkpoints.Path})\n");
        return 0;
    }

    static IEnumerable<IReadOnlyList<T>> Batched<T>(IReadOnlyList<T> source, int size)
    {
        for (var i = 0; i < source.Count; i += size)
        {
            yield return source.Skip(i).Take(size).ToList();
        }
    }
}
