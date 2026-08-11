using Microsoft.Data.SqlClient;

namespace ShardSeeder;

/// <summary>
/// Row-footprint measurement and capacity projection for the 2 GB Basic tier.
///
/// The bytes/row figure is deliberately ALL-IN: reserved pages for
/// tbl_transactions divided by its row count, which folds in the clustered PK
/// at FILLFACTOR 90 plus all six nonclustered indexes — because that total, not
/// the naked record size, is what consumes the database cap. Catalog DMV reads
/// only; nothing here stresses 5 DTU. Accuracy improves with volume: at small
/// row counts, page-fill noise dominates (hence the ≥1,000-row floor).
/// </summary>
internal static class Calibration
{
    const long MinRowsForCalibration = 1_000;
    const double CapacityHeadroom = 0.90; // plan to 90% of MaxSizeInBytes, never 100%

    sealed record ShardStats(
        string Database, long TxRows, long TxReservedKb, long OtherReservedKb,
        long MaxSizeBytes, double? AvgRecordBytes);

    public static async Task<int> RunAsync(
        IReadOnlyList<ShardTarget> targets, SeederOptions opts,
        Func<ShardTarget, string> adminConnString, RetryPolicy retry, CancellationToken ct)
    {
        Console.WriteLine("=== Calibration: row footprint & capacity projection ===\n");

        var stats = new List<ShardStats>();
        foreach (var shard in targets)
        {
            var s = await retry.ExecuteAsync($"{shard.Database}: calibrate",
                ct2 => MeasureShardAsync(shard, adminConnString(shard), opts.Detailed, ct2), ct);
            stats.Add(s);
        }

        var tooSmall = stats.Where(s => s.TxRows < MinRowsForCalibration).ToList();
        if (tooSmall.Count > 0)
        {
            Console.WriteLine($"[✗] Calibration needs at least {MinRowsForCalibration:N0} transaction rows per shard to be meaningful.");
            foreach (var s in tooSmall)
            {
                Console.WriteLine($"    - {s.Database}: {s.TxRows:N0} rows");
            }
            Console.WriteLine("    Run seed first, e.g.:  dotnet run --project ./ShardSeeder/ShardSeeder.csproj -- seed");
            return 1;
        }

        Console.WriteLine($"    {"shard",-22} {"tx rows",12} {"reserved",12} {"bytes/row",10} {"proj. max rows",15} {"% of cap",9}");
        Console.WriteLine($"    {new string('─', 22)} {new string('─', 12)} {new string('─', 12)} {new string('─', 10)} {new string('─', 15)} {new string('─', 9)}");

        foreach (var s in stats)
        {
            var bytesPerRow = s.TxReservedKb * 1024.0 / s.TxRows;
            var budgetBytes = s.MaxSizeBytes * CapacityHeadroom - s.OtherReservedKb * 1024.0;
            var projectedMaxRows = (long)(budgetBytes / bytesPerRow);
            var pctUsed = 100.0 * (s.TxReservedKb + s.OtherReservedKb) * 1024.0 / s.MaxSizeBytes;

            Console.WriteLine($"    {s.Database,-22} {s.TxRows,12:N0} {FormatSize(s.TxReservedKb * 1024),12} "
                              + $"{bytesPerRow,10:N0} {projectedMaxRows,15:N0} {pctUsed,8:0.00}%");

            if (s.AvgRecordBytes is double avg)
            {
                Console.WriteLine($"    {"",-22} clustered-leaf avg record: {avg:N0} B "
                                  + "(data row only — the all-in figure above also carries the six NC indexes)");
            }
        }

        Console.WriteLine();
        Console.WriteLine($"    Projection = ({CapacityHeadroom:P0} of MaxSizeInBytes − other tables' reserved pages) ÷ all-in bytes/row.");
        Console.WriteLine("    Treat it as an order-of-magnitude guide: page-fill noise shrinks as row volume grows.\n");
        Console.WriteLine("[✓] Calibration complete\n");
        return 0;
    }

    static async Task<ShardStats> MeasureShardAsync(ShardTarget shard, string connString,
                                                    bool detailed, CancellationToken ct)
    {
        using var conn = new SqlConnection(connString);
        await conn.OpenAsync(ct);

        long txRows = 0, txReservedKb = 0, otherReservedKb = 0, maxSizeBytes = 0;

        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandTimeout = 120;
            cmd.CommandText = """
                SELECT t.name,
                       SUM(ps.reserved_page_count) * 8 AS reserved_kb,
                       SUM(CASE WHEN ps.index_id IN (0, 1) THEN ps.row_count ELSE 0 END) AS row_cnt
                FROM sys.dm_db_partition_stats ps
                JOIN sys.tables t ON t.object_id = ps.object_id
                WHERE t.name IN ('tbl_transactions', 'tbl_users', 'tbl_bulk_transactions', 'tbl_currencies')
                GROUP BY t.name;

                SELECT CAST(DATABASEPROPERTYEX(DB_NAME(), 'MaxSizeInBytes') AS BIGINT);
                """;
            using var r = await cmd.ExecuteReaderAsync(ct);
            while (await r.ReadAsync(ct))
            {
                var table = r.GetString(0);
                var reservedKb = r.GetInt64(1);
                if (table == "tbl_transactions")
                {
                    txReservedKb = reservedKb;
                    txRows = r.GetInt64(2);
                }
                else
                {
                    otherReservedKb += reservedKb;
                }
            }
            await r.NextResultAsync(ct);
            await r.ReadAsync(ct);
            maxSizeBytes = r.GetInt64(0);
        }

        double? avgRecordBytes = null;
        if (detailed && txRows > 0)
        {
            using var cmd = conn.CreateCommand();
            // SAMPLED, not LIMITED: LIMITED returns NULL for avg_record_size_in_bytes.
            // Fine at demo volumes; at millions of rows on Basic this pass gets slow —
            // that is why it hides behind --detailed.
            cmd.CommandTimeout = 300;
            cmd.CommandText = """
                SELECT AVG(avg_record_size_in_bytes)
                FROM sys.dm_db_index_physical_stats(DB_ID(), OBJECT_ID('dbo.tbl_transactions'), 1, NULL, 'SAMPLED');
                """;
            var result = await cmd.ExecuteScalarAsync(ct);
            if (result is not null && result is not DBNull)
            {
                avgRecordBytes = Convert.ToDouble(result);
            }
        }

        return new ShardStats(shard.Database, txRows, txReservedKb, otherReservedKb, maxSizeBytes, avgRecordBytes);
    }

    static string FormatSize(long bytes) => bytes switch
    {
        >= 1L << 30 => $"{bytes / (double)(1L << 30):0.0} GB",
        >= 1L << 20 => $"{bytes / (double)(1L << 20):0.0} MB",
        >= 1L << 10 => $"{bytes / (double)(1L << 10):0.0} KB",
        _ => $"{bytes} B",
    };
}
