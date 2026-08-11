using System.Data;

namespace ShardSeeder;

/// <summary>
/// Streaming IDataReader over synthetic tbl_transactions rows for SqlBulkCopy.
/// Rows are never materialized: Read() regenerates the current row from the
/// chunk's deterministic RNG, so memory stays O(1) at any --rows value.
///
/// Determinism contract (the checkpoint/resume design depends on it):
///   * every RNG draw happens in the fixed order coded in GenerateRow — adding,
///     removing, or reordering a draw changes every subsequent value in the chunk;
///   * fields that must be predictable WITHOUT replaying the RNG — reference,
///     external reference, batch attachment — derive from the global per-shard
///     ordinal `r` alone, via modular arithmetic:
///       r % 10 == 9  →  transaction_reference NULL   (10%, filtered unique index)
///       r % 10 <  7  →  external reference present   (70%, filtered index)
///       r % 10 == 5  →  row belongs to its customer's bulk batch (10%)
///     Ordinals never repeat across committed chunks, so TXN-{band}-{r} can never
///     collide with a previously committed row, even across resumed runs.
///
/// The IDENTITY column `id` deliberately does not exist here; Seeder maps every
/// reader column by name and never sets KeepIdentity, so the server assigns ids.
/// </summary>
internal sealed class TransactionDataReader : IDataReader
{
    static readonly string[] TxTypes = { "Transfer", "BillPayment", "Airtime", "SalaryBatch", "CardFunding" };
    static readonly string[] TxSubTypes = { "Intra", "Inter", "International", "Wallet", "Utility" };
    static readonly string[] Currencies = { "NGN", "USD", "GBP", "EUR", "ZAR", "KES", "GHS" }; // the 7 seeded by shard-tables.sql
    static readonly string?[] FinalStatuses =
        { "Completed", "Completed", "Completed", "Completed", "Completed", "Completed", "Failed", "Pending", null, null };

    static readonly DateTime BaseDate = new(2026, 1, 1, 0, 0, 0, DateTimeKind.Utc);

    sealed record ColumnDef(string Name, Type ClrType);

    static readonly ColumnDef[] Columns =
    {
        new("customer_id", typeof(int)),
        new("transaction_type", typeof(string)),
        new("transaction_sub_type", typeof(string)),
        new("amount", typeof(decimal)),
        new("charged_fee", typeof(decimal)),
        new("currency_code", typeof(string)),
        new("user_name", typeof(string)),
        new("source_account_number", typeof(string)),
        new("destination_account_number", typeof(string)),
        new("transaction_reference", typeof(string)),
        new("transaction_external_reference", typeof(string)),
        new("batch_id", typeof(string)),
        new("transaction_request_date", typeof(DateTime)),
        new("transaction_final_status", typeof(string)),
        new("narration", typeof(string)),
        new("created_by", typeof(string)),
        new("created_on", typeof(DateTime)),
    };

    public static IReadOnlyList<string> ColumnNames { get; } = Columns.Select(c => c.Name).ToList();

    readonly ShardPlan _plan;
    readonly Random _rng;
    readonly int _rowCount;
    readonly long _firstOrdinal;
    readonly Action<int>? _onCustomerRouted;

    readonly object[] _values = new object[Columns.Length];
    int _rowsRead;
    bool _closed;

    public TransactionDataReader(ShardPlan plan, int chunkIndex, int rowCount, long firstOrdinal,
                                 Action<int>? onCustomerRouted = null)
    {
        _plan = plan;
        _rng = plan.RngForChunk(chunkIndex);
        _rowCount = rowCount;
        _firstOrdinal = firstOrdinal;
        _onCustomerRouted = onCustomerRouted;
    }

    /// <summary>Shard key of the row most recently produced by Read().</summary>
    public int CurrentCustomerId => (int)_values[0];

    /// <summary>transaction_reference of the current row, or null (used by the resume probe).</summary>
    public string? CurrentReference => _values[9] is DBNull ? null : (string)_values[9];

    public bool Read()
    {
        if (_closed || _rowsRead >= _rowCount) return false;
        GenerateRow(_firstOrdinal + _rowsRead);
        _rowsRead++;
        return true;
    }

