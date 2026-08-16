/*=============================================================================
    SQL SERVER ON AZURE VM
    BACKUP / RESTORE TO AZURE BLOB STORAGE

    PURPOSE
    -------
    Demonstrate three Azure Blob Storage authentication models:

        1. Storage Account Access Key
        2. Shared Access Signature (SAS)
        3. Managed Identity

    STORAGE ARCHITECTURE
    --------------------
    Storage Account: dp300er

        backups/
            AdventureWorks2022.bak

        data/
            AdventureWorks2022.mdf

        log/
            AdventureWorks2022_log.ldf

    IMPORTANT CONCEPT
    -----------------
    FROM URL
        = where SQL Server reads the backup from.

    MOVE ... TO URL
        = where SQL Server creates the restored database files.

    EXAMPLE:

        FROM URL
            backups/AdventureWorks2022.bak

        MOVE DATA
            data/AdventureWorks2022.mdf

        MOVE LOG
            log/AdventureWorks2022_log.ldf


    AUTHENTICATION SUMMARY
    ----------------------

    ACCESS KEY
        Credential name = arbitrary
        IDENTITY        = storage account name
        SECRET          = storage account access key

        RESTORE syntax:
            FROM URL = ...
            WITH CREDENTIAL = N'credential_name',
                 MOVE ...

    SAS
        Credential name = container URL
        IDENTITY        = SHARED ACCESS SIGNATURE
        SECRET          = SAS token

        RESTORE syntax:
            FROM URL = ...
            WITH MOVE ...

        SQL Server resolves the credential from the container URL.

    MANAGED IDENTITY
        Credential name = container URL
        IDENTITY        = Managed Identity
        SECRET          = none

        RESTORE syntax:
            FROM URL = ...
            WITH MOVE ...

        SQL Server resolves the credential from the container URL.


    REPLACE THE FOLLOWING VALUES BEFORE RUNNING:

        <STORAGE_ACCOUNT_ACCESS_KEY>
        <BACKUPS_SAS_TOKEN>
        <DATA_SAS_TOKEN>
        <LOG_SAS_TOKEN>

    NEVER STORE REAL SECRETS IN SOURCE CONTROL.

=============================================================================*/



/*=============================================================================
    STEP 1
    -------
    CONFIRM SQL SERVER VERSION
=============================================================================*/

SELECT
    @@VERSION AS SQL_SERVER_VERSION;
GO


/*=============================================================================
    STEP 2
    -------
    CHECK THE SERVER BUILD

    This is especially important for Managed Identity.

    SQL Server 2022 on Azure VM requires CU17 or later for server-level
    Managed Identity backup/restore support.
=============================================================================*/

SELECT
    SERVERPROPERTY('ProductVersion') AS ProductVersion,
    SERVERPROPERTY('ProductLevel')   AS ProductLevel,
    SERVERPROPERTY('Edition')        AS Edition,
    SERVERPROPERTY('ProductMajorVersion') AS MajorVersion;
GO



/*=============================================================================
    STEP 3
    -------
    INSPECT EXISTING SERVER CREDENTIALS

    Do NOT use SELECT * when sharing output because credentials contain
    sensitive information.

    credential_identity shows the authentication identity.

    Examples:

        dp300er
            -> storage account access-key credential

        SHARED ACCESS SIGNATURE
            -> SAS credential

        Managed Identity
            -> managed identity credential
=============================================================================*/

USE master;
GO

SELECT
    name,
    credential_id,
    credential_identity,
    create_date,
    modify_date
FROM sys.credentials
ORDER BY name;
GO



/*=============================================================================
===============================================================================
    SECTION A
    =========
    STORAGE ACCOUNT ACCESS KEY
===============================================================================
===============================================================================

    AUTHENTICATION MODEL

        Credential name:
            Arbitrary

        IDENTITY:
            Storage account name

        SECRET:
            Storage account access key


    Example:

        CREATE CREDENTIAL [DP300StorageCredential]
        WITH
            IDENTITY = 'dp300er',
            SECRET = '<ACCESS_KEY>';


    IMPORTANT:

        With an access-key credential, RESTORE/FILELISTONLY uses:

            WITH CREDENTIAL = N'DP300StorageCredential'

=============================================================================*/



