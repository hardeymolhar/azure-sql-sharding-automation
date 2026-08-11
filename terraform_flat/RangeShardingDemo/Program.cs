using System;
using System.Collections.Generic;
using System.Threading.Tasks;
using Azure;
using Azure.Identity;
using Azure.Security.KeyVault.Secrets;
using Microsoft.Azure.SqlDatabase.ElasticScale.ShardManagement;

class Program
{
    // Default name of the Key Vault secret holding the SQL admin password. Matches
    // azurerm_key_vault_secret.sql_admin_password in terraform_flat/security.tf:132.
    // Overridable via SQL_PASSWORD_SECRET_NAME so db_sharding.sh and this program
    // cannot drift apart on the name.
    const string DefaultPasswordSecretName = "sql-admin-password";

    static async Task Main(string[] args)
    {
        try
        {
            Console.WriteLine("=== Phase 1: Shard Map Manager Initialization ===\n");

            // Step 1: Read non-secret configuration from environment.
            //
            // The password is deliberately NOT here. It used to be read from
            // SQL_PASSWORD, which meant the operator had to export the SQL admin
            // password by hand -- leaving it in shell history, in the environment of
            // every child process, and visible in `ps -e`. It is now fetched from Key
            // Vault below, so it exists only as a local string inside this process.
            var sqlLogin = Environment.GetEnvironmentVariable("SQL_LOGIN");
            var sqlServer = Environment.GetEnvironmentVariable("SQL_SERVER");
            var smmDatabase = Environment.GetEnvironmentVariable("SQL_SMM_DATABASE");
            var keyVaultUrl = Environment.GetEnvironmentVariable("KEY_VAULT_URL");

            var secretName = Environment.GetEnvironmentVariable("SQL_PASSWORD_SECRET_NAME");
            if (string.IsNullOrEmpty(secretName))
            {
                secretName = DefaultPasswordSecretName;
            }

            if (string.IsNullOrEmpty(sqlLogin) || string.IsNullOrEmpty(keyVaultUrl)
                || string.IsNullOrEmpty(sqlServer) || string.IsNullOrEmpty(smmDatabase))
            {
                Console.WriteLine("ERROR: Missing environment variables.");
                Console.WriteLine("Set: SQL_LOGIN, SQL_SERVER, SQL_SMM_DATABASE, KEY_VAULT_URL");
                Console.WriteLine("(optional: SQL_PASSWORD_SECRET_NAME, defaults to "
                                  + $"'{DefaultPasswordSecretName}')");
                Console.WriteLine("\nRun ./db_sharding.sh rather than setting these by hand -- it");
                Console.WriteLine("sources every value from `terraform output`.");
                return;
            }

            Console.WriteLine($"[✓] Configuration loaded from environment");
            Console.WriteLine($"    Server: {sqlServer}");
            Console.WriteLine($"    SMM Database: {smmDatabase}\n");

            // Step 2: Fetch the SQL admin password from Key Vault.
            //
            // DefaultAzureCredential's chain includes AzureCliCredential, which is what
            // picks up the operator's `az login` session. That matters here: the sandbox
            // is identity-restricted (no service principals, no OIDC), so the interactive
            // identity is the only one available -- and it is the same identity Terraform
            // granted Get/List on secrets at security.tf:65-83.
            var sqlPassword = await GetSqlPasswordAsync(keyVaultUrl, secretName);
            if (sqlPassword is null)
            {
                Environment.Exit(1);
            }

            // Step 3: Build connection string to SMM database
            var catalogConnString = BuildConnectionString(sqlServer, smmDatabase, sqlLogin, sqlPassword);

            // A display-only twin, built through the SAME helper with a placeholder in the
            // password position. This is what gets printed later: constructing it separately
            // means the printed string never holds the password, so there is nothing to
            // accidentally redact.
            var displayConnString = BuildConnectionString(
                sqlServer, smmDatabase, sqlLogin, $"<from Key Vault secret: {secretName}>");

            // Step 4: Get or create ShardMapManager
            Console.WriteLine("[*] Initializing Shard Map Manager...");
            ShardMapManager smm = null;

            if (ShardMapManagerFactory.TryGetSqlShardMapManager(
                    catalogConnString, 
                    ShardMapManagerLoadPolicy.Lazy, 
                    out var existingSmm))
            {
                smm = existingSmm;
                Console.WriteLine("[✓] Connected to existing Shard Map Manager\n");
            }
            else
            {
                Console.WriteLine("[*] Creating new Shard Map Manager...");
                smm = ShardMapManagerFactory.CreateSqlShardMapManager(catalogConnString);
                Console.WriteLine("[✓] Shard Map Manager created\n");
            }

            // Step 5: Create or get the RangeShardMap<int> for CustomerShardMap
            Console.WriteLine("[*] Creating CustomerShardMap (shard key: CustomerId as int)...");
            RangeShardMap<int> shardMap = null;

            if (smm.TryGetRangeShardMap<int>("CustomerShardMap", out var existingMap))
            {
                shardMap = existingMap;
                Console.WriteLine("[✓] Shard map 'CustomerShardMap' already exists\n");
            }
            else
            {
                shardMap = smm.CreateRangeShardMap<int>("CustomerShardMap");
                Console.WriteLine("[✓] Shard map 'CustomerShardMap' created\n");
            }

            // Step 6: Define shard locations (5 databases), each owning a contiguous
            // band of customer IDs. Range<int> is low-inclusive, high-exclusive:
            // [1, 400k) on shard 0, [400k, 800k) on shard 1, ... [1.6M, 2M) on shard 4.
            var shardLocations = new List<(string DatabaseName, int ShardNumber, int RangeLow, int RangeHigh)>
            {
                ("demo-db-shard-00", 0, 1,         400_000),
                ("demo-db-shard-01", 1, 400_000,   800_000),
                ("demo-db-shard-02", 2, 800_000,   1_200_000),
                ("demo-db-shard-03", 3, 1_200_000, 1_600_000),
                ("demo-db-shard-04", 4, 1_600_000, 2_000_000)
            };

            // Step 7: Register each shard
            Console.WriteLine("[*] Registering shards...");
            var registeredShards = new List<Shard>();

            foreach (var (dbName, shardNum, _, _) in shardLocations)
            {
                try
                {
                    var shardLocation = new ShardLocation(sqlServer, dbName);

                    // Check if shard already exists
                    if (shardMap.TryGetShard(shardLocation, out var existingShard))
                    {
                        Console.WriteLine($"    [✓] Shard {shardNum}: {dbName} (already exists)");
                        registeredShards.Add(existingShard);
                    }
                    else
                    {
                        var newShard = shardMap.CreateShard(shardLocation);
                        Console.WriteLine($"    [✓] Shard {shardNum}: {dbName} (created)");
                        registeredShards.Add(newShard);
                    }
                }
                catch (ShardManagementException ex)
                {
                    Console.WriteLine($"    [✗] Shard {shardNum}: {dbName} - ERROR: {ex.Message}");
                    throw;
                }
            }

            Console.WriteLine($"\n[✓] All {registeredShards.Count} shards registered successfully\n");

            // Step 7b: Map each shard's customer-ID band onto it. Same
            // check-then-create idiom as the shards themselves: a band that is
            // already mapped is skipped, so re-running is safe.
            Console.WriteLine("[*] Creating range mappings...");

            for (var i = 0; i < shardLocations.Count; i++)
            {
                var (dbName, shardNum, rangeLow, rangeHigh) = shardLocations[i];
                var range = new Range<int>(rangeLow, rangeHigh);

                try
                {
                    if (shardMap.GetMappings(range).Any())
                    {
                        Console.WriteLine($"    [✓] [{rangeLow:N0}, {rangeHigh:N0}) -> {dbName} (already mapped)");
                    }
                    else
                    {
                        shardMap.CreateRangeMapping(range, registeredShards[i]);
                        Console.WriteLine($"    [✓] [{rangeLow:N0}, {rangeHigh:N0}) -> {dbName} (mapped)");
                    }
                }
                catch (ShardManagementException ex)
                {
                    Console.WriteLine($"    [✗] [{rangeLow:N0}, {rangeHigh:N0}) -> {dbName} - ERROR: {ex.Message}");
                    throw;
                }
            }

            Console.WriteLine($"\n[✓] All {shardLocations.Count} range mappings in place\n");

            // Step 8: Validate SMM is operational. Both lists are re-read from the
            // catalog, not echoed from the input above — a genuine round trip.
            Console.WriteLine("[*] Validating Shard Map Manager...");
            var allShards = shardMap.GetShards().ToList();
            Console.WriteLine($"    Total shards in map: {allShards.Count}");
            foreach (var shard in allShards)
            {
                Console.WriteLine($"    - {shard.Location.Database} on {shard.Location.Server}");
            }

            var allMappings = shardMap.GetMappings().ToList();
            Console.WriteLine($"    Total range mappings in map: {allMappings.Count}");
            foreach (var mapping in allMappings)
            {
                Console.WriteLine($"    - [{mapping.Value.Low:N0}, {mapping.Value.High:N0}) -> {mapping.Shard.Location.Database}");
            }

            Console.WriteLine("\n[✓] Phase 1 Complete: Shard Map Manager is ready for Phase 2\n");

            // Step 9: Output connection string template for next phases
            Console.WriteLine("=== Next Steps ===");
            Console.WriteLine("\n1. Deploy schema to all shards (Phase 2):");
            Console.WriteLine("   - Run the banking schema DDL on each shard database");
            Console.WriteLine("   - Verify CustomerId column exists on all tables\n");

            Console.WriteLine("2. Populate data (Phase 3):");
            Console.WriteLine("   - Range mappings are already in place; route every row through them");
            Console.WriteLine("   - Use this connection string to shard map manager:");
            Console.WriteLine($"   - {displayConnString}\n");

            Console.WriteLine("3. App routing (Phase 4):");
            Console.WriteLine("   - Use OpenConnectionForKey(customerId) for DDR\n");
        }
        catch (Exception ex)
        {
            Console.WriteLine($"\n[✗] FATAL ERROR: {ex.Message}");
            Console.WriteLine($"\nStack Trace:\n{ex.StackTrace}");
            Environment.Exit(1);
        }
    }

