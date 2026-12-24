# Exports a test database, rebuilds it from the exported scripts, and compares the two.
# It creates and drops the databases DdlTestSource and DdlTestCopy, so use a throwaway SQL Server 2019 or later.
# Needs PowerShell 7 and the SqlServer module. Put the password in the environment variable MSSQL_SA_PASSWORD.
# Run:  pwsh -NoProfile -File ./tests/Test-WithSqlServer.ps1 -Server localhost -User sa
param([string]$Server = 'localhost', [string]$User = 'sa')
$ErrorActionPreference = 'Stop'
$path = Join-Path (Split-Path $PSScriptRoot -Parent) 'AzureSqlDdlExporter.ps1'
$ast  = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
$ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false) |
    ForEach-Object { . ([scriptblock]::Create($_.Extent.Text)) }
Import-Module SqlServer

$script:fail = 0; $script:count = 0
function Assert($Condition, $What) { $script:count++; if ($Condition) { "PASS $What" } else { $script:fail++; "FAIL $What" } }

# The tool signs in with an Azure token. Here the same calls go to a local server with a password.
function Invoke-Sqlcmd {
    param($ServerInstance, $Database, $AccessToken, $Query, $InputFile, $MaxCharLength = 2147483647, $QueryTimeout = 600, $ErrorAction)
    $p = @{ ServerInstance = $Server; Database = $Database; Username = $User; Password = $env:MSSQL_SA_PASSWORD
            TrustServerCertificate = $true; MaxCharLength = $MaxCharLength; QueryTimeout = $QueryTimeout; ErrorAction = 'Stop' }
    if ($InputFile) { $p.InputFile = $InputFile } else { $p.Query = $Query }
    SqlServer\Invoke-Sqlcmd @p
}
function Get-SqlAccessToken { 'unused' }
function Set-Busy { } ; function Set-ControlStates { } ; function Save-Settings { } ; function Reset-ExportProgress { }
function Set-ExportProgress { param($Current, $Total, $Status) }
function Show-InfoDialog($m) { $script:dialog = $m }
function Show-ErrorDialog($m) { throw $m }

$types = @'
CREATE SCHEMA sales;
GO
CREATE SCHEMA [odd]]name];
GO
CREATE TYPE sales.Email FROM nvarchar(320) NOT NULL;
GO
'@
$objects = @'
CREATE TABLE sales.Region (RegionA int NOT NULL, RegionB varchar(10) NOT NULL, CONSTRAINT PK_Region PRIMARY KEY (RegionB DESC, RegionA));
CREATE TABLE sales.Customer (
    Id int IDENTITY(100,5) NOT NULL CONSTRAINT PK_Customer PRIMARY KEY CLUSTERED,
    Name nvarchar(200) COLLATE Latin1_General_BIN MASKED WITH (FUNCTION = 'partial(1,"xx",0)') NULL,
    Mail sales.Email,
    Credit decimal(18,4) NOT NULL CONSTRAINT DF_Credit DEFAULT ((0)),
    Doubled AS (Credit * 2) PERSISTED,
    Joined datetime2(3) NOT NULL DEFAULT (sysutcdatetime()),
    RowKey uniqueidentifier ROWGUIDCOL NOT NULL CONSTRAINT UQ_RowKey UNIQUE,
    Notes varchar(max) NULL, Pic varbinary(max) NULL, Code nchar(4) NULL, Rare int SPARSE NULL,
    RegionA int NOT NULL, RegionB varchar(10) NOT NULL,
    CONSTRAINT CK_Credit CHECK (Credit >= 0),
    CONSTRAINT FK_Region FOREIGN KEY (RegionB, RegionA) REFERENCES sales.Region (RegionB, RegionA) ON DELETE CASCADE);
CREATE UNIQUE NONCLUSTERED INDEX IX_Name ON sales.Customer (Name ASC, Credit DESC) INCLUDE (Joined) WHERE (Credit > 0);
CREATE NONCLUSTERED INDEX IX_Off ON sales.Customer (Joined);
ALTER INDEX IX_Off ON sales.Customer DISABLE;
CREATE TABLE sales.Price (
    Id int NOT NULL PRIMARY KEY, Amount money NOT NULL,
    ValidFrom datetime2(7) GENERATED ALWAYS AS ROW START HIDDEN NOT NULL,
    ValidTo datetime2(7) GENERATED ALWAYS AS ROW END HIDDEN NOT NULL,
    PERIOD FOR SYSTEM_TIME (ValidFrom, ValidTo)) WITH (SYSTEM_VERSIONING = ON (HISTORY_TABLE = sales.PriceHistory));
