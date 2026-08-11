using Microsoft.Azure.SqlDatabase.ElasticScale.ShardManagement;
using Microsoft.Data.SqlClient;

namespace ShardSeeder;

/// <summary>
/// Independent read-back of what the seeder claims it did. Per shard:
///   1. row counts (currencies must be the 7 the DDL seeds; transactions must
///      match the seed volume when a completed run is on record);
///   2. band conformance — MIN/MAX of the shard key plus an exact count of rows
///      falling OUTSIDE the bands the map assigns this shard (indexes lead with
///      customer_id, so these are range seeks, cheap on 5 DTU);
///   3. FK orphan checks — structurally impossible because loads run with
///      CheckConstraints, which is exactly why they are worth proving;
///   4. distribution summary — the deliberate ~10% NULL-reference and ~10%
///      batch-membership mixes that feed the filtered indexes;
///   5. DDR spot-check — OpenConnectionForKey on sampled keys must land on the
///      database the seeder targeted AND find that customer's rows there. This
///      closes the loop: catalog says, data agrees.
/// Returns 0 when every check passes, 2 otherwise.
/// </summary>
internal static class Verification
{
    public static async Task<int> RunAsync(
        RangeShardMap<int> shardMap, IReadOnlyList<ShardTarget> targets, SeederOptions opts,
        string credsOnlyConnString, Func<ShardTarget, string> adminConnString,
        int? expectedRowsPerShard, RetryPolicy retry, CancellationToken ct)
    {
        Console.WriteLine("=== Verification ===\n");
        var failedShards = 0;

        foreach (var shard in targets)
        {
            Console.WriteLine($"[*] {shard.Database} — bands {shard.FormatBands()}");
            var plan = new ShardPlan(shard, opts);

            var pass = await retry.ExecuteAsync($"{shard.Database}: verify",
                ct2 => VerifyShardAsync(shardMap, shard, plan, credsOnlyConnString,
                                        adminConnString(shard), expectedRowsPerShard, ct2), ct);
            if (!pass) failedShards++;
            Console.WriteLine();
        }

        if (failedShards == 0)
        {
            Console.WriteLine($"[✓] All verification checks passed on {targets.Count} shard(s)\n");
            return 0;
        }

        Console.WriteLine($"[✗] Verification FAILED on {failedShards} of {targets.Count} shard(s)\n");
        return 2;
    }

    static async Task<bool> VerifyShardAsync(
        RangeShardMap<int> shardMap, ShardTarget shard, ShardPlan plan,
        string credsOnlyConnString, string adminConnString,
        int? expectedRowsPerShard, CancellationToken ct)
    {
        var ok = true;

        using var conn = new SqlConnection(adminConnString);
        await conn.OpenAsync(ct);

        // --- 1. Row counts ---------------------------------------------------
        long users, batches, currencies, txns;
        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandTimeout = 120;
            cmd.CommandText = """
                SELECT (SELECT COUNT_BIG(*) FROM dbo.tbl_users),
                       (SELECT COUNT_BIG(*) FROM dbo.tbl_bulk_transactions),
                       (SELECT COUNT_BIG(*) FROM dbo.tbl_currencies),
                       (SELECT COUNT_BIG(*) FROM dbo.tbl_transactions);
                """;
            using var r = await cmd.ExecuteReaderAsync(ct);
            await r.ReadAsync(ct);
            users = r.GetInt64(0);
            batches = r.GetInt64(1);
            currencies = r.GetInt64(2);
            txns = r.GetInt64(3);
        }

        ok &= Check(currencies == 7, $"currencies: {currencies} (expected 7 from the DDL seed)");
        if (expectedRowsPerShard is int expected)
        {
            ok &= Check(txns == expected, $"transactions: {txns:N0} (expected {expected:N0})");
        }
        else
        {
            Info($"transactions: {txns:N0} (no completed matching run on record — count reported, not asserted)");
        }
        Info($"users: {users:N0}; bulk batches: {batches:N0}");