/*=============================================================================
    STEP A1
    -------
    CREATE OR REFRESH ACCESS-KEY CREDENTIAL
=============================================================================*/

USE master;
GO

IF EXISTS
(
    SELECT 1
    FROM sys.credentials
    WHERE name = N'DP300StorageCredential'
)
BEGIN

    ALTER CREDENTIAL [DP300StorageCredential]
    WITH
        IDENTITY = 'dp300er',
        SECRET = '<STORAGE_ACCOUNT_ACCESS_KEY>';

END
ELSE
BEGIN

    CREATE CREDENTIAL [DP300StorageCredential]
    WITH
        IDENTITY = 'dp300er',
        SECRET = '<STORAGE_ACCOUNT_ACCESS_KEY>';

END;
GO



/*=============================================================================
    STEP A2
    -------
    VERIFY THE ACCESS-KEY CREDENTIAL
=============================================================================*/

SELECT
    name,
    credential_identity,
    create_date,
    modify_date
FROM sys.credentials
WHERE name = N'DP300StorageCredential';
GO



/*=============================================================================
    STEP A3
    -------
    TEST THE BACKUP USING RESTORE FILELISTONLY

    The purpose of FILELISTONLY is to discover the logical file names
    contained inside the backup.

    DO NOT GUESS THE LOGICAL FILE NAMES.

    The output determines what names must be supplied to MOVE.
=============================================================================*/

RESTORE FILELISTONLY
FROM URL =
N'https://dp300er.blob.core.windows.net/backups/AdventureWorks2022.bak'
WITH
    CREDENTIAL = N'DP300StorageCredential';
GO



/*=============================================================================
    STEP A4
    -------
    RESTORE DATABASE USING ACCESS KEY + CREDENTIAL + MOVE

    IMPORTANT:

    Replace the logical names below with the exact LogicalName values returned
    by RESTORE FILELISTONLY.

    Example:

        AdventureWorks2022
        AdventureWorks2022_log
=============================================================================*/

USE master;
GO

RESTORE DATABASE [AdventureWorks_Container_AccessKey]
FROM URL =
N'https://dp300er.blob.core.windows.net/backups/AdventureWorks2022.bak'
WITH
    CREDENTIAL = N'DP300StorageCredential',

    MOVE N'AdventureWorks2022'
        TO N'https://dp300er.blob.core.windows.net/data/AdventureWorks2022_AccessKey.mdf',

    MOVE N'AdventureWorks2022_log'
        TO N'https://dp300er.blob.core.windows.net/log/AdventureWorks2022_AccessKey.ldf',

    RECOVERY,
    STATS = 10;
GO



/*=============================================================================
    STEP A5
    -------
    VERIFY THE ACCESS-KEY RESTORE
=============================================================================*/

SELECT
    DB_NAME(database_id) AS database_name,
    name AS logical_file_name,
    type_desc,
    physical_name
FROM sys.master_files
WHERE database_id = DB_ID(N'AdventureWorks_Container_AccessKey')
ORDER BY file_id;
GO



/*=============================================================================
===============================================================================
    SECTION B
    =========
    SHARED ACCESS SIGNATURE (SAS)
===============================================================================
===============================================================================

    AUTHENTICATION MODEL

        Credential name:
            Container URL

        IDENTITY:
            SHARED ACCESS SIGNATURE

        SECRET:
            SAS token


    Example:

        CREATE CREDENTIAL
            [https://dp300er.blob.core.windows.net/backups]

        WITH
            IDENTITY = 'SHARED ACCESS SIGNATURE',
            SECRET = '<SAS_TOKEN>';


    IMPORTANT:

    For SAS, SQL Server matches the RESTORE URL to the credential name.

    Therefore:

        Credential:

            https://dp300er.blob.core.windows.net/backups

        Backup:

            https://dp300er.blob.core.windows.net/backups/AdventureWorks2022.bak


    The RESTORE statement does NOT specify:

        WITH CREDENTIAL = ...

=============================================================================*/



/*=============================================================================
    STEP B1
    -------
    CREATE / REFRESH SAS CREDENTIAL FOR BACKUPS CONTAINER
=============================================================================*/

USE master;
GO

