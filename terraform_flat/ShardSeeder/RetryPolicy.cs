using System.ComponentModel;
using Microsoft.Data.SqlClient;

namespace ShardSeeder;

/// <summary>
/// Transient-fault handling sized for Basic tier (5 DTU): generous backoff,
/// because the most common failure here is throttling, and throttled databases
/// need breathing room, not hammering.
///
/// The retried delegate must own its ENTIRE unit of work — open connection,
/// probe, begin transaction, write, commit — and must create its connection
/// inside the delegate. A connection that survived a 40613 is poisoned; reusing
/// it across attempts turns one transient error into a permanent one.
/// </summary>
internal sealed class RetryPolicy
{
    readonly int _maxAttempts;
    readonly TimeSpan _baseDelay;
    readonly TimeSpan _maxDelay;

    public RetryPolicy(int maxAttempts = 5, TimeSpan? baseDelay = null, TimeSpan? maxDelay = null)
    {
        _maxAttempts = maxAttempts;
        _baseDelay = baseDelay ?? TimeSpan.FromSeconds(2);
        _maxDelay = maxDelay ?? TimeSpan.FromSeconds(60);
    }

    // Azure SQL transient error numbers. The list follows Microsoft's guidance
    // for elastic/Basic tiers plus the connection-drop class:
    //   4060/40197/40501/40613/40540  service busy, failover, throttling
    //   49918/49919/49920             cannot process request, too many operations
    //   10928/10929                   resource limits (DTU) reached
    //   1205                          deadlock victim
    //   233/64/20/121/10053/10054/10060  connection drops and resets
    //   -2/258                        client-side timeouts
    static readonly HashSet<int> TransientSqlErrors = new()
    {
        4060, 40197, 40501, 40613, 40540, 49918, 49919, 49920,
        10928, 10929, 1205, 233, 64, 20, 121, 10053, 10054, 10060, -2, 258,
    };

    // Errors after which the pooled physical connection may be dead: clear the
    // pool so the next attempt dials fresh instead of drawing a corpse.
    static readonly HashSet<int> ConnectionDropErrors = new() { 40613, 40197, 233, 64, 10053, 10054, 10060 };

    static readonly HashSet<int> UniqueViolationErrors = new() { 2601, 2627 };

    /// <summary>A unique-key violation — permanent by definition; the Seeder prints
    /// checkpoint-desync guidance when it sees one.</summary>
    internal static bool IsUniqueViolation(Exception ex) => HasError(ex, UniqueViolationErrors);

    public async Task ExecuteAsync(string label, Func<CancellationToken, Task> action, CancellationToken ct)
    {
        await ExecuteAsync<object?>(label, async c => { await action(c); return null; }, ct);
    }

    public async Task<T> ExecuteAsync<T>(string label, Func<CancellationToken, Task<T>> action, CancellationToken ct)
    {
        for (var attempt = 1; ; attempt++)
        {
            try
            {
                return await action(ct);
            }
            catch (Exception ex) when (attempt < _maxAttempts && IsTransient(ex))
            {
                var delay = Delay(attempt);
                Console.WriteLine($"    [!] {label}: attempt {attempt}/{_maxAttempts} failed ({Describe(ex)}) — retrying in {delay.TotalSeconds:0.#}s");

                if (HasError(ex, ConnectionDropErrors))
                {
                    // The pool key is the routed connection string the elastic client
                    // built internally, which we never see — clearing all pools is the
                    // only reliable option, and this is a single-purpose console tool.
                    SqlConnection.ClearAllPools();
                }

                await Task.Delay(delay, ct);
            }
        }
    }

    TimeSpan Delay(int attempt)
    {
        var exp = TimeSpan.FromMilliseconds(_baseDelay.TotalMilliseconds * Math.Pow(2, attempt - 1));
        if (exp > _maxDelay) exp = _maxDelay;
        return exp + TimeSpan.FromMilliseconds(Random.Shared.Next(0, 1000));
    }

    internal static bool IsTransient(Exception ex)
    {
        // A unique-key violation is a permanent fact about the data, never a blip.
        // It means the checkpoint and the committed rows have diverged — retrying
        // would fail forever, so surface it immediately (Seeder prints guidance).
        if (IsUniqueViolation(ex))
        {
            return false;
        }

        foreach (var e in Flatten(ex))
        {
            switch (e)
            {
                case SqlException sql:
                    if (TransientSqlErrors.Contains(sql.Number)) return true;
                    foreach (SqlError err in sql.Errors)
                    {
                        if (TransientSqlErrors.Contains(err.Number)) return true;
                    }
                    break;
                case TimeoutException:
                    return true;
                case Win32Exception win32 when win32.NativeErrorCode == 258:
                    return true;
            }
        }

        return false;
    }

    static bool HasError(Exception ex, HashSet<int> numbers)
    {
        foreach (var e in Flatten(ex))
        {
            if (e is not SqlException sql) continue;
            if (numbers.Contains(sql.Number)) return true;
            foreach (SqlError err in sql.Errors)
            {
                if (numbers.Contains(err.Number)) return true;
            }
        }
        return false;
    }

    static IEnumerable<Exception> Flatten(Exception ex)
    {
        var stack = new Stack<Exception>();
        stack.Push(ex);
        while (stack.Count > 0)
        {
            var current = stack.Pop();
            yield return current;
            if (current is AggregateException agg)
            {
                foreach (var inner in agg.InnerExceptions) stack.Push(inner);
            }
            else if (current.InnerException is not null)
            {
                stack.Push(current.InnerException);
            }
        }
    }

    static string Describe(Exception ex)
    {
        foreach (var e in Flatten(ex))
        {
            if (e is SqlException sql) return $"SQL {sql.Number}: {FirstLine(sql.Message)}";
        }
        return $"{ex.GetType().Name}: {FirstLine(ex.Message)}";
    }

    static string FirstLine(string s)
    {
        var i = s.IndexOf('\n');
        var line = i < 0 ? s : s[..i];
        return line.Length > 120 ? line[..120] + "…" : line;
    }
}
