# Offline tests: a full export from made-up catalog rows.
# Nothing connects to Azure or to a database.
# Run:  pwsh -NoProfile -File ./tests/Test-AzureSqlDdlExporter.ps1
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$path = Join-Path (Split-Path $PSScriptRoot -Parent) 'AzureSqlDdlExporter.ps1'
$ast  = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
# Load the tool's functions without opening its window.
$ast.FindAll({param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst]},$false) | ForEach-Object { . ([scriptblock]::Create($_.Extent.Text)) }
$script:pass = 0; $script:fail = 0
function Check($What, $Condition) {
    if ($Condition) { $script:pass++; Write-Output "PASS $What" } else { $script:fail++; Write-Output "FAIL $What" }
}
function Rows([hashtable[]]$items){ $dt=[System.Data.DataTable]::new(); foreach($i in $items){ foreach($k in $i.Keys){ if(-not $dt.Columns.Contains($k)){ [void]$dt.Columns.Add($k,[object]) } } }
  foreach($i in $items){ $r=$dt.NewRow(); foreach($k in $i.Keys){ $r[$k]= if($null -eq $i[$k]){[DBNull]::Value}else{$i[$k]} }; $dt.Rows.Add($r) }; @($dt.Rows) }
function Col($s,$t,$n,$type,$extra=@{}){ $h=@{SchemaName=$s;TableName=$t;IsExternal=$false;ColName=$n;DataType=$type;IsUserDefined=$false;TypeSchema='sys';MaxLen=0;Prec=0;Scale=0;IsNullable=$false;IsIdent=$false;IdentSeed=$null;IdentIncr=$null;CollationName=$null;DbCollation='SQL_Latin1_General_CP1_CI_AS';IsComputed=$false;ComputedDef=$null;IsPersisted=$null;DefaultName=$null;DefaultDef=$null;IsSparse=$false;IsRowGuid=$false;MaskFunction=$null;EncType=$null;GenAlways=0;IsHidden=$false;TemporalType=0;HistSchema=$null;HistName=$null}; foreach($k in $extra.Keys){$h[$k]=$extra[$k]}; $h }
function T($type,$len=0,$p=0,$s=0){ Get-ColumnTypeText @(Rows (Col 'd' 't' 'c' $type @{MaxLen=$len;Prec=$p;Scale=$s}))[0] }
Check 'nvarchar length is in characters' (  (T nvarchar 100) -eq 'nvarchar(50)')
Check 'nvarchar(MAX)' ((T nvarchar -1) -eq 'nvarchar(MAX)')
Check 'nchar length' ((T nchar 4) -eq 'nchar(2)')
Check 'varchar length' ((T varchar 50) -eq 'varchar(50)')
Check 'varbinary(MAX)' ((T varbinary -1) -eq 'varbinary(MAX)')
Check 'decimal precision and scale' ((T decimal 9 18 4) -eq 'decimal(18,4)')
Check 'datetime2(0)' ((T datetime2 8 27 0) -eq 'datetime2(0)')
Check 'datetimeoffset(7)' ((T datetimeoffset 10 34 7) -eq 'datetimeoffset(7)')
Check 'int has no length' ((T int 4 10 0) -eq 'int')
Check 'sysname has no length' ((T sysname 256) -eq 'sysname')
$c=@(Rows (Col 'd' 't' 'a]b' 'Email' @{IsUserDefined=$true;TypeSchema='ty';CollationName='Latin1_General_BIN'}))[0]
Check 'alias types keep their schema and get no COLLATE' ((Get-ColumnDefText $c $false) -ceq '[a]]b] [ty].[Email] NOT NULL')