IF EXISTS
(
    SELECT 1
    FROM sys.credentials
    WHERE name =
        N'https://dp300er.blob.core.windows.net/backups'
)
BEGIN

    ALTER CREDENTIAL
        [https://dp300er.blob.core.windows.net/backups]
    WITH
        IDENTITY = 'SHARED ACCESS SIGNATURE',
        SECRET = '<BACKUPS_SAS_TOKEN>';

END
ELSE
BEGIN

    CREATE CREDENTIAL
        [https://dp300er.blob.core.windows.net/backups]
    WITH
        IDENTITY = 'SHARED ACCESS SIGNATURE',
        SECRET = '<BACKUPS_SAS_TOKEN>';

END;
GO



/*=============================================================================
    STEP B2
    -------
    CREATE / REFRESH SAS CREDENTIAL FOR DATA CONTAINER

    This credential is required if the restored MDF will be created in the
    data container using SAS authentication.
=============================================================================*/

IF EXISTS
(
    SELECT 1
    FROM sys.credentials
    WHERE name =
        N'https://dp300er.blob.core.windows.net/data'
)
BEGIN

    ALTER CREDENTIAL
        [https://dp300er.blob.core.windows.net/data]
    WITH
        IDENTITY = 'SHARED ACCESS SIGNATURE',
        SECRET = '<DATA_SAS_TOKEN>';

END
ELSE
BEGIN

    CREATE CREDENTIAL
        [https://dp300er.blob.core.windows.net/data]
    WITH
        IDENTITY = 'SHARED ACCESS SIGNATURE',
        SECRET = '<DATA_SAS_TOKEN>';

END;
GO



/*=============================================================================
    STEP B3
    -------
    CREATE / REFRESH SAS CREDENTIAL FOR LOG CONTAINER
=============================================================================*/

IF EXISTS
(
    SELECT 1
    FROM sys.credentials
    WHERE name =
        N'https://dp300er.blob.core.windows.net/log'
)
BEGIN

    ALTER CREDENTIAL
        [https://dp300er.blob.core.windows.net/log]
    WITH
        IDENTITY = 'SHARED ACCESS SIGNATURE',
        SECRET = '<LOG_SAS_TOKEN>';

END
ELSE
BEGIN

    CREATE CREDENTIAL
        [https://dp300er.blob.core.windows.net/log]
    WITH
        IDENTITY = 'SHARED ACCESS SIGNATURE',
        SECRET = '<LOG_SAS_TOKEN>';

END;
GO



/*=============================================================================
    STEP B4
    -------
    VERIFY SAS CREDENTIALS

    The secret itself is intentionally not displayed.
=============================================================================*/

SELECT
    name,
    credential_identity,
    create_date,
    modify_date
FROM sys.credentials
WHERE name IN
(
    N'https://dp300er.blob.core.windows.net/backups',
    N'https://dp300er.blob.core.windows.net/data',
    N'https://dp300er.blob.core.windows.net/log'
)
ORDER BY name;
GO



/*=============================================================================
    STEP B5
    -------
    READ THE BACKUP METADATA USING SAS

    Notice:

        NO WITH CREDENTIAL

    SQL Server finds the credential because the backup URL matches the
    credential name.

=============================================================================*/

RESTORE FILELISTONLY
FROM URL =
N'https://dp300er.blob.core.windows.net/backups/AdventureWorks2022.bak';
GO



/*=============================================================================
    STEP B6
    -------
    RESTORE DATABASE USING SAS + MOVE

    Notice:

        NO CREDENTIAL = ...

    SQL Server finds:

        backups credential
        data credential
        log credential

    based on the URLs.
=============================================================================*/

USE master;
GO

RESTORE DATABASE [AdventureWorks_Container_SAS]
FROM URL =
N'https://dp300er.blob.core.windows.net/backups/AdventureWorks2022.bak'
WITH

    MOVE N'AdventureWorks2022'
        TO N'https://dp300er.blob.core.windows.net/data/AdventureWorks2022_SAS.mdf',

    MOVE N'AdventureWorks2022_log'
        TO N'https://dp300er.blob.core.windows.net/log/AdventureWorks2022_SAS.ldf',

    RECOVERY,
    STATS = 10;
GO



/*=============================================================================
    STEP B7
    -------
    VERIFY SAS RESTORE
=============================================================================*/

SELECT
    DB_NAME(database_id) AS database_name,
    name AS logical_file_name,
    type_desc,
    physical_name
FROM sys.master_files
WHERE database_id = DB_ID(N'AdventureWorks_Container_SAS')
ORDER BY file_id;
GO



/*=============================================================================
===============================================================================
    SECTION C
    =========
    MANAGED IDENTITY
===============================================================================
===============================================================================

    THIS SECTION HAS AN AZURE-SIDE PREREQUISITE.

    SQL Server on Azure VM:

        SQL Server 2022 CU17 or later
                    +
        SQL IaaS Agent extension
                    +
        Primary managed identity
                    +
        Storage Blob Data Contributor
                    +
        Microsoft Entra authentication configured
                    +
        Storage account
                    +
        Blob containers


    Azure-side architecture:

        SQL Server VM
             |
             | Primary Managed Identity
             |
             v
        Microsoft Entra ID
             |
             | Storage Blob Data Contributor
             |
             v
        dp300er Storage Account


    T-SQL credential:

        CREATE CREDENTIAL
            [https://dp300er.blob.core.windows.net/backups]
        WITH
            IDENTITY = 'Managed Identity';


    No SECRET is supplied.

=============================================================================*/



/*=============================================================================
    STEP C1
    -------
    CREATE MANAGED IDENTITY CREDENTIAL FOR BACKUPS
=============================================================================*/

USE master;
GO

IF EXISTS
(
    SELECT 1
    FROM sys.credentials
    WHERE name =
        N'https://dp300er.blob.core.windows.net/backups'
)
BEGIN

    ALTER CREDENTIAL
        [https://dp300er.blob.core.windows.net/backups]
    WITH
        IDENTITY = 'Managed Identity';

END
ELSE
BEGIN

    CREATE CREDENTIAL
        [https://dp300er.blob.core.windows.net/backups]
    WITH
        IDENTITY = 'Managed Identity';

END;
GO



/*=============================================================================
    STEP C2
    -------
    CREATE MANAGED IDENTITY CREDENTIAL FOR DATA
=============================================================================*/

IF EXISTS
(
    SELECT 1
    FROM sys.credentials
    WHERE name =
        N'https://dp300er.blob.core.windows.net/data'
)
BEGIN

    ALTER CREDENTIAL
        [https://dp300er.blob.core.windows.net/data]
    WITH
        IDENTITY = 'Managed Identity';

END
ELSE
BEGIN

    CREATE CREDENTIAL
        [https://dp300er.blob.core.windows.net/data]
    WITH
        IDENTITY = 'Managed Identity';

END;
GO



/*=============================================================================
    STEP C3
    -------
    CREATE MANAGED IDENTITY CREDENTIAL FOR LOG
=============================================================================*/

IF EXISTS
(
    SELECT 1
    FROM sys.credentials
    WHERE name =
        N'https://dp300er.blob.core.windows.net/log'
)
BEGIN

    ALTER CREDENTIAL
        [https://dp300er.blob.core.windows.net/log]
    WITH
        IDENTITY = 'Managed Identity';

END
ELSE
BEGIN

    CREATE CREDENTIAL
        [https://dp300er.blob.core.windows.net/log]
    WITH
        IDENTITY = 'Managed Identity';

END;
GO



/*=============================================================================
    STEP C4
    -------
    VERIFY MANAGED IDENTITY CREDENTIALS
=============================================================================*/

SELECT
    name,
    credential_identity,
    create_date,
    modify_date
FROM sys.credentials
WHERE name IN
(
    N'https://dp300er.blob.core.windows.net/backups',
    N'https://dp300er.blob.core.windows.net/data',
    N'https://dp300er.blob.core.windows.net/log'
)
ORDER BY name;
GO



/*=============================================================================
    STEP C5
    -------
    READ BACKUP METADATA USING MANAGED IDENTITY

    No WITH CREDENTIAL is specified.

    SQL Server resolves the managed-identity credential using the container URL.
=============================================================================*/

RESTORE FILELISTONLY
FROM URL =
N'https://dp300er.blob.core.windows.net/backups/AdventureWorks2022.bak';
GO



/*=============================================================================
    STEP C6
    -------
    RESTORE DATABASE USING MANAGED IDENTITY + MOVE
=============================================================================*/

USE master;
GO

RESTORE DATABASE [AdventureWorks_Container_MI]
FROM URL =
N'https://dp300er.blob.core.windows.net/backups/AdventureWorks2022.bak'
WITH

    MOVE N'AdventureWorks2022'
        TO N'https://dp300er.blob.core.windows.net/data/AdventureWorks2022_MI.mdf',

    MOVE N'AdventureWorks2022_log'
        TO N'https://dp300er.blob.core.windows.net/log/AdventureWorks2022_MI.ldf',

    RECOVERY,
    STATS = 10;
GO



/*=============================================================================
    STEP C7
    -------
    VERIFY MANAGED IDENTITY RESTORE
=============================================================================*/

SELECT
    DB_NAME(database_id) AS database_name,
    name AS logical_file_name,
    type_desc,
    physical_name
FROM sys.master_files
WHERE database_id = DB_ID(N'AdventureWorks_Container_MI')
ORDER BY file_id;
GO



/*=============================================================================
===============================================================================
    SECTION D
    =========
    FINAL VERIFICATION
===============================================================================
===============================================================================

    Show all three databases created by the lab.

=============================================================================*/

SELECT
    name,
    state_desc,
    recovery_model_desc,
    compatibility_level
FROM sys.databases
WHERE name IN
(
    N'AdventureWorks_Container_AccessKey',
    N'AdventureWorks_Container_SAS',
    N'AdventureWorks_Container_MI'
)
ORDER BY name;
GO



/*=============================================================================
    STEP D2
    -------
    SHOW THE ACTUAL DATABASE FILE LOCATIONS
=============================================================================*/

SELECT
    DB_NAME(mf.database_id) AS database_name,
    mf.name AS logical_file_name,
    mf.type_desc,
    mf.physical_name
FROM sys.master_files AS mf
WHERE DB_NAME(mf.database_id) IN
(
    N'AdventureWorks_Container_AccessKey',
    N'AdventureWorks_Container_SAS',
    N'AdventureWorks_Container_MI'
)
ORDER BY
    database_name,
    mf.file_id;
GO



/*=============================================================================
    FINAL DP-300 MEMORY MODEL
===============================================================================

    1. ACCESS KEY
    -------------------------------------------------------------------------

        CREATE CREDENTIAL [ArbitraryName]
        WITH
            IDENTITY = 'StorageAccountName',
            SECRET = 'StorageAccountAccessKey';


        RESTORE FILELISTONLY
        FROM URL = 'https://account.blob.core.windows.net/container/file.bak'
        WITH CREDENTIAL = N'ArbitraryName';


        RESTORE DATABASE ...
        FROM URL = '...'
        WITH
            CREDENTIAL = N'ArbitraryName',
            MOVE ...


    2. SAS
    -------------------------------------------------------------------------

        CREATE CREDENTIAL
            [https://account.blob.core.windows.net/container]
        WITH
            IDENTITY = 'SHARED ACCESS SIGNATURE',
            SECRET = '<SAS_TOKEN>';


        RESTORE FILELISTONLY
        FROM URL = '...';


        RESTORE DATABASE ...
        FROM URL = '...'
        WITH
            MOVE ...


    3. MANAGED IDENTITY
    -------------------------------------------------------------------------

        CREATE CREDENTIAL
            [https://account.blob.core.windows.net/container]
        WITH
            IDENTITY = 'Managed Identity';


        RESTORE FILELISTONLY
        FROM URL = '...';


        RESTORE DATABASE ...
        FROM URL = '...'
        WITH
            MOVE ...


    THE KEY DISTINCTION
    -------------------------------------------------------------------------

                        CREDENTIAL NAME       RESTORE CREDENTIAL OPTION

        Access Key      Arbitrary              WITH CREDENTIAL = ...

        SAS             Container URL          Automatically resolved

        Managed ID      Container URL          Automatically resolved


    MOVE IS INDEPENDENT OF AUTHENTICATION
    -------------------------------------------------------------------------

        FROM URL
            = backup source

        MOVE ... TO
            = database-file destination


    Therefore:

        backups/
            database.bak

        MOVE data
            -> data/database.mdf

        MOVE log
            -> log/database.ldf


=============================================================================*/