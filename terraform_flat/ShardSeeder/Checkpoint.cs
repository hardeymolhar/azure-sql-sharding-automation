using System.Text.Json;
using System.Text.Json.Serialization;

namespace ShardSeeder;

/// <summary>
/// Per-shard resume state. Users/batches are idempotent statement-level inserts,
/// so a boolean phase flag suffices; transactions load in atomic chunks, so
/// NextChunk is the exact resume point.
/// </summary>
internal sealed record ShardCheckpoint(
    string Database,
    bool UsersDone,
    bool BatchesDone,
    int NextChunk,
    string? CompletedUtc)
{
    public static ShardCheckpoint New(string database) => new(database, false, false, 0, null);
}

internal sealed record CheckpointFile(
    int MasterSeed,
    int RowsPerShard,
    int UsersPerShard,
    int ChunkRows,
    string CreatedUtc,
    Dictionary<string, ShardCheckpoint> Shards);

/// <summary>
/// JSON checkpoint on disk. Everything the seeder generates is a pure function
/// of (masterSeed, rowsPerShard, usersPerShard, chunkRows, shard bands), so the
/// checkpoint records those parameters and REFUSES to resume under different
/// ones — a changed parameter would remap ordinals to different transaction
/// references and guarantee unique-index collisions against committed rows.
/// </summary>
internal sealed class CheckpointStore
{
    public const string DefaultFileName = ".shardseeder-checkpoint.json";

    static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        WriteIndented = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
    };

    readonly string _path;
    CheckpointFile _file;

    public string Path => _path;

    public CheckpointStore(SeederOptions opts, string? path = null)
    {
        _path = path
            ?? Environment.GetEnvironmentVariable("SHARDSEEDER_CHECKPOINT_PATH")
            ?? DefaultFileName;

        var existing = Load(_path);
        if (existing is not null)
        {
            _file = existing;
        }
        else
        {
            _file = new CheckpointFile(
                opts.MasterSeed, opts.RowsPerShard, opts.UsersPerShard, opts.ChunkRows,
                DateTime.UtcNow.ToString("O"), new Dictionary<string, ShardCheckpoint>());
        }
    }

    static CheckpointFile? Load(string path)
    {
        if (!File.Exists(path)) return null;
        try
        {
            return JsonSerializer.Deserialize<CheckpointFile>(File.ReadAllText(path), JsonOptions);
        }
        catch (JsonException)
        {
            // A torn or hand-mangled file cannot be trusted as a resume point.
            throw new InvalidOperationException(
                $"Checkpoint file '{path}' is not valid JSON. Delete it (or run --reset) and rerun.");
        }
    }

    public bool ExistedOnDisk => File.Exists(_path);

    public bool ParametersMatch(SeederOptions o) =>
        _file.MasterSeed == o.MasterSeed
        && _file.RowsPerShard == o.RowsPerShard
        && _file.UsersPerShard == o.UsersPerShard
        && _file.ChunkRows == o.ChunkRows;

    public string ParameterSummary() =>
        $"seed={_file.MasterSeed} rows={_file.RowsPerShard} users={_file.UsersPerShard} chunk={_file.ChunkRows}";

    public ShardCheckpoint GetOrNew(string database) =>
        _file.Shards.TryGetValue(database, out var cp) ? cp : ShardCheckpoint.New(database);

    public bool IsComplete(string database) =>
        _file.Shards.TryGetValue(database, out var cp) && cp.CompletedUtc is not null;

    public void Save(ShardCheckpoint cp)
    {
        _file.Shards[cp.Database] = cp;
        WriteAtomic();
    }

    public void Delete()
    {
        if (File.Exists(_path)) File.Delete(_path);
        _file = _file with { Shards = new Dictionary<string, ShardCheckpoint>() };
    }

    void WriteAtomic()
    {
        // Write-then-move so a crash mid-write can never leave a half-written
        // checkpoint masquerading as a valid one.
        var tmp = _path + ".tmp";
        File.WriteAllText(tmp, JsonSerializer.Serialize(_file, JsonOptions));
        File.Move(tmp, _path, overwrite: true);
    }
}