$cols = Rows @(
 (Col 'sa]les' 'Order' 'Id' 'int' @{IsIdent=$true;IdentSeed='1';IdentIncr='5'}),
 (Col 'sa]les' 'Order' 'Name' 'nvarchar' @{MaxLen=200;CollationName='Latin1_General_BIN';MaskFunction="partial(1,`"xx`",0)";IsNullable=$true}),
 (Col 'sa]les' 'Order' 'Qty' 'decimal' @{Prec=10;Scale=2;DefaultName='DF]q';DefaultDef='((0))'}),
 (Col 'sa]les' 'Order' 'Dbl' 'decimal' @{IsComputed=$true;ComputedDef='([Qty]*(2))';IsPersisted=$true}),
 (Col 'sa]les' 'Order' 'vf' 'datetime2' @{Scale=7;GenAlways=1;IsHidden=$true;TemporalType=2;HistSchema='sa]les';HistName='OrderHist'}),
 (Col 'sa]les' 'Order' 'vt' 'datetime2' @{Scale=7;GenAlways=2;IsHidden=$true}),
 (Col 'bad' 'T' 'x' 'int' @{DefaultName='DF_x'}),
 (Col 'a.b' 'c' 'x' 'int'),
 (Col 'a' 'b.c' 'y' 'int'))
$cols[0]['TemporalType']=2; $cols[0]['HistSchema']='sa]les'; $cols[0]['HistName']='OrderHist'
function Ix($n,$type,$col,$ord,$icid,$extra=@{}){ $h=@{SchemaName='sa]les';TableName='Order';IndexId=1;IndexName=$n;TypeDesc=$type;IsPK=$false;IsUQ=$false;IsUnique=$false;FilterDef=$null;KeyOrdinal=$ord;IndexColumnId=$icid;IsDesc=$false;IsIncluded=$false;ColName=$col;IgnoreDupKey=$false;IsDisabled=$false}; foreach($k in $extra.Keys){$h[$k]=$extra[$k]}; $h }
$idx = Rows @(
 (Ix 'PK' 'CLUSTERED' 'Qty' 2 2 @{IsPK=$true;IsDesc=$true}), (Ix 'PK' 'CLUSTERED' 'Id' 1 1 @{IsPK=$true}),
 (Ix 'IX_f' 'NONCLUSTERED' 'Name' 1 1 @{IsUnique=$true;FilterDef='([Qty]>(0))';IgnoreDupKey=$false}),
 (Ix 'IX_f' 'NONCLUSTERED' 'Qty' 0 2 @{IsIncluded=$true;IsUnique=$true;FilterDef='([Qty]>(0))'}),
 (Ix 'UQ_n' 'NONCLUSTERED' 'Name' 1 1 @{IsUQ=$true;IgnoreDupKey=$true}),
 (Ix 'IX_off' 'NONCLUSTERED' 'Qty' 1 1 @{IsDisabled=$true}))
function Fk($c,$rc,$o){ @{SchemaName='sa]les';TableName='Order';FkName='FK_a';ColOrder=$o;ParentCol=$c;RefSchema='dbo';RefTable='Ref]T';RefCol=$rc;OnDelete='CASCADE';OnUpdate='SET_NULL';IsDisabled=$true} }
$fk = Rows @((Fk 'Qty' 'B' 1),(Fk 'Id' 'A' 2))
$chk = Rows @(@{SchemaName='sa]les';TableName='Order';ChkName='CK';ChkDef='([Qty]>=(0))';IsDisabled=$false})
$mods = Rows @(@{SchemaName='dbo';ObjectName='v';Def='CREATE VIEW dbo.v AS SELECT "x" AS a';AnsiNulls=$true;QuotedId=$false},@{SchemaName='dbo';ObjectName='enc';Def=$null;AnsiNulls=$true;QuotedId=$true})
$trg = Rows @(@{SchemaName='sa]les';ObjectName='Order';TriggerName='tr]1';IsDisabled=$true;Def='CREATE TRIGGER x ON y AFTER INSERT AS SELECT 1';AnsiNulls=$true;QuotedId=$true},
              @{SchemaName='dbo';ObjectName='v';TriggerName='trv';IsDisabled=$false;Def='CREATE TRIGGER trv ON dbo.v INSTEAD OF INSERT AS SELECT 1';AnsiNulls=$true;QuotedId=$true})
function Invoke-CatalogQuery($a,$b,$c,$q){
  if($q -match 'FROM sys.triggers'){$trg} elseif($q -match 'FROM sys.sql_modules'){$mods} elseif($q -match 'sys.foreign_keys'){$fk}
  elseif($q -match 'sys.check_constraints'){$chk} elseif($q -match 'FROM sys.indexes'){$idx} elseif($q -match 'sys.columns c'){$cols} else { throw "unexpected query" } }

# A full export into a temporary folder
$Out = Join-Path ([IO.Path]::GetTempPath()) ('ddltest_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory $Out | Out-Null
try {
$script:DiagFolder=$Out; $script:DiagLogFile=Join-Path $Out 'session.log'; $script:DiagTxtFile=Join-Path $Out 'dump.txt'; $script:rtbLog=$null
function Set-Busy($b){}; function Set-ControlStates{}; function Set-ExportProgress{param($Current,$Total,$Status)}; function Reset-ExportProgress{}
function Show-InfoDialog($m){$script:dlg=$m}; function Show-ErrorDialog($m){throw $m}; function Save-Settings{}; function Get-SqlAccessToken{'x'}
function Sel($s,$n,$t){[pscustomobject]@{SchemaName=$s;ObjectName=$n;ObjectType=$t}}
function Get-SelectedObjects { @((Sel 'sa]les' 'Order' 'Tables'),(Sel 'bad' 'T' 'Tables'),(Sel 'a.b' 'c' 'Tables'),(Sel 'a' 'b.c' 'Tables'),(Sel 'dbo' 'v' 'Views'),(Sel 'dbo' 'enc' 'Views')) }
$exp=Join-Path $Out 'export'; New-Item -ItemType Directory -Force (Join-Path $exp 'Tables') | Out-Null
'STALE' | Set-Content (Join-Path $exp 'Tables/old.stale.sql')
$script:State=@{Server=@{FullyQualifiedDN='s'};Database=@{DatabaseName='db'};OutputPath=$exp;ExportInProgress=$false;CancelRequested=$false;ObjectsLoaded=$true}
Export-SelectedObjects *>&1 | Out-Null
$tf=Get-Content -Raw (Join-Path $exp 'Tables/sa]les.Order.sql')
$all=Get-Content -Raw (Join-Path $exp 'Tables/_ALL_SELECTED_TABLES.sql')
$vf=Get-Content -Raw (Join-Path $exp 'Views/dbo.v.sql')
Check 'two objects without a definition fail and four are exported' ($script:dlg -match 'Successful exports: 4' -and $script:dlg -match 'Errors: 2')
Check 'names with brackets are escaped' ($tf -clike 'CREATE TABLE `[sa`]`]les`].`[Order`] (*')
Check 'collation and data masking are kept' ($tf.Contains("[Name] nvarchar(100) COLLATE Latin1_General_BIN MASKED WITH (FUNCTION = 'partial(1,`"xx`",0)') NULL,"))
Check 'identity seed and increment are kept' ($tf.Contains('[Id] int IDENTITY(1,5) NOT NULL,'))
Check 'named defaults are kept' ($tf.Contains('[Qty] decimal(10,2) NOT NULL CONSTRAINT [DF]]q] DEFAULT ((0)),'))
Check 'computed columns are kept' ($tf.Contains('[Dbl] AS ([Qty]*(2)) PERSISTED NOT NULL,'))
Check 'temporal period columns are kept' ($tf.Contains("[vf] datetime2(7) GENERATED ALWAYS AS ROW START HIDDEN NOT NULL,") -and $tf.Contains("NOT NULL,`r`n    PERIOD FOR SYSTEM_TIME ([vf], [vt])`r`n);"))
Check 'primary key columns are in key order' ($tf.Contains('PRIMARY KEY CLUSTERED ([Id] ASC, [Qty] DESC);'))
Check 'IGNORE_DUP_KEY is kept' ($tf.Contains('UNIQUE NONCLUSTERED ([Name] ASC) WITH (IGNORE_DUP_KEY = ON);'))
Check 'filtered index with an included column' ($tf.Contains('CREATE UNIQUE NONCLUSTERED INDEX [IX_f] ON [sa]]les].[Order] ([Name] ASC) INCLUDE ([Qty]) WHERE ([Qty]>(0));'))
Check 'disabled indexes stay disabled' ($tf.Contains('ALTER INDEX [IX_off] ON [sa]]les].[Order] DISABLE;'))
Check 'foreign key column order, actions and disabled state' ($tf.Contains('FOREIGN KEY ([Qty], [Id]) REFERENCES [dbo].[Ref]]T] ([B], [A]) ON DELETE CASCADE ON UPDATE SET NULL;') -and $tf.Contains('NOCHECK CONSTRAINT [FK_a];'))
Check 'system versioning is turned back on' ($tf.Contains('SET (SYSTEM_VERSIONING = ON (HISTORY_TABLE = [sa]]les].[OrderHist]));'))
Check 'disabled triggers stay disabled' ($tf.Contains("DISABLE TRIGGER [sa]]les].[tr]]1] ON [sa]]les].[Order];"))
Check 'indexes come before foreign keys, versioning comes last' ($tf.IndexOf('INDEX [IX_f]') -lt $tf.IndexOf('FOREIGN KEY') -and $tf.IndexOf('FOREIGN KEY') -lt $tf.IndexOf('SYSTEM_VERSIONING'))
Check 'old files are not merged into the combined script' (-not $all.Contains('STALE'))
Check 'all tables are created before any foreign key' ($all.IndexOf('CREATE TABLE [a].[b.c]') -ge 0 -and $all.LastIndexOf('CREATE TABLE') -lt $all.IndexOf('FOREIGN KEY'))
Check 'two objects with the same file name both get a file' ((Test-Path (Join-Path $exp 'Tables/a.b.c.sql')) -and (Test-Path (Join-Path $exp 'Tables/a.b.c_2.sql')))
Check 'a failed object leaves no file' (-not (Test-Path (Join-Path $exp 'Tables/bad.T.sql')))
Check 'views keep QUOTED_IDENTIFIER OFF and their triggers' ($vf -clike "SET QUOTED_IDENTIFIER OFF;`r`nGO`r`nCREATE VIEW*" -and $vf.Contains('CREATE TRIGGER trv'))
$u=[System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
Check 'reserved Windows names are avoided' ((Get-UniqueFileName 'CON' 'x' $u) -eq '_CON.x.sql')
Check 'names that differ only by case get separate files' ((Get-UniqueFileName 'd' 'A' $u) -eq 'd.A.sql' -and (Get-UniqueFileName 'd' 'a' $u) -eq 'd.a_2.sql')
$m = Protect-DiagText "client 'live.com#jo.o'neil@x-y.co.uk' oid 11111111-2222-3333-4444-555555555555 tok eyJhbGciOi.eyJzdWIi.sig-_1"
Check 'identities and tokens are removed from diagnostics' ($m -notmatch 'neil|1111|eyJ')
$log=Get-Content -Raw $script:DiagLogFile
Check 'a log is written' ($log.Length -gt 0)
# token diagnostics write no identity claims
$script:State.LastTokenPayload=$null; $script:DiagTokenJson=Join-Path $Out 'token_info.json'
$p=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"aud":"https://database.windows.net/","exp":1900000000,"upn":"a@b.com","oid":"zzz","name":"Jane"}')).TrimEnd('=').Replace('+','-').Replace('/','_')
Write-TokenDiagnostics -Token (ConvertTo-SecureString "aaa.$p.sig" -AsPlainText -Force)
$tj=Get-Content -Raw $script:DiagTokenJson
Check 'token diagnostics hold no identity' ($tj -match '"audience_is_sql": true' -and $tj -notmatch 'Jane|zzz|b\.com')
}
finally { Remove-Item -Recurse -Force $Out }
"$script:pass passed, $script:fail failed"
exit [int]($script:fail -gt 0)