CREATE TABLE [odd]]name].[a.b ta]]ble] ([col]]umn] int NOT NULL, [select] datetimeoffset(2) NULL);
CREATE CLUSTERED COLUMNSTORE INDEX CCI ON [odd]]name].[a.b ta]]ble];
GO
CREATE FUNCTION sales.Twice(@x int) RETURNS int AS BEGIN RETURN @x * 2; END
GO
CREATE FUNCTION sales.Recent(@d date) RETURNS TABLE AS RETURN (SELECT Id FROM sales.Customer WHERE Joined >= @d);
GO
CREATE VIEW sales.Rich AS SELECT Id, sales.Twice(Id) AS T FROM sales.Customer WHERE Credit > 100;
GO
SET QUOTED_IDENTIFIER OFF;
GO
CREATE PROCEDURE sales.OldStyle AS SELECT "text in double quotes" AS x;
GO
SET QUOTED_IDENTIFIER ON;
GO
CREATE TRIGGER sales.TrCustomer ON sales.Customer AFTER INSERT AS SET NOCOUNT ON;
GO
DISABLE TRIGGER sales.TrCustomer ON sales.Customer;
'@
# One line per fact about the database. Names the server makes up are left out.
$facts = @'
SELECT CONCAT('column ', s.name, '.', o.name, '.', c.name, ' ', c.column_id, ' ', TYPE_NAME(c.user_type_id), ' ', c.max_length, ' ', c.precision, ' ', c.scale, ' null=', c.is_nullable,
    ' ident=', c.is_identity, ' ', CONVERT(varchar(20), i.seed_value), '/', CONVERT(varchar(20), i.increment_value), ' coll=', c.collation_name COLLATE DATABASE_DEFAULT, ' comp=', k.definition, '/', k.is_persisted,
    ' mask=', m.masking_function, ' sparse=', c.is_sparse, ' guid=', c.is_rowguidcol, ' gen=', c.generated_always_type, ' hidden=', c.is_hidden, ' default=', d.definition) AS Fact
FROM sys.columns c JOIN sys.objects o ON o.object_id = c.object_id AND o.is_ms_shipped = 0 AND o.type IN ('U','V') JOIN sys.schemas s ON s.schema_id = o.schema_id
LEFT JOIN sys.identity_columns i ON i.object_id = c.object_id AND i.column_id = c.column_id LEFT JOIN sys.computed_columns k ON k.object_id = c.object_id AND k.column_id = c.column_id
LEFT JOIN sys.masked_columns m ON m.object_id = c.object_id AND m.column_id = c.column_id LEFT JOIN sys.default_constraints d ON d.object_id = c.default_object_id
UNION ALL
SELECT CONCAT('index ', OBJECT_SCHEMA_NAME(x.object_id), '.', OBJECT_NAME(x.object_id), ' ', CASE WHEN x.name LIKE 'PK[_][_]%' OR x.name LIKE 'ix[_]%History' THEN '(auto)' ELSE x.name END, ' ', x.type_desc COLLATE DATABASE_DEFAULT,
    ' u=', x.is_unique, ' pk=', x.is_primary_key, ' uq=', x.is_unique_constraint, ' off=', x.is_disabled, ' where=', x.filter_definition, ' (',
    STUFF((SELECT CONCAT(',', COL_NAME(ic.object_id, ic.column_id), CASE ic.is_descending_key WHEN 1 THEN ' desc' ELSE '' END, CASE ic.is_included_column WHEN 1 THEN ' inc' ELSE '' END)
        FROM sys.index_columns ic WHERE ic.object_id = x.object_id AND ic.index_id = x.index_id ORDER BY ic.is_included_column, ic.key_ordinal, ic.index_column_id FOR XML PATH('')), 1, 1, ''), ')')
FROM sys.indexes x JOIN sys.tables t ON t.object_id = x.object_id WHERE x.index_id > 0
UNION ALL SELECT CONCAT('check ', name, ' ', definition, ' off=', is_disabled) FROM sys.check_constraints
UNION ALL SELECT CONCAT('fk ', f.name, ' ', OBJECT_NAME(f.parent_object_id), '->', OBJECT_NAME(f.referenced_object_id), ' ', f.delete_referential_action_desc COLLATE DATABASE_DEFAULT, ' ', f.update_referential_action_desc COLLATE DATABASE_DEFAULT, ' ',
    k.constraint_column_id, ':', COL_NAME(k.parent_object_id, k.parent_column_id), '=', COL_NAME(k.referenced_object_id, k.referenced_column_id)) FROM sys.foreign_keys f JOIN sys.foreign_key_columns k ON k.constraint_object_id = f.object_id