    void GenerateRow(long r)
    {
        // Fixed draw order — see the determinism contract above.
        var customerId = _plan.CustomerPool[_rng.Next(_plan.CustomerPool.Count)];
        var usernames = _plan.UsernamesFor(customerId);
        var userName = usernames[_rng.Next(usernames.Count)];
        var txType = TxTypes[_rng.Next(TxTypes.Length)];
        var subType = TxSubTypes[_rng.Next(TxSubTypes.Length)];
        var amount = _rng.Next(100, 5_000_001) / 100m;
        var currency = Currencies[_rng.Next(Currencies.Length)];
        var srcAcct = _rng.NextInt64(1_000_000_000L, 10_000_000_000L).ToString();
        var dstAcct = _rng.NextInt64(1_000_000_000L, 10_000_000_000L).ToString();
        var requestDate = BaseDate.AddMinutes(_rng.Next(0, 260_000));
        var status = FinalStatuses[_rng.Next(FinalStatuses.Length)];
        var createdOn = requestDate.AddSeconds(_rng.Next(1, 120));

        // The map, not this generator, is the authority on placement: every row's
        // key is pushed through the routing assertion the Seeder installs.
        _onCustomerRouted?.Invoke(customerId);

        var slot = r % 10;
        var reference = slot == 9 ? null : _plan.ReferenceFor(r);
        var externalRef = slot < 7 ? $"EXT-{_plan.BandLow}-{r:D9}" : null;
        var batchId = slot == 5 ? _plan.BatchIdFor(customerId) : null;

        _values[0] = customerId;
        _values[1] = txType;
        _values[2] = subType;
        _values[3] = amount;
        _values[4] = Math.Round(amount * 0.005m, 4);
        _values[5] = currency;
        _values[6] = userName;
        _values[7] = srcAcct;
        _values[8] = dstAcct;
        _values[9] = (object?)reference ?? DBNull.Value;
        _values[10] = (object?)externalRef ?? DBNull.Value;
        _values[11] = (object?)batchId ?? DBNull.Value;
        _values[12] = requestDate;
        _values[13] = (object?)status ?? DBNull.Value;
        _values[14] = $"Synthetic {txType}/{subType} for customer {customerId} — seeded load row {r}";
        _values[15] = "ShardSeeder";
        _values[16] = createdOn;
    }

    // --- IDataRecord members SqlBulkCopy actually uses -----------------------

    public int FieldCount => Columns.Length;

    public object GetValue(int i) => _values[i];

    public bool IsDBNull(int i) => _values[i] is DBNull;

    public string GetName(int i) => Columns[i].Name;

    public Type GetFieldType(int i) => Columns[i].ClrType;

    public int GetOrdinal(string name)
    {
        for (var i = 0; i < Columns.Length; i++)
        {
            if (string.Equals(Columns[i].Name, name, StringComparison.OrdinalIgnoreCase)) return i;
        }
        throw new IndexOutOfRangeException($"Column '{name}' does not exist in TransactionDataReader.");
    }

    public int GetValues(object[] values)
    {
        var n = Math.Min(values.Length, _values.Length);
        Array.Copy(_values, values, n);
        return n;
    }

    public string GetDataTypeName(int i) => Columns[i].ClrType.Name;

    public object this[int i] => GetValue(i);
    public object this[string name] => GetValue(GetOrdinal(name));

    // --- IDataReader plumbing -------------------------------------------------

    public int Depth => 0;
    public int RecordsAffected => -1;
    public bool IsClosed => _closed;
    public bool NextResult() => false;
    public DataTable? GetSchemaTable() => null; // not consulted for IDataReader sources
    public void Close() => _closed = true;
    public void Dispose() => Close();

    // --- Typed getters SqlBulkCopy never calls for an object-valued source ----

    static NotSupportedException NotSupported() =>
        new("TransactionDataReader supports only the members SqlBulkCopy uses (GetValue/IsDBNull/ordinals).");

    public bool GetBoolean(int i) => throw NotSupported();
    public byte GetByte(int i) => throw NotSupported();
    public long GetBytes(int i, long fieldOffset, byte[]? buffer, int bufferoffset, int length) => throw NotSupported();
    public char GetChar(int i) => throw NotSupported();
    public long GetChars(int i, long fieldoffset, char[]? buffer, int bufferoffset, int length) => throw NotSupported();
    public IDataReader GetData(int i) => throw NotSupported();
    public DateTime GetDateTime(int i) => throw NotSupported();
    public decimal GetDecimal(int i) => throw NotSupported();
    public double GetDouble(int i) => throw NotSupported();
    public float GetFloat(int i) => throw NotSupported();
    public Guid GetGuid(int i) => throw NotSupported();
    public short GetInt16(int i) => throw NotSupported();
    public int GetInt32(int i) => throw NotSupported();
    public long GetInt64(int i) => throw NotSupported();
    public string GetString(int i) => throw NotSupported();
}