    /// <summary>
    /// Fetch the SQL admin password from Azure Key Vault using the caller's own Azure
    /// identity. Returns null (after printing actionable guidance) if the read fails.
    /// </summary>
    static async Task<string?> GetSqlPasswordAsync(string keyVaultUrl, string secretName)
    {
        Console.WriteLine($"[*] Retrieving '{secretName}' from Key Vault...");
        Console.WriteLine($"    Vault: {keyVaultUrl}");

        try
        {
            var secretClient = new SecretClient(new Uri(keyVaultUrl), new DefaultAzureCredential());
            KeyVaultSecret secret = await secretClient.GetSecretAsync(secretName);

            Console.WriteLine("[✓] Credential retrieved from Key Vault (never written to the environment)\n");
            return secret.Value;
        }
        catch (AuthenticationFailedException ex)
        {
            // No usable credential in DefaultAzureCredential's chain. In this sandbox that
            // almost always means the az CLI session is absent or expired.
            Console.WriteLine($"\n[✗] Key Vault authentication failed: {ex.Message}");
            Console.WriteLine("\n    Run `az login` and retry. The sandbox has no service principal");
            Console.WriteLine("    or federated identity, so the interactive session is the only");
            Console.WriteLine("    credential DefaultAzureCredential can use here.");
            return null;
        }
        catch (RequestFailedException ex) when (ex.Status == 403)
        {
            // Two distinct causes produce 403 on this vault, and they need different fixes.
            Console.WriteLine($"\n[✗] Key Vault denied the request (403): {ex.Message}");
            Console.WriteLine("\n    Two things can cause this:");
            Console.WriteLine("    1. NETWORK ACL. security.tf sets default_action = \"Deny\" with");
            Console.WriteLine("       ip_rules = [local.client_ip] -- the public IP captured at");
            Console.WriteLine("       `terraform apply` time. If your IP has changed since, the");
            Console.WriteLine("       data plane rejects you before identity is even considered.");
            Console.WriteLine("       Check:  terraform -chdir=terraform_flat apply   (re-captures the IP)");
            Console.WriteLine("    2. ACCESS POLICY. The vault is access-policy based, not RBAC");
            Console.WriteLine("       (security.tf:40), so a role assignment does nothing. You need");
            Console.WriteLine("       to be the same identity as security.tf:65-83's access policy.");
            Console.WriteLine("       Check:  az account show --query user.name -o tsv");
            return null;
        }
        catch (RequestFailedException ex) when (ex.Status == 404)
        {
            Console.WriteLine($"\n[✗] Secret '{secretName}' not found in {keyVaultUrl}");
            Console.WriteLine("\n    Terraform creates it (security.tf:131-137). If the vault exists");
            Console.WriteLine("    but the secret does not, the apply did not complete.");
            return null;
        }
        catch (RequestFailedException ex)
        {
            Console.WriteLine($"\n[✗] Key Vault request failed ({ex.Status}): {ex.Message}");
            return null;
        }
    }

    /// <summary>
    /// Build a connection string for SQL Authentication
    /// </summary>
    static string BuildConnectionString(string server, string database, string login, string password)
    {
        return $"Server=tcp:{server},1433;Initial Catalog={database};Persist Security Info=False;" +
               $"User ID={login};Password={password};MultipleActiveResultSets=False;" +
               $"Encrypt=True;TrustServerCertificate=False;Connection Timeout=30;";
    }
}