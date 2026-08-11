using Azure;
using Azure.Identity;
using Azure.Security.KeyVault.Secrets;

namespace ShardSeeder;

// ---------------------------------------------------------------------------
// Extracted VERBATIM from RangeShardingDemo/Program.cs so ShardSeeder
// authenticates exactly the way the already-proven Phase-1 bootstrap does:
//   * environment reading   — RangeShardingDemo/Program.cs lines 30-51
//   * GetSqlPasswordAsync   — lines 234-285 (all four catch handlers intact)
//   * BuildConnectionString — lines 290-295
//   * display-string twin   — the lines 77-78 pattern
// Only the packaging changed (static class + return values instead of inline
// flow). Every message string, catch filter, and connection-string clause is
// byte-identical. If RangeShardingDemo's credential handling ever changes,
// change this file the same way — the two must not drift.
// ---------------------------------------------------------------------------
internal static class ShardingCredentials
{
    // Default name of the Key Vault secret holding the SQL admin password. Matches
    // azurerm_key_vault_secret.sql_admin_password in terraform_flat/security.tf:132.
    // Overridable via SQL_PASSWORD_SECRET_NAME so db_sharding.sh and this program
    // cannot drift apart on the name.
    const string DefaultPasswordSecretName = "sql-admin-password";

    public sealed record Config(
        string SqlLogin, string SqlServer, string SmmDatabase,
        string KeyVaultUrl, string SecretName);

    /// <summary>
    /// Read non-secret configuration from the environment — the same five
    /// variables db_sharding.sh exports from `terraform output`. The password is
    /// deliberately NOT here; it is fetched from Key Vault so it exists only as
    /// a local string inside this process.
    /// </summary>
    public static Config? ReadConfigFromEnvironment()
    {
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
            return null;
        }

        return new Config(sqlLogin, sqlServer, smmDatabase, keyVaultUrl, secretName);
    }

    /// <summary>
    /// Fetch the SQL admin password from Azure Key Vault using the caller's own Azure
    /// identity. Returns null (after printing actionable guidance) if the read fails.
    /// </summary>
    public static async Task<string?> GetSqlPasswordAsync(string keyVaultUrl, string secretName)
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
    public static string BuildConnectionString(string server, string database, string login, string password)
    {
        return $"Server=tcp:{server},1433;Initial Catalog={database};Persist Security Info=False;" +
               $"User ID={login};Password={password};MultipleActiveResultSets=False;" +
               $"Encrypt=True;TrustServerCertificate=False;Connection Timeout=30;";
    }

    /// <summary>
    /// A display-only twin, built through the SAME helper with a placeholder in the
    /// password position. Printing this instead of the real string means the printed
    /// text never holds the password, so there is nothing to accidentally redact.
    /// </summary>
    public static string BuildDisplayConnectionString(string server, string database, string login, string secretName)
    {
        return BuildConnectionString(server, database, login, $"<from Key Vault secret: {secretName}>");
    }

    /// <summary>
    /// New for ShardSeeder: credentials-only connection string for
    /// RangeShardMap.OpenConnectionForKey, which requires that the caller supply
    /// NO Data Source and NO Initial Catalog — the shard map injects both after
    /// resolving the key. Clause-for-clause identical to BuildConnectionString
    /// minus those two fields.
    /// </summary>
    public static string BuildCredentialsOnlyConnectionString(string login, string password)
    {
        return $"Persist Security Info=False;User ID={login};Password={password};" +
               $"MultipleActiveResultSets=False;Encrypt=True;TrustServerCertificate=False;" +
               $"Connection Timeout=30;";
    }
}
