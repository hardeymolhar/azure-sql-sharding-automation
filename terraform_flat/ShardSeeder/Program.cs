using Microsoft.Azure.SqlDatabase.ElasticScale.ShardManagement;

namespace ShardSeeder;

/// <summary>
/// Thin entry point: parse arguments, resolve credentials the same way the
/// Phase-1 bootstrap does, connect to the existing Shard Map Manager (never
/// create one — that is RangeShardingDemo's job), and dispatch.
/// </summary>
class Program
{
    const string ShardMapName = "CustomerShardMap";

    static async Task<int> Main(string[] args)
    {
        try
        {
            var opts = ParseArgs(args);
            if (opts is null)
            {
                PrintUsage();
                return 1;
            }
            if (opts.Command == "help")
            {
                PrintUsage();
                return 0;
            }

            Console.WriteLine("=== Phase 4: Shard Data Seeding ===\n");

            var config = ShardingCredentials.ReadConfigFromEnvironment();
            if (config is null)
            {
                return 1;
            }

            Console.WriteLine("[✓] Configuration loaded from environment");
            Console.WriteLine($"    Server: {config.SqlServer}");
            Console.WriteLine($"    SMM Database: {config.SmmDatabase}\n");

            var sqlPassword = await ShardingCredentials.GetSqlPasswordAsync(config.KeyVaultUrl, config.SecretName);
            if (sqlPassword is null)
            {
                return 1;
            }

            // The catalog connection string is the exact one the Phase-1 bootstrap
            // prints in its "Populate data (Phase 3)" next-steps guidance; every
            // row this program writes is routed through the range mappings it holds.
            var catalogConnString = ShardingCredentials.BuildConnectionString(
                config.SqlServer, config.SmmDatabase, config.SqlLogin, sqlPassword);
            var credsOnlyConnString = ShardingCredentials.BuildCredentialsOnlyConnectionString(
                config.SqlLogin, sqlPassword);

            Console.WriteLine("[*] Connecting to the Shard Map Manager...");
            Console.WriteLine($"    {ShardingCredentials.BuildDisplayConnectionString(config.SqlServer, config.SmmDatabase, config.SqlLogin, config.SecretName)}");

            if (!ShardMapManagerFactory.TryGetSqlShardMapManager(
                    catalogConnString, ShardMapManagerLoadPolicy.Lazy, out var smm))
            {
                Console.WriteLine("[✗] No Shard Map Manager exists in the catalog database.");
                Console.WriteLine("    Run ./db_sharding.sh (Phase 1 bootstrap) first.");
                return 1;
            }
            Console.WriteLine("[✓] Connected to existing Shard Map Manager");

            if (!smm.TryGetRangeShardMap<int>(ShardMapName, out var shardMap))
            {
                Console.WriteLine($"[✗] Shard map '{ShardMapName}' not found.");
                Console.WriteLine("    Run ./db_sharding.sh (Phase 1 bootstrap) first.");
                return 1;
            }

            var targets = BuildTargets(shardMap, opts);
            if (targets.Count == 0)
            {
                Console.WriteLine($"[✗] '{ShardMapName}' has no range mappings"
                                  + (opts.ShardFilter.Count > 0 ? " matching the --shard filter." : "."));
                Console.WriteLine("    Run ./db_sharding.sh (Phase 1 bootstrap) first.");
                return 1;
            }

            Console.WriteLine($"[✓] {ShardMapName}: {targets.Count} shard(s); every row routes through its range mappings");
            foreach (var t in targets)
            {
                Console.WriteLine($"    - {t.Database}: {t.FormatBands()}");
            }
            Console.WriteLine();

            string AdminConnString(ShardTarget t) =>
                ShardingCredentials.BuildConnectionString(t.Location.Server, t.Database, config.SqlLogin, sqlPassword);

            var retry = new RetryPolicy();
            var checkpoints = new CheckpointStore(opts);
            var seeder = new Seeder(shardMap, targets, opts, credsOnlyConnString, AdminConnString, checkpoints, retry);

            if (opts.Reset)
            {
                return await seeder.ResetAsync(CancellationToken.None);
            }

            switch (opts.Command)
            {
                case "seed":
                {
                    var rc = await seeder.RunAsync(CancellationToken.None);
                    if (rc != 0) return rc;
                    if (opts.NoVerify) return 0;
                    return await Verification.RunAsync(shardMap, targets, opts, credsOnlyConnString,
                                                       AdminConnString, opts.RowsPerShard, retry, CancellationToken.None);
                }
                case "verify":
                {
                    // Exact-count assertions only make sense when a matching, fully
                    // completed seed run is on record; otherwise report counts as-is.
                    int? expected =
                        checkpoints.ExistedOnDisk
                        && checkpoints.ParametersMatch(opts)
                        && targets.All(t => checkpoints.IsComplete(t.Database))
                            ? opts.RowsPerShard
                            : null;
                    return await Verification.RunAsync(shardMap, targets, opts, credsOnlyConnString,
                                                       AdminConnString, expected, retry, CancellationToken.None);
                }
                case "calibrate":
                    return await Calibration.RunAsync(targets, opts, AdminConnString, retry, CancellationToken.None);
                default:
                    PrintUsage();
                    return 1;
            }
        }
        catch (Exception ex)
        {
            Console.WriteLine($"\n[✗] FATAL ERROR: {ex.Message}");
            Console.WriteLine($"\nStack Trace:\n{ex.StackTrace}");
            return 1;
        }
    }