        // --- 2. Band conformance ---------------------------------------------
        var (bandPredicate, bindBands) = BandPredicate(shard.Bands);
        long? txMin, txMax;
        long txStray, userStray;
        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandTimeout = 120;
            cmd.CommandText = $"""
                SELECT (SELECT MIN(customer_id) FROM dbo.tbl_transactions),
                       (SELECT MAX(customer_id) FROM dbo.tbl_transactions),
                       (SELECT COUNT_BIG(*) FROM dbo.tbl_transactions WHERE NOT ({bandPredicate})),
                       (SELECT COUNT_BIG(*) FROM dbo.tbl_users WHERE NOT ({bandPredicate}));
                """;
            bindBands(cmd);
            using var r = await cmd.ExecuteReaderAsync(ct);
            await r.ReadAsync(ct);
            txMin = r.IsDBNull(0) ? null : r.GetInt32(0);
            txMax = r.IsDBNull(1) ? null : r.GetInt32(1);
            txStray = r.GetInt64(2);
            userStray = r.GetInt64(3);
        }

        var range = txMin is null ? "no rows" : $"ids {txMin:N0}–{txMax:N0}";
        ok &= Check(txStray == 0, $"band conformance (transactions): {txStray:N0} rows outside own bands ({range})");
        ok &= Check(userStray == 0, $"band conformance (users): {userStray:N0} rows outside own bands");

        // --- 3. FK orphans ----------------------------------------------------
        long userOrphans, batchOrphans;
        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandTimeout = 120;
            cmd.CommandText = """
                SELECT (SELECT COUNT_BIG(*) FROM dbo.tbl_transactions tx
                        WHERE NOT EXISTS (SELECT 1 FROM dbo.tbl_users u
                                          WHERE u.customer_id = tx.customer_id AND u.username = tx.user_name)),
                       (SELECT COUNT_BIG(*) FROM dbo.tbl_transactions tx
                        WHERE tx.batch_id IS NOT NULL
                          AND NOT EXISTS (SELECT 1 FROM dbo.tbl_bulk_transactions b
                                          WHERE b.customer_id = tx.customer_id AND b.batch_id = tx.batch_id));
                """;
            using var r = await cmd.ExecuteReaderAsync(ct);
            await r.ReadAsync(ct);
            userOrphans = r.GetInt64(0);
            batchOrphans = r.GetInt64(1);
        }

        ok &= Check(userOrphans == 0, $"FK integrity (user_name): {userOrphans:N0} orphaned rows");
        ok &= Check(batchOrphans == 0, $"FK integrity (batch_id): {batchOrphans:N0} orphaned rows");

        // --- 4. Distribution summary -----------------------------------------
        if (txns > 0)
        {
            long nullRefs, batched;
            using (var cmd = conn.CreateCommand())
            {
                cmd.CommandTimeout = 120;
                cmd.CommandText = """
                    SELECT (SELECT COUNT_BIG(*) FROM dbo.tbl_transactions WHERE transaction_reference IS NULL),
                           (SELECT COUNT_BIG(*) FROM dbo.tbl_transactions WHERE batch_id IS NOT NULL);
                    """;
                using var r = await cmd.ExecuteReaderAsync(ct);
                await r.ReadAsync(ct);
                nullRefs = r.GetInt64(0);
                batched = r.GetInt64(1);
            }
            Info($"distribution: {100.0 * nullRefs / txns:0.#}% NULL references, {100.0 * batched / txns:0.#}% in bulk batches");
        }

        // --- 5. DDR spot-check ------------------------------------------------
        // The shard map, asked cold, must route these keys to this database and
        // find this customer's data there.
        var keys = new[]
        {
            plan.CustomerPool[0],
            plan.CustomerPool[plan.CustomerPool.Count / 2],
            plan.CustomerPool[^1],
        };
        foreach (var key in keys)
        {
            using var routed = shardMap.OpenConnectionForKey(key, credsOnlyConnString, ConnectionOptions.Validate);
            using var cmd = routed.CreateCommand();
            cmd.CommandTimeout = 60;
            cmd.CommandText = "SELECT DB_NAME(), (SELECT COUNT_BIG(*) FROM dbo.tbl_transactions WHERE customer_id = @k);";
            cmd.Parameters.AddWithValue("@k", key);
            using var r = await cmd.ExecuteReaderAsync(ct);
            await r.ReadAsync(ct);
            var landedOn = r.GetString(0);
            var rowsForKey = r.GetInt64(1);

            var routedOk = string.Equals(landedOn, shard.Database, StringComparison.OrdinalIgnoreCase);
            // At tiny volumes a pool customer can legitimately have no rows;
            // only insist on data once the shard holds a meaningful amount.
            var dataOk = txns < 1_000 || rowsForKey > 0;
            ok &= Check(routedOk && dataOk,
                $"DDR: customer {key:N0} → {landedOn} ({rowsForKey:N0} rows)");
        }

        return ok;
    }

    static (string Predicate, Action<SqlCommand> Bind) BandPredicate(IReadOnlyList<(int Low, int High)> bands)
    {
        var parts = new List<string>();
        for (var i = 0; i < bands.Count; i++)
        {
            parts.Add($"(customer_id >= @lo{i} AND customer_id < @hi{i})");
        }
        return (string.Join(" OR ", parts), cmd =>
        {
            for (var i = 0; i < bands.Count; i++)
            {
                cmd.Parameters.AddWithValue($"@lo{i}", bands[i].Low);
                cmd.Parameters.AddWithValue($"@hi{i}", bands[i].High);
            }
        });
    }

    static bool Check(bool pass, string message)
    {
        Console.WriteLine($"    [{(pass ? '✓' : '✗')}] {message}");
        return pass;
    }

    static void Info(string message) => Console.WriteLine($"        {message}");
}