UNION ALL SELECT CONCAT('module ', OBJECT_SCHEMA_NAME(object_id), '.', OBJECT_NAME(object_id), ' q=', uses_quoted_identifier, ' a=', uses_ansi_nulls, ' ', CONVERT(varchar(64), HASHBYTES('SHA2_256', REPLACE(REPLACE(REPLACE(definition, CHAR(13), ''), CHAR(10), ''), ' ', '')), 2)) FROM sys.sql_modules
UNION ALL SELECT CONCAT('trigger ', name, ' off=', is_disabled) FROM sys.triggers
UNION ALL SELECT CONCAT('temporal ', name, ' ', temporal_type_desc COLLATE DATABASE_DEFAULT, ' ', OBJECT_NAME(history_table_id)) FROM sys.tables WHERE temporal_type > 0
'@

$temp = Join-Path ([IO.Path]::GetTempPath()) ('ddltest_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory $temp | Out-Null
$script:DiagFolder = $temp; $script:DiagLogFile = Join-Path $temp 'session.log'; $script:DiagTxtFile = Join-Path $temp 'dump.txt'; $script:rtbLog = $null
$drop = { foreach ($d in 'DdlTestSource', 'DdlTestCopy') { Invoke-Sqlcmd -Database master -Query "IF DB_ID('$d') IS NOT NULL BEGIN ALTER DATABASE $d SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE $d; END" } }
try {
    & $drop
    foreach ($d in 'DdlTestSource', 'DdlTestCopy') { Invoke-Sqlcmd -Database master -Query "CREATE DATABASE $d"; Invoke-Sqlcmd -Database $d -Query $types }
    Invoke-Sqlcmd -Database DdlTestSource -Query $objects

    $all = @(Get-DatabaseObjects -ServerInstance $Server -DatabaseName DdlTestSource -AccessToken unused)
    function Get-SelectedObjects { $all | ForEach-Object { [pscustomobject]@{ SchemaName = $_.SchemaName; ObjectName = $_.ObjectName; ObjectType = $_.ObjectType } } }
    $out = Join-Path $temp 'export'
    $script:State = @{ Server = @{ FullyQualifiedDN = $Server }; Database = @{ DatabaseName = 'DdlTestSource' }; OutputPath = $out; ExportInProgress = $false; CancelRequested = $false; ObjectsLoaded = $true }
    Export-SelectedObjects *>&1 | Out-Null
    Assert ($script:dialog -match "Successful exports: $($all.Count)\b" -and $script:dialog -match 'Errors: 0') "all $($all.Count) objects exported"

    foreach ($f in 'Tables/_ALL_SELECTED_TABLES.sql', 'Functions/_ALL_SELECTED_FUNCTIONS.sql', 'Views/_ALL_SELECTED_VIEWS.sql', 'StoredProcedures/_ALL_SELECTED_STORED_PROCEDURES.sql') {
        $err = ''
        try { Invoke-Sqlcmd -Database DdlTestCopy -InputFile (Join-Path $out $f) } catch { $err = " - $($_.Exception.Message)" }
        Assert (-not $err) "$f runs in an empty database$err"
    }
    $a = @(Invoke-Sqlcmd -Database DdlTestSource -Query $facts | ForEach-Object Fact | Sort-Object)
    $b = @(Invoke-Sqlcmd -Database DdlTestCopy -Query $facts | ForEach-Object Fact | Sort-Object)
    $diff = @(Compare-Object $a $b)
    Assert ($a.Count -gt 40 -and $diff.Count -eq 0) "the rebuilt database is the same ($($a.Count) facts compared)"
    $diff | ForEach-Object { "  $($_.SideIndicator) $($_.InputObject)" }
    if ($script:fail) { Get-Content (Join-Path $out 'Tables/_ALL_SELECTED_TABLES.sql') -ErrorAction SilentlyContinue }
}
finally { & $drop; Remove-Item -Recurse -Force $temp }
"$($script:count - $script:fail) passed, $script:fail failed"
exit [int]($script:fail -gt 0)