    static List<ShardTarget> BuildTargets(RangeShardMap<int> shardMap, SeederOptions opts)
    {
        // Grouped by location rather than assuming one band per shard, so a
        // split/merged map still seeds correctly.
        var targets = shardMap.GetMappings()
            .GroupBy(m => m.Shard.Location)
            .Select(g => new ShardTarget(
                g.Key,
                g.Key.Database,
                g.Select(m => (m.Value.Low, m.Value.High)).OrderBy(b => b.Low).ToList()))
            .OrderBy(t => t.Bands[0].Low)
            .ToList();

        if (opts.ShardFilter.Count > 0)
        {
            targets = targets
                .Where(t => opts.ShardFilter.Contains(t.Database, StringComparer.OrdinalIgnoreCase))
                .ToList();
        }
        return targets;
    }

    static SeederOptions? ParseArgs(string[] args)
    {
        var command = "seed";
        var commandSet = false;
        int rows = 10_000, users = 500, chunk = 2_000, seed = 20_260_810;
        var shardFilter = new List<string>();
        bool noVerify = false, reset = false, detailed = false;

        for (var i = 0; i < args.Length; i++)
        {
            switch (args[i])
            {
                case "seed":
                case "calibrate":
                case "verify":
                    if (commandSet)
                    {
                        Console.WriteLine($"ERROR: more than one command given ('{command}' and '{args[i]}').");
                        return null;
                    }
                    command = args[i];
                    commandSet = true;
                    break;
                case "--rows":
                    if (!TryIntArg(args, ref i, out rows)) return null;
                    break;
                case "--users":
                    if (!TryIntArg(args, ref i, out users)) return null;
                    break;
                case "--chunk":
                    if (!TryIntArg(args, ref i, out chunk)) return null;
                    break;
                case "--seed":
                    if (!TryIntArg(args, ref i, out seed)) return null;
                    break;
                case "--shard":
                    if (i + 1 >= args.Length)
                    {
                        Console.WriteLine("ERROR: --shard requires a database name.");
                        return null;
                    }
                    shardFilter.Add(args[++i]);
                    break;
                case "--no-verify":
                    noVerify = true;
                    break;
                case "--reset":
                    reset = true;
                    break;
                case "--detailed":
                    detailed = true;
                    break;
                case "--help":
                case "-h":
                    return new SeederOptions("help", rows, users, chunk, seed, shardFilter, noVerify, reset, detailed);
                default:
                    Console.WriteLine($"ERROR: unknown argument '{args[i]}'.");
                    return null;
            }
        }

        return new SeederOptions(command, rows, users, chunk, seed, shardFilter, noVerify, reset, detailed);
    }

    static bool TryIntArg(string[] args, ref int i, out int value)
    {
        value = 0;
        if (i + 1 >= args.Length || !int.TryParse(args[i + 1], out value) || value < 1)
        {
            Console.WriteLine($"ERROR: {args[i]} requires a positive integer.");
            return false;
        }
        i++;
        return true;
    }

    static void PrintUsage()
    {
        Console.WriteLine("""
ShardSeeder — seed, verify, and calibrate the sharded demo databases.
Routes every row through the CustomerShardMap range mappings (data-dependent routing).

Usage:
  dotnet run --project ./ShardSeeder/ShardSeeder.csproj -- [command] [options]

Commands:
  seed        Seed users, bulk batches, and transactions into every shard (default)
  calibrate   Measure row footprint and project rows-to-2GB per shard (needs seeded data)
  verify      Row counts, band conformance, FK orphans, DDR routing spot-check

Options:
  --rows <n>       Transaction rows per shard              (default 10000)
  --users <n>      Customers per shard in the pool         (default 500)
  --chunk <n>      Rows per checkpointed chunk/transaction (default 2000)
  --seed <n>       Master PRNG seed                        (default 20260810)
  --shard <db>     Restrict to one shard database (repeatable)
  --no-verify      Skip the automatic verify after seed
  --reset          DELETE seeded rows (FK-reverse order) and the checkpoint, then exit
  --detailed       (calibrate) add a SAMPLED physical-stats pass
  --help, -h       This text

Environment (exported by db_sharding.sh from `terraform output`):
  SQL_LOGIN, SQL_SERVER, SQL_SMM_DATABASE, KEY_VAULT_URL
  (optional: SQL_PASSWORD_SECRET_NAME, SHARDSEEDER_CHECKPOINT_PATH)

Safe to re-run: interrupted runs resume from the checkpoint; completed runs are a no-op.
A checkpoint that outlives the databases (lab rebuild) is detected against the data
and discarded automatically — the affected shards simply reseed.
""");
    }
}
