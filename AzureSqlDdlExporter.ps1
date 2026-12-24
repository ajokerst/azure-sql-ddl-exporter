<#
.SYNOPSIS
    Azure SQL DDL Exporter - a Windows GUI that scripts Azure SQL Database objects to .sql files.

.DESCRIPTION
    Sign in to Azure, pick a subscription, server, database and output folder, tick the
    objects, and export. Tables (with constraints, indexes, foreign keys and triggers),
    views, stored procedures and functions are written one file per object, plus one
    combined script per type. The tool only reads from the database.

    Diagnostic logs are written to logs\DDLExporter next to the script. Access tokens,
    e-mail style account names and GUIDs are masked in them. See README.md.

    Requires the Az.Accounts, Az.Sql and SqlServer modules.

.PARAMETER TenantId
    Optional Microsoft Entra tenant ID (or domain) to sign in to. Leave it out to use your default tenant.

.EXAMPLE
    .\AzureSqlDdlExporter.ps1

.EXAMPLE
    .\AzureSqlDdlExporter.ps1 -TenantId contoso.onmicrosoft.com
#>
param(
    [string]$TenantId = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

# -----------------------------
# Default save location
# -----------------------------
$script:TenantId = $TenantId
$documents = [Environment]::GetFolderPath('MyDocuments')
if (-not $documents) { $documents = $HOME }
$script:DefaultOutputPath = Join-Path $documents 'DatabaseContext'
try {
    if (-not (Test-Path -LiteralPath $script:DefaultOutputPath)) {
        $null = New-Item -ItemType Directory -Path $script:DefaultOutputPath -Force
    }
}
catch {
}

Import-Module Az.Accounts -ErrorAction Stop
Import-Module Az.Sql -ErrorAction Stop
Import-Module SqlServer -ErrorAction Stop

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Runtime.InteropServices
[System.Windows.Forms.Application]::EnableVisualStyles()

# -----------------------------
# Diagnostics bootstrap
# -----------------------------
$script:SessionStamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$script:DiagRoot = if ($PSScriptRoot) { Join-Path $PSScriptRoot 'logs\DDLExporter' } else { $env:TEMP }
$script:DiagFolder = Join-Path $script:DiagRoot "AzureSqlDdlExporter_Diag_$($script:SessionStamp)"
$script:SettingsFile = if ($PSScriptRoot) { Join-Path $PSScriptRoot 'DDLExporter.settings.json' } else { $null }
$script:Settings = $null
try { $null = New-Item -ItemType Directory -Path $script:DiagFolder -Force }
catch {
    # Script folder is read-only: fall back to the temp folder.
    $script:DiagFolder = Join-Path ([System.IO.Path]::GetTempPath()) "AzureSqlDdlExporter_Diag_$($script:SessionStamp)"
    $null = New-Item -ItemType Directory -Path $script:DiagFolder -Force
}
$script:DiagLogFile = Join-Path $script:DiagFolder "session.log"
$script:DiagTxtFile = Join-Path $script:DiagFolder "exception_dump.txt"
$script:DiagTokenJson = Join-Path $script:DiagFolder "token_info.json"
$script:DiagContextJson = Join-Path $script:DiagFolder "az_context.json"
$script:DiagConnJson = Join-Path $script:DiagFolder "connection_diagnostics.json"

# -----------------------------
# State
# -----------------------------
$script:State = @{
    Context            = $null
    Subscription       = $null
    Server             = $null
    Database           = $null
    OutputPath         = $script:DefaultOutputPath
    ChosenOutputPath   = $null      # folder the user picked or restored; only this is remembered
    Subscriptions      = @()
    Servers            = @()
    Databases          = @()
    SuppressEvents     = $false
    IsTreeUpdating     = $false
    ObjectsLoaded      = $false
    ExportInProgress   = $false
    CancelRequested    = $false
    LastTokenPayload   = $null
    ConnectionDiag     = [ordered]@{}
}

# -----------------------------
# Logging
# -----------------------------
function Protect-DiagText {
    <# Masks tokens, account names, GUIDs and the profile path before anything is written to disk. #>
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    $t = $Text -replace 'eyJ[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-]*', '<token>'
    $t = $t -replace '[A-Za-z0-9._%+\-#'']+@[A-Za-z0-9\-]+(\.[A-Za-z0-9\-]+)+', '<account>'
    $t = $t -replace '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}', '<guid>'
    if ($env:USERPROFILE) { $t = $t -replace [regex]::Escape($env:USERPROFILE), '%USERPROFILE%' }
    return $t
}

function Write-FileLine {
    param([string]$Text)
    try {
        Add-Content -LiteralPath $script:DiagLogFile -Value (Protect-DiagText $Text) -Encoding UTF8
    }
    catch {
    }
}

function Write-Log {
    param(
        [string]$Message,
        [ValidateSet('INFO','SUCCESS','WARN','ERROR','DEBUG')]
        [string]$Level = 'INFO'
    )

    $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'
    $line = "[$timestamp] [$Level] $Message"
    Write-FileLine $line

    if (-not $script:rtbLog) {
        Write-Host $line
        return
    }

    $color = switch ($Level) {
        'SUCCESS' { [System.Drawing.Color]::ForestGreen }
        'WARN'    { [System.Drawing.Color]::DarkGoldenrod }
        'ERROR'   { [System.Drawing.Color]::Firebrick }
        'DEBUG'   { [System.Drawing.Color]::SteelBlue }
        default   { [System.Drawing.Color]::FromArgb(50, 50, 50) }
    }

    try {
        $script:rtbLog.SelectionStart = $script:rtbLog.TextLength
        $script:rtbLog.SelectionLength = 0
        $script:rtbLog.SelectionColor = $color
        $script:rtbLog.AppendText($line + "`r`n")
        $script:rtbLog.SelectionColor = $script:rtbLog.ForeColor
        $script:rtbLog.ScrollToCaret()
        [System.Windows.Forms.Application]::DoEvents()
    }
    catch {
        Write-Host $line
    }
}

function Write-LogBlock {
    param(
        [string]$Title,
        [string]$Text,
        [string]$Level = 'DEBUG'
    )

    Write-Log "----- $Title BEGIN -----" $Level
    foreach ($line in ($Text -split "`r`n|`n")) {
        if (-not [string]::IsNullOrWhiteSpace($line)) {
            Write-Log $line $Level
        }
    }
    Write-Log "----- $Title END -----" $Level
}

function Save-JsonDiagnostic {
    param(
        [string]$Path,
        [object]$Object
    )

    try {
        Set-Content -LiteralPath $Path -Value (Protect-DiagText ($Object | ConvertTo-Json -Depth 4)) -Encoding UTF8
    }
    catch {
        Write-Log "Failed to save JSON diagnostic '$Path': $($_.Exception.Message)" 'WARN'
    }
}

function Show-ErrorDialog {
    param([string]$Message)

    [System.Windows.Forms.MessageBox]::Show(
        $Message,
        "Azure SQL DDL Exporter",
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Error
    ) | Out-Null
}

function Show-InfoDialog {
    param([string]$Message)

    [System.Windows.Forms.MessageBox]::Show(
        $Message,
        "Azure SQL DDL Exporter",
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Information
    ) | Out-Null
}

function Write-DebugError {
    param(
        [Parameter(Mandatory = $true)]
        [System.Management.Automation.ErrorRecord]$ErrorRecord,

        [string]$Context = 'Unhandled'
    )

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("===== DEBUG ERROR BEGIN: $Context =====")
    try { $lines.Add("Time: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff')") } catch {}
    try { $lines.Add("Message: $($ErrorRecord.Exception.Message)") } catch {}
    try { $lines.Add("Type: $($ErrorRecord.Exception.GetType().FullName)") } catch {}
    try { $lines.Add("Category: $($ErrorRecord.CategoryInfo.ToString())") } catch {}
    try { $lines.Add("FullyQualifiedErrorId: $($ErrorRecord.FullyQualifiedErrorId)") } catch {}
    try { $lines.Add("ScriptName: $($ErrorRecord.InvocationInfo.ScriptName)") } catch {}
    try { $lines.Add("ScriptLineNumber: $($ErrorRecord.InvocationInfo.ScriptLineNumber)") } catch {}
    try { $lines.Add("OffsetInLine: $($ErrorRecord.InvocationInfo.OffsetInLine)") } catch {}
    try { $lines.Add("CommandName: $($ErrorRecord.InvocationInfo.MyCommand.Name)") } catch {}
    try { $lines.Add("Line: $($ErrorRecord.InvocationInfo.Line)") } catch {}
    try { $lines.Add("PositionMessage: $($ErrorRecord.InvocationInfo.PositionMessage)") } catch {}
    try { $lines.Add("ScriptStackTrace: $($ErrorRecord.ScriptStackTrace)") } catch {}
    try { $lines.Add("Exception.ToString(): $($ErrorRecord.Exception.ToString())") } catch {}
    try { $lines.Add("StackTrace: $($ErrorRecord.Exception.StackTrace)") } catch {}
    try { $lines.Add("TargetSite: $($ErrorRecord.Exception.TargetSite)") } catch {}
    try { $lines.Add("Source: $($ErrorRecord.Exception.Source)") } catch {}
    try { $lines.Add("HResult: $($ErrorRecord.Exception.HResult)") } catch {}
    try { if ($ErrorRecord.ErrorDetails -and $ErrorRecord.ErrorDetails.Message) { $lines.Add("ErrorDetails: $($ErrorRecord.ErrorDetails.Message)") } } catch {}

    $inner = $ErrorRecord.Exception.InnerException
    $depth = 1
    while ($inner) {
        try { $lines.Add("Inner[$depth].Type: $($inner.GetType().FullName)") } catch {}
        try { $lines.Add("Inner[$depth].Message: $($inner.Message)") } catch {}
        try { $lines.Add("Inner[$depth].ToString(): $($inner.ToString())") } catch {}
        try { $lines.Add("Inner[$depth].StackTrace: $($inner.StackTrace)") } catch {}
        $inner = $inner.InnerException
        $depth++
    }

    $lines.Add("===== DEBUG ERROR END: $Context =====")

    foreach ($line in $lines) {
        Write-Log $line 'ERROR'
    }

    try {
        Add-Content -LiteralPath $script:DiagTxtFile -Value (Protect-DiagText (($lines -join "`r`n") + "`r`n`r`n")) -Encoding UTF8
    }
    catch {
    }
}

function Invoke-Step {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name,

        [Parameter(Mandatory = $true)]
        [scriptblock]$Action
    )

    Write-Log "START: $Name" 'DEBUG'
    try {
        & $Action
        Write-Log "END: $Name" 'DEBUG'
    }
    catch {
        Write-DebugError -ErrorRecord $_ -Context $Name
        throw
    }
}

trap {
    Write-DebugError -ErrorRecord $_ -Context 'TRAP'
    continue
}

# -----------------------------
# Token helpers
# -----------------------------
function Convert-SecureStringToPlainText {
    param(
        [Parameter(Mandatory = $true)]
        [System.Security.SecureString]$SecureString
    )

    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($SecureString)
    try {
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    }
    finally {
        if ($bstr -ne [IntPtr]::Zero) {
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        }
    }
}

function Get-PlainTextToken {
    param(
        [Parameter(Mandatory = $true)]
        [object]$TokenObject
    )

    if ($null -eq $TokenObject) {
        throw "Token object is null."
    }

    if ($TokenObject -is [System.Security.SecureString]) {
        return (Convert-SecureStringToPlainText -SecureString $TokenObject)
    }

    return [string]$TokenObject
}

# -----------------------------
# JWT / identity diagnostics
# -----------------------------
function Convert-FromUnixTime {
    param([Nullable[long]]$UnixTime)

    if ($null -eq $UnixTime) { return $null }

    try {
        return ([DateTimeOffset]'1970-01-01T00:00:00Z').AddSeconds([double]$UnixTime).ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss zzz')
    }
    catch {
        return $null
    }
}

function Decode-Base64Url {
    param([string]$Text)

    $normalized = $Text.Replace('-', '+').Replace('_', '/')
    switch ($normalized.Length % 4) {
        0 { }
        2 { $normalized += '==' }
        3 { $normalized += '=' }
        default { throw "Invalid Base64Url segment length." }
    }

    $bytes = [System.Convert]::FromBase64String($normalized)
    return [System.Text.Encoding]::UTF8.GetString($bytes)
}

function Write-TokenDiagnostics {
    <# Records only whether the token is for Azure SQL and when it expires. No identity claims. #>
    param([object]$Token)

    try {
        $parts = (Get-PlainTextToken -TokenObject $Token).Split('.')
        if ($parts.Count -lt 2) { throw "Token format is invalid." }
        $payload = Decode-Base64Url -Text $parts[1] | ConvertFrom-Json

        $expires = $null
        if ($payload.PSObject.Properties['exp']) { $expires = Convert-FromUnixTime ([long]$payload.exp) }
        $audience = if ($payload.PSObject.Properties['aud']) { [string]$payload.aud } else { '' }

        $summary = [ordered]@{
            audience_is_sql = ($audience.TrimEnd('/') -eq 'https://database.windows.net')
            expires_local   = $expires
        }

        $script:State.LastTokenPayload = $summary
        Save-JsonDiagnostic -Path $script:DiagTokenJson -Object $summary
        Write-LogBlock -Title "TOKEN SUMMARY" -Text (($summary | Format-List | Out-String).Trim()) -Level 'DEBUG'
    }
    catch {
        Write-DebugError -ErrorRecord $_ -Context 'Write-TokenDiagnostics'
        Write-Log "Failed to read the token expiry." 'WARN'
    }
}

function Write-ContextDiagnostics {
    try {
        $ctx = Get-AzContext -ErrorAction SilentlyContinue
        if (-not $ctx) {
            Write-Log "No Azure context is currently available." 'WARN'
            return
        }

        $ctxSummary = [ordered]@{
            account_type = [string]$ctx.Account.Type
            environment  = [string]$ctx.Environment.Name
            host_name    = $Host.Name
            ps_version   = $PSVersionTable.PSVersion.ToString()
        }

        Save-JsonDiagnostic -Path $script:DiagContextJson -Object $ctxSummary
        Write-LogBlock -Title "AZ CONTEXT" -Text (($ctxSummary | Format-List | Out-String).Trim()) -Level 'DEBUG'
    }
    catch {
        Write-DebugError -ErrorRecord $_ -Context 'Write-ContextDiagnostics'
    }
}

function Write-ObjectProperties {
    param(
        [string]$Title,
        [object]$InputObject
    )

    try {
        if ($null -eq $InputObject) {
            Write-Log ("{0}: <null>" -f $Title) 'WARN'
            return
        }

        $text = ($InputObject | Format-List * | Out-String).Trim()
        if (-not [string]::IsNullOrWhiteSpace($text)) {
            Write-LogBlock -Title $Title -Text $text -Level 'DEBUG'
        }
    }
    catch {
        Write-DebugError -ErrorRecord $_ -Context "Write-ObjectProperties.$Title"
    }
}

function Get-SqlServerEntraAdminDiagnostic {
    param(
        [string]$ResourceGroupName,
        [string]$ServerName
    )

    try {
        $cmd = Get-Command -Name Get-AzSqlServerActiveDirectoryAdministrator -ErrorAction SilentlyContinue
        if (-not $cmd) {
            Write-Log "Get-AzSqlServerActiveDirectoryAdministrator command is not available in this environment." 'WARN'
            return
        }

        $admin = Get-AzSqlServerActiveDirectoryAdministrator -ResourceGroupName $ResourceGroupName -ServerName $ServerName -ErrorAction SilentlyContinue
        if ($admin) {
            Write-Log "An Entra admin is configured for server '$ServerName'." 'DEBUG'
        }
        else {
            Write-Log "No SQL Server Entra admin information was returned for server '$ServerName'." 'WARN'
        }
    }
    catch {
        Write-DebugError -ErrorRecord $_ -Context 'Get-SqlServerEntraAdminDiagnostic'
    }
}

# -----------------------------
# UI/general helpers
# -----------------------------
function Get-FolderPath {
    $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
    $dialog.Description = "Select folder to save exported DDL files"
    $dialog.ShowNewFolderButton = $true

    # NOTE: RootFolder = Desktop (the default) is required for SelectedPath to
    # actually pre-expand the tree to a nested path. RootFolder = MyComputer
    # shows only drives and silently ignores SelectedPath in WinForms.
    $dialog.RootFolder = [System.Environment+SpecialFolder]::Desktop

    if ($script:State.OutputPath -and (Test-Path -LiteralPath $script:State.OutputPath)) {
        $dialog.SelectedPath = $script:State.OutputPath
    }
    elseif (Test-Path -LiteralPath $script:DefaultOutputPath) {
        $dialog.SelectedPath = $script:DefaultOutputPath
    }

    if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        return $dialog.SelectedPath
    }

    return $null
}

function Get-SqlAccessToken {
    $tokenObj = (Get-AzAccessToken -ResourceUrl "https://database.windows.net" -ErrorAction Stop).Token
    return (Get-PlainTextToken -TokenObject $tokenObj)
}

function Escape-BracketName {
    param([string]$Name)
    return $Name.Replace(']', ']]')
}

function Get-QualifiedName {
    param(
        [string]$SchemaName,
        [string]$ObjectName
    )

    return "[{0}].[{1}]" -f (Escape-BracketName $SchemaName), (Escape-BracketName $ObjectName)
}

function Get-SafeFileName {
    param([string]$Name)

    $safe = $Name
    foreach ($c in [System.IO.Path]::GetInvalidFileNameChars()) {
        $safe = $safe.Replace($c, '_')
    }
    return $safe
}

function Get-ObjectKey {
    # NUL separator: "a.b" + "c" and "a" + "b.c" must not share a key.
    param([string]$SchemaName, [string]$ObjectName)
    return "$SchemaName`0$ObjectName"
}

function New-OrdinalMap {
    # Case-sensitive, so case-sensitive databases do not merge objects that differ only by case.
    return [hashtable]::new([System.StringComparer]::Ordinal)
}

function Get-UniqueFileName {
    <# schema.object.sql, made safe for Windows and unique (case-insensitively) within $Used. #>
    param(
        [string]$SchemaName,
        [string]$ObjectName,
        [System.Collections.Generic.HashSet[string]]$Used
    )
    $base = "{0}.{1}" -f (Get-SafeFileName $SchemaName), (Get-SafeFileName $ObjectName)
    if ($base.Split('.')[0] -match '^(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])$') { $base = "_$base" }
    $name = "$base.sql"
    $n = 2
    while (-not $Used.Add($name)) {
        $name = "{0}_{1}.sql" -f $base, $n
        $n++
    }
    return $name
}

function Set-Busy {
    param([bool]$Busy)

    try { $form.UseWaitCursor = $Busy } catch {}

    try {
        if ($Busy) {
            $progressBar.Style = 'Marquee'
            $progressBar.MarqueeAnimationSpeed = 25
        }
        else {
            $progressBar.Style = 'Blocks'
            $progressBar.MarqueeAnimationSpeed = 0
            $progressBar.Value = 0
        }
    }
    catch {
    }

    [System.Windows.Forms.Application]::DoEvents()
}

function Reset-ExportProgress {
    try {
        $exportProgressBar.Style = 'Blocks'
        $exportProgressBar.Minimum = 0
        $exportProgressBar.Maximum = 100
        $exportProgressBar.Value = 0
        $lblExportStatus.Text = "Export status: idle"
        $lblExportPercent.Text = "0%"
        [System.Windows.Forms.Application]::DoEvents()
    }
    catch {
    }
}

function Set-ExportProgress {
    param(
        [int]$Current,
        [int]$Total,
        [string]$Status
    )

    try {
        if ($Total -le 0) {
            $percent = 0
        }
        else {
            $percent = [Math]::Floor(($Current / $Total) * 100)
            if ($percent -lt 0) { $percent = 0 }
            if ($percent -gt 100) { $percent = 100 }
        }

        $exportProgressBar.Style = 'Blocks'
        $exportProgressBar.Minimum = 0
        $exportProgressBar.Maximum = 100
        $exportProgressBar.Value = $percent
        $lblExportStatus.Text = "Export status: $Status"
        $lblExportPercent.Text = "$percent%"
        [System.Windows.Forms.Application]::DoEvents()
    }
    catch {
    }
}

function Set-ControlStates {
    param(
        [bool]$Subscription = $false,
        [bool]$Server = $false,
        [bool]$Database = $false,
        [bool]$Output = $false,
        [bool]$Objects = $false,
        [bool]$Export = $false
    )

    $btnLogin.Enabled = -not $script:State.ExportInProgress
    $cmbSubscription.Enabled = $Subscription -and (-not $script:State.ExportInProgress)
    $cmbServer.Enabled = $Server -and (-not $script:State.ExportInProgress)
    $cmbDatabase.Enabled = $Database -and (-not $script:State.ExportInProgress)
    $btnBrowseOutput.Enabled = $Output -and (-not $script:State.ExportInProgress)
    $treeObjects.Enabled = $Objects -and (-not $script:State.ExportInProgress)
    $btnSelectAll.Enabled = $Objects -and (-not $script:State.ExportInProgress)
    $btnClearAll.Enabled = $Objects -and (-not $script:State.ExportInProgress)
    $btnExport.Enabled = $Export -and (-not $script:State.ExportInProgress)
    $btnTestConnection.Enabled = $Database -and $Output -and (-not $script:State.ExportInProgress)
    $btnClose.Enabled = -not $script:State.ExportInProgress
    try { $btnCancelExport.Enabled = $script:State.ExportInProgress } catch {}
}

function Set-ComboItems {
    param(
        [System.Windows.Forms.ComboBox]$Combo,
        [string[]]$Items,
        [string]$Placeholder
    )

    $script:State.SuppressEvents = $true
    try {
        $Combo.BeginUpdate()
        $Combo.Items.Clear()

        if (-not [string]::IsNullOrWhiteSpace($Placeholder)) {
            [void]$Combo.Items.Add($Placeholder)
        }

        foreach ($item in $Items) {
            [void]$Combo.Items.Add([string]$item)
        }

        if ($Combo.Items.Count -gt 0) {
            $Combo.SelectedIndex = 0
        }

        $Combo.EndUpdate()
    }
    finally {
        $script:State.SuppressEvents = $false
    }
}

function Reset-AllSelections {
    $script:State.SuppressEvents = $true
    try {
        $script:State.Subscription = $null
        $script:State.Server = $null
        $script:State.Database = $null
        $script:State.OutputPath = $script:DefaultOutputPath
        $script:State.Subscriptions = @()
        $script:State.Servers = @()
        $script:State.Databases = @()
        $script:State.ObjectsLoaded = $false

        $cmbSubscription.Items.Clear()
        $cmbServer.Items.Clear()
        $cmbDatabase.Items.Clear()
        $txtOutputFolder.Text = $script:DefaultOutputPath
        $treeObjects.Nodes.Clear()
    }
    finally {
        $script:State.SuppressEvents = $false
    }

    $lblSelectionSummary.Text = "Selected objects: 0"
    Reset-ExportProgress
}

function Reset-AfterSubscription {
    $script:State.SuppressEvents = $true
    try {
        $script:State.Server = $null
        $script:State.Database = $null
        $script:State.OutputPath = $script:DefaultOutputPath
        $script:State.Servers = @()
        $script:State.Databases = @()
        $script:State.ObjectsLoaded = $false

        $cmbServer.Items.Clear()
        $cmbDatabase.Items.Clear()
        $txtOutputFolder.Text = $script:DefaultOutputPath
        $treeObjects.Nodes.Clear()
    }
    finally {
        $script:State.SuppressEvents = $false
    }

    $lblSelectionSummary.Text = "Selected objects: 0"
    Reset-ExportProgress
}

function Reset-AfterServer {
    $script:State.SuppressEvents = $true
    try {
        $script:State.Database = $null
        $script:State.OutputPath = $script:DefaultOutputPath
        $script:State.Databases = @()
        $script:State.ObjectsLoaded = $false

        $cmbDatabase.Items.Clear()
        $txtOutputFolder.Text = $script:DefaultOutputPath
        $treeObjects.Nodes.Clear()
    }
    finally {
        $script:State.SuppressEvents = $false
    }

    $lblSelectionSummary.Text = "Selected objects: 0"
    Reset-ExportProgress
}

function Reset-AfterDatabase {
    $script:State.OutputPath = $script:DefaultOutputPath
    $script:State.ObjectsLoaded = $false
    $txtOutputFolder.Text = $script:DefaultOutputPath
    $treeObjects.Nodes.Clear()
    $lblSelectionSummary.Text = "Selected objects: 0"
    Reset-ExportProgress
}

function Reset-ObjectsOnly {
    $script:State.ObjectsLoaded = $false
    $treeObjects.Nodes.Clear()
    $lblSelectionSummary.Text = "Selected objects: 0"
    Reset-ExportProgress
}

function Get-SelectedSubscription {
    if ($cmbSubscription.SelectedIndex -le 0) { return $null }
    $idx = $cmbSubscription.SelectedIndex - 1
    if ($idx -lt $script:State.Subscriptions.Count) { return $script:State.Subscriptions[$idx] }
    return $null
}

function Get-SelectedServer {
    if ($cmbServer.SelectedIndex -le 0) { return $null }
    $idx = $cmbServer.SelectedIndex - 1
    if ($idx -lt $script:State.Servers.Count) { return $script:State.Servers[$idx] }
    return $null
}

function Get-SelectedDatabase {
    if ($cmbDatabase.SelectedIndex -le 0) { return $null }
    $idx = $cmbDatabase.SelectedIndex - 1
    if ($idx -lt $script:State.Databases.Count) { return $script:State.Databases[$idx] }
    return $null
}

function Get-SelectedObjects {
    $results = New-Object System.Collections.ArrayList

    function Walk-Nodes {
        param(
            [System.Windows.Forms.TreeNodeCollection]$Nodes,
            [System.Collections.ArrayList]$Target
        )

        foreach ($node in $Nodes) {
            if ($node.Tag -and $node.Tag.NodeType -eq 'Object' -and $node.Checked) {
                [void]$Target.Add($node.Tag)
            }

            if ($node.Nodes.Count -gt 0) {
                Walk-Nodes -Nodes $node.Nodes -Target $Target
            }
        }
    }

    if ($null -ne $treeObjects -and $null -ne $treeObjects.Nodes -and $treeObjects.Nodes.Count -gt 0) {
        Walk-Nodes -Nodes $treeObjects.Nodes -Target $results
    }

    return $results.ToArray()
}

function Update-SelectionSummary {
    $selected = Get-SelectedObjects

    if ($null -eq $selected) {
        $count = 0
    }
    elseif ($selected -is [array]) {
        $count = $selected.Count
    }
    else {
        $count = 1
    }

    $lblSelectionSummary.Text = "Selected objects: $count"
}

function Set-ChildCheckState {
    param(
        [System.Windows.Forms.TreeNode]$Node,
        [bool]$Checked
    )

    foreach ($child in $Node.Nodes) {
        $child.Checked = $Checked
        Set-ChildCheckState -Node $child -Checked $Checked
    }
}

function Update-ParentCheckState {
    param([System.Windows.Forms.TreeNode]$Node)

    if (-not $Node) { return }

    $allChecked = $true
    foreach ($child in $Node.Nodes) {
        if (-not $child.Checked) {
            $allChecked = $false
            break
        }
    }

    $Node.Checked = $allChecked
    Update-ParentCheckState -Node $Node.Parent
}

# -----------------------------
# SQL connection diagnostics
# -----------------------------
function Invoke-ConnectionProbe {
    param(
        [string]$ServerInstance,
        [string]$DatabaseName,
        [string]$AccessToken,
        [string]$Label
    )

    $query = @"
SELECT
    DB_NAME() AS CurrentDatabase,
    @@SERVERNAME AS ServerName;
"@

    try {
        $row = Invoke-Sqlcmd -ServerInstance $ServerInstance -Database $DatabaseName -AccessToken $AccessToken -Query $query -ErrorAction Stop | Select-Object -First 1

        $result = [ordered]@{
            label          = $Label
            server         = $ServerInstance
            database       = $DatabaseName
            success        = $true
            current_db     = $row.CurrentDatabase
            server_name    = $row.ServerName
            tested_at      = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        }

        Write-LogBlock -Title "CONNECTION PROBE $Label" -Text (($result | Format-List | Out-String).Trim()) -Level 'DEBUG'
        return $result
    }
    catch {
        Write-DebugError -ErrorRecord $_ -Context "Invoke-ConnectionProbe.$Label.$DatabaseName"

        $result = [ordered]@{
            label       = $Label
            server      = $ServerInstance
            database    = $DatabaseName
            success     = $false
            message     = $_.Exception.Message
            type        = $_.Exception.GetType().FullName
            tested_at   = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        }

        try {
            if ($_.Exception.Number) { $result.sql_number = $_.Exception.Number }
        }
        catch {
        }

        Write-LogBlock -Title "CONNECTION PROBE $Label FAILED" -Text (($result | Format-List | Out-String).Trim()) -Level 'WARN'
        return $result
    }
}

function Run-ConnectionDiagnostics {
    param(
        [bool]$ThrowOnTargetFailure = $true
    )

    if (-not $script:State.Server -or -not $script:State.Database) {
        Show-InfoDialog "Select a server and database first."
        return $false
    }

    Set-Busy $true
    try {
        Write-ContextDiagnostics
        Write-ObjectProperties -Title "SELECTED SERVER" -InputObject $script:State.Server
        Write-ObjectProperties -Title "SELECTED DATABASE" -InputObject $script:State.Database
        Get-SqlServerEntraAdminDiagnostic -ResourceGroupName $script:State.Server.ResourceGroupName -ServerName $script:State.Server.ServerName

        Write-Log "Obtaining Azure SQL access token..." 'INFO'
        $token = Get-SqlAccessToken
        Write-TokenDiagnostics -Token $token

        $diag = [ordered]@{
            tested_at      = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
            fqdn           = $script:State.Server.FullyQualifiedDN
            server_name    = $script:State.Server.ServerName
            resource_group = $script:State.Server.ResourceGroupName
            target_db      = $script:State.Database.DatabaseName
            master_test    = $null
            target_test    = $null
            token_summary  = $script:State.LastTokenPayload
        }

        Write-Log "Testing connection to master..." 'INFO'
        $diag.master_test = Invoke-ConnectionProbe -ServerInstance $script:State.Server.FullyQualifiedDN -DatabaseName 'master' -AccessToken $token -Label 'MASTER'

        Write-Log "Testing connection to selected database '$($script:State.Database.DatabaseName)'..." 'INFO'
        $diag.target_test = Invoke-ConnectionProbe -ServerInstance $script:State.Server.FullyQualifiedDN -DatabaseName $script:State.Database.DatabaseName -AccessToken $token -Label 'TARGET'

        $script:State.ConnectionDiag = $diag
        Save-JsonDiagnostic -Path $script:DiagConnJson -Object $diag
        Write-Log "Connection diagnostics written to: $script:DiagConnJson" 'INFO'

        if (-not $diag.target_test.success) {
            if ($diag.master_test.success) {
                Write-Log "Master connection succeeded but selected database connection failed." 'WARN'
                Write-Log "This usually points to a database-level principal or permission mapping issue." 'WARN'
            }
            else {
                Write-Log "Both master and selected database connection tests failed." 'WARN'
                Write-Log "This usually points to a server-level Entra configuration or principal-resolution issue." 'WARN'
            }

            if ($ThrowOnTargetFailure) {
                throw "Connection test failed for '$($script:State.Database.DatabaseName)': $($diag.target_test.message)"
            }

            return $false
        }

        Write-Log "Selected database connection test succeeded." 'SUCCESS'
        return $true
    }
    catch {
        Write-DebugError -ErrorRecord $_ -Context 'Run-ConnectionDiagnostics'
        if ($ThrowOnTargetFailure) { throw }
        return $false
    }
    finally {
        Set-Busy $false
    }
}

# -----------------------------
# Data loading
# -----------------------------
function Load-Subscriptions {
    Set-Busy $true
    try {
        Write-Log "Loading Azure subscriptions..." 'INFO'

        $azArgs = @{ ErrorAction = 'Stop' }
        if ($script:TenantId) { $azArgs['TenantId'] = $script:TenantId }
        $script:State.Subscriptions = @(Get-AzSubscription @azArgs | Sort-Object Name | ForEach-Object {
            [pscustomobject]@{
                Name = $_.Name
                Id   = $_.Id
            }
        })

        if ($script:State.Subscriptions.Count -eq 0) {
            throw "No subscriptions were found for the signed-in account."
        }

        $display = @($script:State.Subscriptions | ForEach-Object { $_.Name })
        Set-ComboItems -Combo $cmbSubscription -Items $display -Placeholder '-- Select a subscription --'

        Set-ControlStates -Subscription $true
        Write-Log "Loaded $($script:State.Subscriptions.Count) subscription(s)." 'SUCCESS'
    }
    catch {
        Write-DebugError -ErrorRecord $_ -Context 'Load-Subscriptions'
        Write-Log "Failed to load subscriptions: $($_.Exception.Message)" 'ERROR'
        Show-ErrorDialog $_.Exception.Message
        Set-ControlStates -Subscription $true
    }
    finally {
        Set-Busy $false
    }
}

function Load-ServersForSubscription {
    param([object]$Subscription)

    if (-not $Subscription) { return }

    Set-Busy $true
    try {
        Reset-AfterSubscription
        Set-ControlStates -Subscription $true

        Write-Log "Switching context to subscription '$($Subscription.Name)'..." 'INFO'
        $azArgs = @{ SubscriptionId = $Subscription.Id; ErrorAction = 'Stop' }
        if ($script:TenantId) { $azArgs['Tenant'] = $script:TenantId }
        Set-AzContext @azArgs | Out-Null

        Write-ContextDiagnostics

        Write-Log "Loading Azure SQL servers for '$($Subscription.Name)'..." 'INFO'
        $script:State.Servers = @(Get-AzSqlServer -ErrorAction Stop | Sort-Object ServerName | ForEach-Object {
            [pscustomobject]@{
                ServerName        = $_.ServerName
                FullyQualifiedDN  = $_.FullyQualifiedDomainName
                ResourceGroupName = $_.ResourceGroupName
                DisplayName       = "{0}   |   {1}" -f $_.ServerName, $_.ResourceGroupName
            }
        })

        if ($script:State.Servers.Count -eq 0) {
            Set-ComboItems -Combo $cmbServer -Items @() -Placeholder '-- No servers found in this subscription --'
            Write-Log "No Azure SQL servers found in '$($Subscription.Name)'." 'WARN'
            Set-ControlStates -Subscription $true -Server $true
            return
        }

        $display = @($script:State.Servers | ForEach-Object { $_.DisplayName })
        Set-ComboItems -Combo $cmbServer -Items $display -Placeholder '-- Select a server --'

        Set-ControlStates -Subscription $true -Server $true
        Write-Log "Loaded $($script:State.Servers.Count) server(s) for '$($Subscription.Name)'." 'SUCCESS'
    }
    catch {
        Write-DebugError -ErrorRecord $_ -Context 'Load-ServersForSubscription'
        Write-Log "Failed to load servers: $($_.Exception.Message)" 'ERROR'
        Show-ErrorDialog $_.Exception.Message
        Set-ControlStates -Subscription $true
    }
    finally {
        Set-Busy $false
    }
}

function Load-DatabasesForServer {
    param([object]$Server)

    if (-not $Server) { return }

    Set-Busy $true
    try {
        Reset-AfterServer
        Set-ControlStates -Subscription $true -Server $true

        Write-ObjectProperties -Title "SELECTED SERVER" -InputObject $Server
        Write-Log "Loading databases for server '$($Server.ServerName)'..." 'INFO'

        # Capture values for the runspace (no closures over $Server in PS 5.1)
        $rg      = $Server.ResourceGroupName
        $sn      = $Server.ServerName
        $azCtx   = Get-AzContext

        $syncHash = [hashtable]::Synchronized(@{
            Done      = $false
            Databases = $null
            AdminInfo = $null
            Error     = $null
        })

        $rs = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
        $rs.ApartmentState = 'STA'
        $rs.ThreadOptions  = 'ReuseThread'
        $rs.Open()
        $rs.SessionStateProxy.SetVariable('syncHash', $syncHash)
        $rs.SessionStateProxy.SetVariable('rg',       $rg)
        $rs.SessionStateProxy.SetVariable('sn',       $sn)
        $rs.SessionStateProxy.SetVariable('azCtx',    $azCtx)

        $ps = [powershell]::Create()
        $ps.Runspace = $rs
        $null = $ps.AddScript({
            Import-Module Az.Accounts -ErrorAction SilentlyContinue
            Import-Module Az.Sql      -ErrorAction SilentlyContinue
            try { Set-AzContext $azCtx -ErrorAction SilentlyContinue | Out-Null } catch {}

            # Entra admin diagnostic (non-fatal)
            try {
                $syncHash.AdminInfo = Get-AzSqlServerActiveDirectoryAdministrator `
                    -ResourceGroupName $rg -ServerName $sn -ErrorAction SilentlyContinue
            } catch {}

            # Main work
            try {
                $syncHash.Databases = @(
                    Get-AzSqlDatabase -ResourceGroupName $rg -ServerName $sn -ErrorAction Stop |
                    Where-Object { $_.DatabaseName -ne 'master' } |
                    Sort-Object DatabaseName |
                    ForEach-Object { [pscustomobject]@{ DatabaseName = $_.DatabaseName } }
                )
            }
            catch {
                $syncHash.Error = $_
            }
            finally {
                $syncHash.Done = $true
            }
        })

        $null = $ps.BeginInvoke()

        # DoEvents below lets clicks through, so block a second selection while this one loads.
        $btnLogin.Enabled = $false
        $cmbSubscription.Enabled = $false
        $cmbServer.Enabled = $false

        # Pump the message loop while the background runspace works
        while (-not $syncHash.Done) {
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 50
        }

        $ps.Dispose()
        $rs.Close()
        $rs.Dispose()

        # Log admin diagnostic result back on the UI thread
        if ($syncHash.AdminInfo) {
            Write-Log "An Entra admin is configured for server '$sn'." 'DEBUG'
        }
        else {
            Write-Log "No Entra admin info returned for '$sn'." 'WARN'
        }

        if ($syncHash.Error) {
            Write-DebugError -ErrorRecord $syncHash.Error -Context 'Load-DatabasesForServer'
            Write-Log "Failed to load databases: $($syncHash.Error.Exception.Message)" 'ERROR'
            Show-ErrorDialog $syncHash.Error.Exception.Message
            Set-ControlStates -Subscription $true -Server $true
            return
        }

        $script:State.Databases = $syncHash.Databases

        if ($script:State.Databases.Count -eq 0) {
            Set-ComboItems -Combo $cmbDatabase -Items @() -Placeholder '-- No user databases found on this server --'
            Write-Log "No user databases found on '$sn'." 'WARN'
            Set-ControlStates -Subscription $true -Server $true -Database $true
            return
        }

        $display = @($script:State.Databases | ForEach-Object { $_.DatabaseName })
        Set-ComboItems -Combo $cmbDatabase -Items $display -Placeholder '-- Select a database --'
        Set-ControlStates -Subscription $true -Server $true -Database $true
        Write-Log "Loaded $($script:State.Databases.Count) database(s) for '$sn'." 'SUCCESS'
    }
    catch {
        Write-DebugError -ErrorRecord $_ -Context 'Load-DatabasesForServer'
        Write-Log "Failed to load databases: $($_.Exception.Message)" 'ERROR'
        Show-ErrorDialog $_.Exception.Message
        Set-ControlStates -Subscription $true -Server $true
    }
    finally {
        Set-Busy $false
    }
}

function Get-DatabaseObjects {
    param(
        [string]$ServerInstance,
        [string]$DatabaseName,
        [string]$AccessToken
    )

    $query = @"
WITH object_list AS (
    SELECT s.name AS SchemaName, t.name AS ObjectName, 'Tables' AS ObjectType, 'U' AS SqlType
    FROM sys.tables t
    INNER JOIN sys.schemas s ON t.schema_id = s.schema_id
    WHERE t.is_ms_shipped = 0

    UNION ALL

    SELECT s.name, v.name, 'Views', 'V'
    FROM sys.views v
    INNER JOIN sys.schemas s ON v.schema_id = s.schema_id
    WHERE v.is_ms_shipped = 0

    UNION ALL

    SELECT s.name, p.name, 'Stored Procedures', 'P'
    FROM sys.procedures p
    INNER JOIN sys.schemas s ON p.schema_id = s.schema_id
    WHERE p.is_ms_shipped = 0

    UNION ALL

    SELECT s.name, o.name, 'Functions', o.type
    FROM sys.objects o
    INNER JOIN sys.schemas s ON o.schema_id = s.schema_id
    WHERE o.type IN ('TF', 'IF', 'FN', 'AF', 'FS', 'FT')
    AND o.is_ms_shipped = 0
)
SELECT SchemaName, ObjectName, ObjectType, SqlType
FROM object_list
ORDER BY SchemaName, ObjectType, ObjectName
"@

    $result = Invoke-Sqlcmd `
        -ServerInstance $ServerInstance `
        -Database $DatabaseName `
        -AccessToken $AccessToken `
        -Query $query `
        -ErrorAction Stop

    return $result
}

function Populate-ObjectTree {
    param([array]$Objects)

    $treeObjects.BeginUpdate()
    $treeObjects.Nodes.Clear()

    $schemaGroups = @($Objects | Group-Object SchemaName | Sort-Object Name)

    foreach ($schemaGroup in $schemaGroups) {
        $schemaNode = New-Object System.Windows.Forms.TreeNode($schemaGroup.Name)
        $schemaNode.Tag = [pscustomobject]@{
            NodeType   = 'Schema'
            SchemaName = $schemaGroup.Name
        }

        $typeGroups = @($schemaGroup.Group | Group-Object ObjectType | Sort-Object Name)

        foreach ($typeGroup in $typeGroups) {
            $typeNode = New-Object System.Windows.Forms.TreeNode($typeGroup.Name)
            $typeNode.Tag = [pscustomobject]@{
                NodeType   = 'ObjectType'
                SchemaName = $schemaGroup.Name
                ObjectType = $typeGroup.Name
            }

            foreach ($obj in @($typeGroup.Group | Sort-Object ObjectName)) {
                $objNode = New-Object System.Windows.Forms.TreeNode($obj.ObjectName)
                $objNode.Tag = [pscustomobject]@{
                    NodeType   = 'Object'
                    SchemaName = $obj.SchemaName
                    ObjectType = $obj.ObjectType
                    ObjectName = $obj.ObjectName
                    SqlType    = $obj.SqlType
                }
                [void]$typeNode.Nodes.Add($objNode)
            }

            [void]$schemaNode.Nodes.Add($typeNode)
        }

        [void]$treeObjects.Nodes.Add($schemaNode)
    }

    $treeObjects.ExpandAll()
    $treeObjects.EndUpdate()
    Update-SelectionSummary
}

function Load-ObjectsForDatabase {
    if (-not $script:State.Server -or -not $script:State.Database) {
        Show-InfoDialog "Select a server and database first."
        return
    }

    if ([string]::IsNullOrWhiteSpace($script:State.OutputPath)) {
        Show-InfoDialog "Choose an output folder first."
        return
    }

    Set-Busy $true
    try {
        Reset-ObjectsOnly
        Set-ControlStates -Subscription $true -Server $true -Database $true -Output $true

        $ok = Run-ConnectionDiagnostics -ThrowOnTargetFailure $true
        if (-not $ok) {
            throw "Target database connection test failed."
        }

        $token = Get-SqlAccessToken
        Write-Log "Loading database objects..." 'INFO'
        $objects = @(Get-DatabaseObjects -ServerInstance $script:State.Server.FullyQualifiedDN -DatabaseName $script:State.Database.DatabaseName -AccessToken $token)

        if ($objects.Count -eq 0) {
            Write-Log "No exportable objects were found in '$($script:State.Database.DatabaseName)'." 'WARN'
            Show-InfoDialog "No exportable objects were found in the selected database."
            Set-ControlStates -Subscription $true -Server $true -Database $true -Output $true
            return
        }

        Populate-ObjectTree -Objects $objects
        $script:State.ObjectsLoaded = $true

        Set-ControlStates -Subscription $true -Server $true -Database $true -Output $true -Objects $true -Export $true
        Write-Log "Loaded $($objects.Count) object(s) from '$($script:State.Database.DatabaseName)'." 'SUCCESS'
    }
    catch {
        Write-DebugError -ErrorRecord $_ -Context 'Load-ObjectsForDatabase'
        Write-Log "Failed to load objects: $($_.Exception.Message)" 'ERROR'
        Show-ErrorDialog @"
Failed while loading database objects.

Diagnostic folder:
$($script:DiagFolder)

Look at:
- $($script:DiagLogFile)
- $($script:DiagTxtFile)
- $($script:DiagTokenJson)
- $($script:DiagContextJson)
- $($script:DiagConnJson)

Last error:
$($_.Exception.Message)
"@
        Set-ControlStates -Subscription $true -Server $true -Database $true -Output $true
    }
    finally {
        Set-Busy $false
    }
}

# -----------------------------
# Export functions
# -----------------------------
function Initialize-ExportFolders {
    param([string]$BasePath)

    $folders = [ordered]@{
        Tables           = Join-Path $BasePath "Tables"
        Views            = Join-Path $BasePath "Views"
        StoredProcedures = Join-Path $BasePath "StoredProcedures"
        Functions        = Join-Path $BasePath "Functions"
    }

    foreach ($folder in $folders.Values) {
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
    }

    return $folders
}

# ---------------------------------------------------------------------------
# DDL builders - batch catalog reads (a few round trips total), return strings
# ---------------------------------------------------------------------------
function Get-RowVal {
    <# Safe DataRow read: $null for DBNull or when the column is not in the result. #>
    param($Row,[string]$Col)
    if ($null -eq $Row) { return $null }
    if (-not $Row.Table.Columns.Contains($Col)) { return $null }
    $v = $Row[$Col]
    if ($v -is [System.DBNull]) { return $null }
    return $v
}

function Invoke-CatalogQuery {
    param([string]$ServerInstance,[string]$DatabaseName,[string]$AccessToken,[string]$Query)
    return @(Invoke-Sqlcmd -ServerInstance $ServerInstance -Database $DatabaseName `
                -AccessToken $AccessToken -Query $Query -MaxCharLength 2147483647 `
                -QueryTimeout 600 -ErrorAction Stop)
}

function Group-RowsByTable {
    <# Hashtable 'schema.table' -> List of rows, preserving query order. #>
    param($Rows,[string]$TableCol = 'TableName')
    $h = New-OrdinalMap
    foreach ($r in $Rows) {
        $k = Get-ObjectKey $r.SchemaName $r[$TableCol]
        if (-not $h.ContainsKey($k)) { $h[$k] = [System.Collections.Generic.List[object]]::new() }
        $h[$k].Add($r)
    }
    return $h
}

function Format-ModuleScript {
    <# Adds SET ... OFF batches when a module was created with those options off. $null stays $null. #>
    param($Row)
    $def = [string](Get-RowVal $Row 'Def')
    if (-not $def) { return $null }
    $pre = @(); $post = @()
    foreach ($o in @(@('AnsiNulls','ANSI_NULLS'), @('QuotedId','QUOTED_IDENTIFIER'))) {
        $v = Get-RowVal $Row $o[0]
        if ($null -ne $v -and -not [bool]$v) {
            $pre  += "SET $($o[1]) OFF;"
            $post += "SET $($o[1]) ON;"
        }
    }
    if ($pre.Count -eq 0) { return $def }
    return (@($pre) + 'GO' + $def + 'GO' + @($post)) -join "`r`n"
}

function Get-AllModuleDefinitions {
    <# Map (Get-ObjectKey) -> script ($null when encrypted). One query for all views/procs/functions. #>
    param([string]$ServerInstance,[string]$DatabaseName,[string]$AccessToken)
    $q = @"
SELECT s.name AS SchemaName, o.name AS ObjectName, m.definition AS Def,
       m.uses_ansi_nulls AS AnsiNulls, m.uses_quoted_identifier AS QuotedId
FROM sys.sql_modules m
INNER JOIN sys.objects o ON o.object_id = m.object_id
INNER JOIN sys.schemas s ON s.schema_id = o.schema_id
WHERE o.is_ms_shipped = 0;
"@
    $map = New-OrdinalMap
    foreach ($r in (Invoke-CatalogQuery $ServerInstance $DatabaseName $AccessToken $q)) {
        $map[(Get-ObjectKey $r.SchemaName $r.ObjectName)] = Format-ModuleScript $r
    }
    return $map
}

function Get-AllTriggerScripts {
    <# Map (parent table or view) -> list of trigger scripts, each to be run as its own batch. #>
    param([string]$ServerInstance,[string]$DatabaseName,[string]$AccessToken)
    $q = @"
SELECT s.name AS SchemaName, o.name AS ObjectName, tr.name AS TriggerName,
       tr.is_disabled AS IsDisabled, m.definition AS Def,
       m.uses_ansi_nulls AS AnsiNulls, m.uses_quoted_identifier AS QuotedId
FROM sys.triggers tr
INNER JOIN sys.objects o ON o.object_id = tr.parent_id
INNER JOIN sys.schemas s ON s.schema_id = o.schema_id
LEFT JOIN sys.sql_modules m ON m.object_id = tr.object_id
WHERE tr.parent_class = 1 AND tr.is_ms_shipped = 0 AND o.is_ms_shipped = 0
ORDER BY s.name, o.name, tr.name;
"@
    $map = New-OrdinalMap
    foreach ($r in (Invoke-CatalogQuery $ServerInstance $DatabaseName $AccessToken $q)) {
        $key = Get-ObjectKey $r.SchemaName $r.ObjectName
        if (-not $map.ContainsKey($key)) { $map[$key] = [System.Collections.Generic.List[string]]::new() }
        $script = Format-ModuleScript $r
        $tn = Get-QualifiedName ([string]$r.SchemaName) ([string]$r.TriggerName)
        if (-not $script) {
            $script = "-- Trigger $($tn -replace '[\r\n]+', ' ') has no readable definition (encrypted or CLR) and was not scripted."
        }
        elseif ([bool](Get-RowVal $r 'IsDisabled')) {
            $script += "`r`nGO`r`nDISABLE TRIGGER $tn ON $(Get-QualifiedName ([string]$r.SchemaName) ([string]$r.ObjectName));"
        }
        $map[$key].Add($script)
    }
    return $map
}

function Get-ColumnTypeText {
    param($Col)
    $t = [string](Get-RowVal $Col 'DataType')
    if ([bool](Get-RowVal $Col 'IsUserDefined')) {
        return (Get-QualifiedName ([string](Get-RowVal $Col 'TypeSchema')) $t)
    }
    $len   = [int](Get-RowVal $Col 'MaxLen')
    $prec  = [int](Get-RowVal $Col 'Prec')
    $scale = [int](Get-RowVal $Col 'Scale')
    if ($t -in @('varchar','char','varbinary','binary')) {
        if ($len -eq -1) { return "$t(MAX)" }
        return "$t($len)"
    }
    if ($t -in @('nvarchar','nchar')) {
        if ($len -eq -1) { return "$t(MAX)" }
        return "$t($([int]($len / 2)))"
    }
    if ($t -in @('decimal','numeric'))                 { return "$t($prec,$scale)" }
    if ($t -in @('datetime2','time','datetimeoffset')) { return "$t($scale)" }
    return $t
}

function Get-ColumnDefText {
    param($Col,[bool]$External)
    $name = '[{0}]' -f (Escape-BracketName ([string]$Col.ColName))
    if (-not $External -and [bool](Get-RowVal $Col 'IsComputed')) {
        $expr = [string](Get-RowVal $Col 'ComputedDef')
        if (-not $expr) { throw "Computed column $name has no readable definition (VIEW DEFINITION permission is needed)." }
        $d = "$name AS $expr"
        if ([bool](Get-RowVal $Col 'IsPersisted')) {
            $d += ' PERSISTED'
            if (-not [bool](Get-RowVal $Col 'IsNullable')) { $d += ' NOT NULL' }
        }
        return $d
    }
    $d = "$name $(Get-ColumnTypeText $Col)"
    $coll = [string](Get-RowVal $Col 'CollationName')
    # COLLATE is not allowed on alias (user-defined) types; they carry their own.
    if ($coll -and $coll -ne [string](Get-RowVal $Col 'DbCollation') -and -not [bool](Get-RowVal $Col 'IsUserDefined')) { $d += " COLLATE $coll" }
    if ([bool](Get-RowVal $Col 'IsSparse')) { $d += ' SPARSE' }
    $mask = [string](Get-RowVal $Col 'MaskFunction')
    if (-not $External -and $mask) { $d += " MASKED WITH (FUNCTION = '$($mask.Replace("'","''"))')" }
    if (-not $External -and [bool](Get-RowVal $Col 'IsIdent')) {
        $d += " IDENTITY($(Get-RowVal $Col 'IdentSeed'),$(Get-RowVal $Col 'IdentIncr'))"
    }
    if ([bool](Get-RowVal $Col 'IsRowGuid')) { $d += ' ROWGUIDCOL' }
    $gen = [int](Get-RowVal $Col 'GenAlways')
    if (-not $External -and ($gen -eq 1 -or $gen -eq 2)) {
        $d += if ($gen -eq 1) { ' GENERATED ALWAYS AS ROW START' } else { ' GENERATED ALWAYS AS ROW END' }
        if ([bool](Get-RowVal $Col 'IsHidden')) { $d += ' HIDDEN' }
    }
    $d += if ([bool](Get-RowVal $Col 'IsNullable')) { ' NULL' } else { ' NOT NULL' }
    $dfName = [string](Get-RowVal $Col 'DefaultName')
    if (-not $External -and $dfName) {
        $dfDef = [string](Get-RowVal $Col 'DefaultDef')
        if (-not $dfDef) { throw "Default on column $name has no readable definition (VIEW DEFINITION permission is needed)." }
        $d += " CONSTRAINT [$(Escape-BracketName $dfName)] DEFAULT $dfDef"
    }
    return $d
}

function Get-IndexStatements {
    <# Returns @{ PK=List; UQ=List; IDX=List } of statements for one table. #>
    param([string]$QualifiedName,$Rows)
    $out = @{ PK=[System.Collections.Generic.List[string]]::new()
              UQ=[System.Collections.Generic.List[string]]::new()
              IDX=[System.Collections.Generic.List[string]]::new() }
    if ($null -eq $Rows) { return $out }

    $byIdx = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
    foreach ($r in $Rows) {
        $n = [string]$r.IndexName
        if (-not $byIdx.Contains($n)) { $byIdx[$n] = [System.Collections.Generic.List[object]]::new() }
        $byIdx[$n].Add($r)
    }
    foreach ($n in $byIdx.Keys) {
        $ir    = $byIdx[$n]
        $f     = $ir[0]
        $type  = [string]$f.TypeDesc
        $nameQ = "[$(Escape-BracketName $n)]"
        $keys  = @($ir | Where-Object { (Get-RowVal $_ 'ColName') -and -not [bool](Get-RowVal $_ 'IsIncluded') -and [int](Get-RowVal $_ 'KeyOrdinal') -gt 0 } |
                    Sort-Object { [int](Get-RowVal $_ 'KeyOrdinal') } |
                    ForEach-Object { "[$(Escape-BracketName ([string]$_.ColName))] $(if ([bool](Get-RowVal $_ 'IsDesc')) { 'DESC' } else { 'ASC' })" })
        $incl  = @($ir | Where-Object { (Get-RowVal $_ 'ColName') -and [bool](Get-RowVal $_ 'IsIncluded') } |
                    Sort-Object { [int](Get-RowVal $_ 'IndexColumnId') } |
                    ForEach-Object { "[$(Escape-BracketName ([string]$_.ColName))]" })
        $clus  = if ($type -eq 'CLUSTERED') { 'CLUSTERED' } else { 'NONCLUSTERED' }
        $filt  = [string](Get-RowVal $f 'FilterDef')
        $where = if ($filt) { " WHERE $filt" } else { '' }
        $dup   = if ([bool](Get-RowVal $f 'IgnoreDupKey')) { ' WITH (IGNORE_DUP_KEY = ON)' } else { '' }
        $disable = if ([bool](Get-RowVal $f 'IsDisabled')) { "`r`nALTER INDEX $nameQ ON $QualifiedName DISABLE;" } else { '' }

        if ([bool](Get-RowVal $f 'IsPK')) {
            $out.PK.Add("ALTER TABLE $QualifiedName ADD CONSTRAINT $nameQ PRIMARY KEY $clus ($($keys -join ', '))$dup;$disable")
        } elseif ([bool](Get-RowVal $f 'IsUQ')) {
            $out.UQ.Add("ALTER TABLE $QualifiedName ADD CONSTRAINT $nameQ UNIQUE $clus ($($keys -join ', '))$dup;$disable")
        } elseif ($type -eq 'CLUSTERED COLUMNSTORE') {
            $out.IDX.Add("CREATE CLUSTERED COLUMNSTORE INDEX $nameQ ON $QualifiedName;$disable")
        } elseif ($type -eq 'NONCLUSTERED COLUMNSTORE') {
            $csCols = @($ir | Where-Object { Get-RowVal $_ 'ColName' } |
                        Sort-Object { [int](Get-RowVal $_ 'IndexColumnId') } |
                        ForEach-Object { "[$(Escape-BracketName ([string]$_.ColName))]" })
            $out.IDX.Add("CREATE NONCLUSTERED COLUMNSTORE INDEX $nameQ ON $QualifiedName ($($csCols -join ', '))$where;$disable")
        } elseif ($type -in @('CLUSTERED','NONCLUSTERED')) {
            $uq = if ([bool](Get-RowVal $f 'IsUnique')) { 'UNIQUE ' } else { '' }
            $s  = "CREATE $uq$type INDEX $nameQ ON $QualifiedName ($($keys -join ', '))"
            if ($incl.Count -gt 0) { $s += " INCLUDE ($($incl -join ', '))" }
            $out.IDX.Add("$s$where$dup;$disable")
        } else {
            $out.IDX.Add("-- Index $($nameQ -replace '[\r\n]+', ' ') of type $type is not scripted by this tool.")
        }
    }
    return $out
}

function Get-AllTableDdl {
    <#
    Map (Get-ObjectKey) -> table script: columns (types, collation, identity, computed,
    defaults, masking, period), PK, unique constraints, indexes, check constraints.
    Statements that must run after every table exists (foreign keys, system versioning)
    are put in $Deferred; tables that cannot be scripted are explained in $Errors.
    External tables are scripted as CREATE EXTERNAL TABLE ... WITH (...).
    $Keys limits which tables are built (all catalog reads are still one query each).
    #>
    param([string]$ServerInstance,[string]$DatabaseName,[string]$AccessToken,[string[]]$Keys,
          [hashtable]$Deferred,[hashtable]$Errors)

    $qCols = @"
SELECT s.name AS SchemaName, t.name AS TableName, t.is_external AS IsExternal,
       c.column_id AS ColId, c.name AS ColName,
       ty.name AS DataType, ty.is_user_defined AS IsUserDefined, tys.name AS TypeSchema,
       c.max_length AS MaxLen, c.precision AS Prec, c.scale AS Scale,
       c.is_nullable AS IsNullable, c.is_identity AS IsIdent,
       CAST(ic.seed_value AS nvarchar(100)) AS IdentSeed,
       CAST(ic.increment_value AS nvarchar(100)) AS IdentIncr,
       c.collation_name AS CollationName,
       CAST(DATABASEPROPERTYEX(DB_NAME(), 'Collation') AS nvarchar(128)) AS DbCollation,
       c.is_computed AS IsComputed, cc.definition AS ComputedDef, cc.is_persisted AS IsPersisted,
       dc.name AS DefaultName, dc.definition AS DefaultDef,
       c.is_sparse AS IsSparse, c.is_rowguidcol AS IsRowGuid,
       mc.masking_function AS MaskFunction, c.encryption_type AS EncType,
       c.generated_always_type AS GenAlways, c.is_hidden AS IsHidden,
       t.temporal_type AS TemporalType, hs.name AS HistSchema, ht.name AS HistName
FROM sys.tables t
INNER JOIN sys.schemas s ON s.schema_id = t.schema_id
INNER JOIN sys.columns c ON c.object_id = t.object_id
INNER JOIN sys.types ty ON ty.user_type_id = c.user_type_id
INNER JOIN sys.schemas tys ON tys.schema_id = ty.schema_id
LEFT JOIN sys.masked_columns mc ON mc.object_id = c.object_id AND mc.column_id = c.column_id AND mc.is_masked = 1
LEFT JOIN sys.tables ht ON ht.object_id = t.history_table_id
LEFT JOIN sys.schemas hs ON hs.schema_id = ht.schema_id
LEFT JOIN sys.identity_columns ic ON ic.object_id = c.object_id AND ic.column_id = c.column_id
LEFT JOIN sys.computed_columns cc ON cc.object_id = c.object_id AND cc.column_id = c.column_id
LEFT JOIN sys.default_constraints dc ON dc.parent_object_id = c.object_id AND dc.parent_column_id = c.column_id
WHERE t.is_ms_shipped = 0
ORDER BY s.name, t.name, c.column_id;
"@
    $qIdx = @"
SELECT s.name AS SchemaName, t.name AS TableName,
       i.index_id AS IndexId, i.name AS IndexName, i.type_desc AS TypeDesc,
       i.is_primary_key AS IsPK, i.is_unique_constraint AS IsUQ, i.is_unique AS IsUnique,
       i.filter_definition AS FilterDef, i.ignore_dup_key AS IgnoreDupKey, i.is_disabled AS IsDisabled,
       ic.key_ordinal AS KeyOrdinal, ic.index_column_id AS IndexColumnId,
       ic.is_descending_key AS IsDesc, ic.is_included_column AS IsIncluded,
       c.name AS ColName
FROM sys.indexes i
INNER JOIN sys.tables t ON t.object_id = i.object_id
INNER JOIN sys.schemas s ON s.schema_id = t.schema_id
LEFT JOIN sys.index_columns ic ON ic.object_id = i.object_id AND ic.index_id = i.index_id
LEFT JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
WHERE t.is_ms_shipped = 0 AND i.type > 0 AND i.is_hypothetical = 0
ORDER BY s.name, t.name, i.name, ic.key_ordinal, ic.index_column_id;
"@
    $qFk = @"
SELECT s.name AS SchemaName, t.name AS TableName, fk.name AS FkName,
       fkc.constraint_column_id AS ColOrder, pc.name AS ParentCol,
       rs.name AS RefSchema, rt.name AS RefTable, rc.name AS RefCol,
       fk.delete_referential_action_desc AS OnDelete, fk.update_referential_action_desc AS OnUpdate,
       fk.is_disabled AS IsDisabled
FROM sys.foreign_keys fk
INNER JOIN sys.tables t ON t.object_id = fk.parent_object_id
INNER JOIN sys.schemas s ON s.schema_id = t.schema_id
INNER JOIN sys.foreign_key_columns fkc ON fkc.constraint_object_id = fk.object_id
INNER JOIN sys.columns pc ON pc.object_id = fkc.parent_object_id AND pc.column_id = fkc.parent_column_id
INNER JOIN sys.objects rt ON rt.object_id = fk.referenced_object_id
INNER JOIN sys.schemas rs ON rs.schema_id = rt.schema_id
INNER JOIN sys.columns rc ON rc.object_id = fkc.referenced_object_id AND rc.column_id = fkc.referenced_column_id
WHERE t.is_ms_shipped = 0
ORDER BY s.name, t.name, fk.name, fkc.constraint_column_id;
"@
    $qChk = @"
SELECT s.name AS SchemaName, t.name AS TableName, cc.name AS ChkName,
       cc.definition AS ChkDef, cc.is_disabled AS IsDisabled
FROM sys.check_constraints cc
INNER JOIN sys.tables t ON t.object_id = cc.parent_object_id
INNER JOIN sys.schemas s ON s.schema_id = t.schema_id
WHERE t.is_ms_shipped = 0
ORDER BY s.name, t.name, cc.name;
"@
    $qExt = @"
SELECT s.name AS SchemaName, ds.name AS DataSourceName, ff.name AS FileFormatName, et.*
FROM sys.external_tables et
INNER JOIN sys.schemas s ON s.schema_id = et.schema_id
LEFT JOIN sys.external_data_sources ds ON ds.data_source_id = et.data_source_id
LEFT JOIN sys.external_file_formats ff ON ff.file_format_id = et.file_format_id;
"@
    $qExtNoFf = @"
SELECT s.name AS SchemaName, ds.name AS DataSourceName, et.*
FROM sys.external_tables et
INNER JOIN sys.schemas s ON s.schema_id = et.schema_id
LEFT JOIN sys.external_data_sources ds ON ds.data_source_id = et.data_source_id;
"@

    $colsBy = Group-RowsByTable (Invoke-CatalogQuery $ServerInstance $DatabaseName $AccessToken $qCols)
    $idxBy  = Group-RowsByTable (Invoke-CatalogQuery $ServerInstance $DatabaseName $AccessToken $qIdx)
    $fkBy   = Group-RowsByTable (Invoke-CatalogQuery $ServerInstance $DatabaseName $AccessToken $qFk)
    $chkBy  = Group-RowsByTable (Invoke-CatalogQuery $ServerInstance $DatabaseName $AccessToken $qChk)
    $extBy  = New-OrdinalMap
    $hasExternal = $false
    foreach ($k in $colsBy.Keys) { if ([bool](Get-RowVal $colsBy[$k][0] 'IsExternal')) { $hasExternal = $true; break } }
    if ($hasExternal) {
        $extRows = $null
        try { $extRows = Invoke-CatalogQuery $ServerInstance $DatabaseName $AccessToken $qExt }
        catch {
            try { $extRows = Invoke-CatalogQuery $ServerInstance $DatabaseName $AccessToken $qExtNoFf }
            catch { Write-Log "External table metadata not readable - scripting them as CREATE TABLE. $($_.Exception.Message)" 'WARN' }
        }
        if ($extRows) {
            foreach ($r in $extRows) { $extBy[(Get-ObjectKey $r.SchemaName $r['name'])] = $r }
        }
    }

    $map = New-OrdinalMap
    foreach ($key in $Keys) {
        if (-not $colsBy.ContainsKey($key)) { continue }
        try {
        $cols  = $colsBy[$key]
        $first = $cols[0]
        $qn    = Get-QualifiedName ([string]$first.SchemaName) ([string]$first.TableName)
        $ext   = if ([bool](Get-RowVal $first 'IsExternal') -and $extBy.ContainsKey($key)) { $extBy[$key] } else { $null }
        $isExt = $null -ne $ext

        $lines = [System.Collections.Generic.List[string]]::new()
        if (-not $isExt -and [bool](Get-RowVal $first 'IsExternal')) {
            $lines.Add('-- WARNING: this is an external table, but its external metadata could not be read.')
        }
        foreach ($c in $cols) {
            if ($null -ne (Get-RowVal $c 'EncType')) {
                $lines.Add("-- WARNING: column [$((Escape-BracketName ([string]$c.ColName)) -replace '[\r\n]+', ' ')] is Always Encrypted; the ENCRYPTED WITH clause is not scripted.")
            }
        }
        $lines.Add($(if ($isExt) { "CREATE EXTERNAL TABLE $qn (" } else { "CREATE TABLE $qn (" }))
        for ($i = 0; $i -lt $cols.Count; $i++) {
            $sep = if ($i -lt ($cols.Count - 1)) { ',' } else { '' }
            $lines.Add("    $(Get-ColumnDefText -Col $cols[$i] -External $isExt)$sep")
        }

        if (-not $isExt) {
            $start = @($cols | Where-Object { [int](Get-RowVal $_ 'GenAlways') -eq 1 })
            $end   = @($cols | Where-Object { [int](Get-RowVal $_ 'GenAlways') -eq 2 })
            if ($start.Count -eq 1 -and $end.Count -eq 1) {
                $lines[$lines.Count - 1] += ','
                $lines.Add("    PERIOD FOR SYSTEM_TIME ([$(Escape-BracketName ([string]$start[0].ColName))], [$(Escape-BracketName ([string]$end[0].ColName))])")
            }
        }

        $opts = [System.Collections.Generic.List[string]]::new()
        if ($isExt) {
            $v = [string](Get-RowVal $ext 'DataSourceName');     if ($v) { $opts.Add("DATA_SOURCE = [$(Escape-BracketName $v)]") }
            $v = [string](Get-RowVal $ext 'remote_schema_name'); if ($v) { $opts.Add("SCHEMA_NAME = N'$($v.Replace("'","''"))'") }
            $v = [string](Get-RowVal $ext 'remote_object_name'); if ($v) { $opts.Add("OBJECT_NAME = N'$($v.Replace("'","''"))'") }
            $v = [string](Get-RowVal $ext 'location');           if ($v) { $opts.Add("LOCATION = N'$($v.Replace("'","''"))'") }
            $v = [string](Get-RowVal $ext 'FileFormatName');     if ($v) { $opts.Add("FILE_FORMAT = [$(Escape-BracketName $v)]") }
            $dist = [string](Get-RowVal $ext 'distribution_desc')
            if ($dist -eq 'SHARDED') {
                $shId  = Get-RowVal $ext 'sharding_col_id'
                $shCol = @($cols | Where-Object { [int]$_.ColId -eq [int]$shId } | ForEach-Object { [string]$_.ColName }) | Select-Object -First 1
                if ($shCol) { $opts.Add("DISTRIBUTION = SHARDED([$(Escape-BracketName $shCol)])") }
            } elseif ($dist -in @('REPLICATED','ROUND_ROBIN')) {
                $opts.Add("DISTRIBUTION = $dist")
            }
        }
        if ($opts.Count -gt 0) {
            $lines.Add(')')
            $lines.Add('WITH (')
            $lines.Add('    ' + ($opts -join ",`r`n    "))
            $lines.Add(');')
        } else {
            $lines.Add(');')
        }

        $stmts = [System.Collections.Generic.List[string]]::new()
        $later = [System.Collections.Generic.List[string]]::new()
        if (-not $isExt) {
            $ix = Get-IndexStatements -QualifiedName $qn -Rows $idxBy[$key]
            foreach ($s in $ix.PK) { $stmts.Add($s) }
            foreach ($s in $ix.UQ) { $stmts.Add($s) }
            # Indexes before foreign keys: a key may reference a unique index.
            foreach ($s in $ix.IDX) { $stmts.Add($s) }

            if ($chkBy.ContainsKey($key)) {
                foreach ($c in $chkBy[$key]) {
                    $cn = "[$(Escape-BracketName ([string]$c.ChkName))]"
                    $chkDef = [string](Get-RowVal $c 'ChkDef')
                    if (-not $chkDef) { throw "Check constraint $cn has no readable definition (VIEW DEFINITION permission is needed)." }
                    $s  = "ALTER TABLE $qn ADD CONSTRAINT $cn CHECK $chkDef;"
                    if ([bool](Get-RowVal $c 'IsDisabled')) { $s += "`r`nALTER TABLE $qn NOCHECK CONSTRAINT $cn;" }
                    $stmts.Add($s)
                }
            }

            if ($fkBy.ContainsKey($key)) {
                $byFk = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
                foreach ($r in $fkBy[$key]) {
                    $n = [string]$r.FkName
                    if (-not $byFk.Contains($n)) { $byFk[$n] = [System.Collections.Generic.List[object]]::new() }
                    $byFk[$n].Add($r)
                }
                foreach ($n in $byFk.Keys) {
                    $fr    = $byFk[$n]
                    $f     = $fr[0]
                    $fn    = "[$(Escape-BracketName $n)]"
                    $pCols = ($fr | ForEach-Object { "[$(Escape-BracketName ([string]$_.ParentCol))]" }) -join ', '
                    $rCols = ($fr | ForEach-Object { "[$(Escape-BracketName ([string]$_.RefCol))]" }) -join ', '
                    $rq    = Get-QualifiedName ([string]$f.RefSchema) ([string]$f.RefTable)
                    $s     = "ALTER TABLE $qn ADD CONSTRAINT $fn FOREIGN KEY ($pCols) REFERENCES $rq ($rCols)"
                    $od = [string](Get-RowVal $f 'OnDelete'); if ($od -and $od -ne 'NO_ACTION') { $s += " ON DELETE $($od.Replace('_',' '))" }
                    $ou = [string](Get-RowVal $f 'OnUpdate'); if ($ou -and $ou -ne 'NO_ACTION') { $s += " ON UPDATE $($ou.Replace('_',' '))" }
                    $s += ';'
                    if ([bool](Get-RowVal $f 'IsDisabled')) { $s += "`r`nALTER TABLE $qn NOCHECK CONSTRAINT $fn;" }
                    $later.Add($s)
                }
            }

            $histName = [string](Get-RowVal $first 'HistName')
            if ([int](Get-RowVal $first 'TemporalType') -eq 2 -and $histName) {
                $hist = Get-QualifiedName ([string](Get-RowVal $first 'HistSchema')) $histName
                $later.Add("ALTER TABLE $qn SET (SYSTEM_VERSIONING = ON (HISTORY_TABLE = $hist));")
            }
        }

        foreach ($s in $stmts) { $lines.Add('GO'); $lines.Add($s) }
        $map[$key] = $lines -join "`r`n"
        if ($null -ne $Deferred) { $Deferred[$key] = $later }
        }
        catch {
            if ($null -ne $Errors) { $Errors[$key] = $_.Exception.Message }
        }
    }
    return $map
}

function Write-CombinedScript {
    <# Combines the objects exported in this run. $Deferred batches go after all objects. #>
    param(
        [string]$FolderPath,
        [string]$CombinedFileName,
        [string]$HeaderTitle,
        [string]$DatabaseName,
        [object[]]$Entries,
        [string[]]$Deferred
    )

    if (@($Entries).Count -eq 0) { return }

    $content = New-Object System.Collections.Generic.List[string]
    $content.Add("-- $HeaderTitle")
    $content.Add("-- Database: $($DatabaseName -replace '[\r\n]+', ' ')")
    $content.Add("-- Generated: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')")
    $content.Add("-- Total Objects: $(@($Entries).Count)")
    $content.Add("")

    foreach ($entry in @($Entries | Sort-Object Name)) {
        $content.Add("-- ============================================")
        $content.Add("-- Source: $($entry.Name)")
        $content.Add("-- ============================================")
        $content.Add("GO")   # keeps this comment out of the stored view, procedure or function
        $content.Add($entry.Body)
        $content.Add("GO")
        $content.Add("")
    }

    $extra = @($Deferred | Where-Object { $_ })
    if ($extra.Count -gt 0) {
        $content.Add("-- ============================================")
        $content.Add("-- Foreign keys, system versioning and triggers")
        $content.Add("-- ============================================")
        $content.Add("GO")
        foreach ($s in $extra) {
            $content.Add($s)
            $content.Add("GO")
        }
    }

    Set-Content -LiteralPath (Join-Path $FolderPath $CombinedFileName) -Value ($content -join "`r`n") -Encoding UTF8
}

function Export-SelectedObjects {
    <#
    Batched export: 1 SQL query for every view/proc/function definition and a few
    catalog queries for all table DDL, then the files are written from memory.
    #>
    $selectedObjects = @(Get-SelectedObjects)

    if (-not $script:State.Server) {
        Show-InfoDialog "Select a server first."
        return
    }

    if (-not $script:State.Database) {
        Show-InfoDialog "Select a database first."
        return
    }

    if ([string]::IsNullOrWhiteSpace($script:State.OutputPath)) {
        Show-InfoDialog "Choose an output folder first."
        return
    }

    if ($selectedObjects.Count -eq 0) {
        Show-InfoDialog "Select at least one object to export."
        return
    }

    Set-Busy $true
    $script:State.ExportInProgress = $true
    $script:State.CancelRequested  = $false
    $cancelled = $false
    try {
        Set-ControlStates -Subscription $true -Server $true -Database $true -Output $true -Objects $true -Export $true

        Write-Log "Starting export for $($selectedObjects.Count) selected object(s)..." 'INFO'
        Reset-ExportProgress
        Set-ExportProgress -Current 0 -Total $selectedObjects.Count -Status "Preparing export"

        $folders = Initialize-ExportFolders -BasePath $script:State.OutputPath
        $token   = Get-SqlAccessToken
        $srvName = $script:State.Server.FullyQualifiedDN
        $dbName  = $script:State.Database.DatabaseName
        $sw      = [System.Diagnostics.Stopwatch]::StartNew()

        $tableKeys  = @($selectedObjects | Where-Object { $_.ObjectType -eq 'Tables' } |
                        ForEach-Object { Get-ObjectKey $_.SchemaName $_.ObjectName })
        $moduleCnt  = @($selectedObjects | Where-Object { $_.ObjectType -ne 'Tables' }).Count
        $moduleDefs  = New-OrdinalMap
        $tableDdls   = New-OrdinalMap
        $tableLater  = New-OrdinalMap
        $tableErrors = New-OrdinalMap
        $triggers    = New-OrdinalMap

        if ($moduleCnt -gt 0) {
            Set-ExportProgress -Current 0 -Total $selectedObjects.Count -Status "Reading $moduleCnt view/proc/function definition(s) (one query)"
            $moduleDefs = Get-AllModuleDefinitions -ServerInstance $srvName -DatabaseName $dbName -AccessToken $token
        }
        if ($script:State.CancelRequested) { $cancelled = $true }

        if (-not $cancelled -and $tableKeys.Count -gt 0) {
            Set-ExportProgress -Current 0 -Total $selectedObjects.Count -Status "Scripting $($tableKeys.Count) table(s) (batched catalog reads)"
            $tableDdls = Get-AllTableDdl -ServerInstance $srvName -DatabaseName $dbName -AccessToken $token -Keys $tableKeys -Deferred $tableLater -Errors $tableErrors
        }
        if ($script:State.CancelRequested) { $cancelled = $true }

        if (-not $cancelled -and @($selectedObjects | Where-Object { $_.ObjectType -in @('Tables','Views') }).Count -gt 0) {
            Set-ExportProgress -Current 0 -Total $selectedObjects.Count -Status "Reading triggers"
            $triggers = Get-AllTriggerScripts -ServerInstance $srvName -DatabaseName $dbName -AccessToken $token
        }
        if ($script:State.CancelRequested) { $cancelled = $true }
        Write-Log "Read DDL for $($selectedObjects.Count) object(s) in $([Math]::Round($sw.Elapsed.TotalSeconds,1))s." 'INFO'

        $folderFor = @{
            'Tables'            = $folders.Tables
            'Views'             = $folders.Views
            'Stored Procedures' = $folders.StoredProcedures
            'Functions'         = $folders.Functions
        }

        $successCount = 0
        $errorCount   = 0
        $processed    = 0
        $entries      = @{}
        $deferred     = @{}
        $usedNames    = @{}
        foreach ($type in $folderFor.Keys) {
            $entries[$type]   = [System.Collections.Generic.List[object]]::new()
            $deferred[$type]  = [System.Collections.Generic.List[string]]::new()
            $usedNames[$type] = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        }

        foreach ($obj in $selectedObjects) {
            if ($cancelled -or $script:State.CancelRequested) { $cancelled = $true; break }
            $key        = Get-ObjectKey $obj.SchemaName $obj.ObjectName
            $label      = "$($obj.SchemaName).$($obj.ObjectName)"
            $statusName = "$($obj.ObjectType): $label"
            if (($processed % 25) -eq 0) {
                Set-ExportProgress -Current $processed -Total $selectedObjects.Count -Status $statusName
            }

            try {
                $outFolder = $folderFor[[string]$obj.ObjectType]
                if (-not $outFolder) { throw "Unsupported object type: $($obj.ObjectType)" }

                $ddl = if ($obj.ObjectType -eq 'Tables') { $tableDdls[$key] } else { $moduleDefs[$key] }
                if ([string]::IsNullOrEmpty($ddl)) {
                    if ($tableErrors.ContainsKey($key)) { throw $tableErrors[$key] }
                    throw "No definition returned for $label (encrypted, CLR, no VIEW DEFINITION permission, or dropped since objects were loaded)."
                }

                $later = @()
                if ($obj.ObjectType -eq 'Tables' -and $tableLater.ContainsKey($key)) { $later += @($tableLater[$key]) }
                if ($obj.ObjectType -in @('Tables','Views') -and $triggers.ContainsKey($key)) { $later += @($triggers[$key]) }
                $fileText = $ddl
                foreach ($s in $later) { $fileText += "`r`nGO`r`n$s" }

                $fileName = Get-UniqueFileName -SchemaName $obj.SchemaName -ObjectName $obj.ObjectName -Used $usedNames[[string]$obj.ObjectType]
                Set-Content -LiteralPath (Join-Path $outFolder $fileName) -Value $fileText -Encoding UTF8

                $entries[[string]$obj.ObjectType].Add([pscustomobject]@{ Name = $fileName; Body = $ddl })
                foreach ($s in $later) { $deferred[[string]$obj.ObjectType].Add($s) }
                $successCount++
                Write-Log "Exported [$($obj.ObjectType)] $label" 'SUCCESS'
            }
            catch {
                $errorCount++
                Write-DebugError -ErrorRecord $_ -Context "Export.$($obj.ObjectType).$label"
                Write-Log "Failed [$($obj.ObjectType)] ${label}: $($_.Exception.Message)" 'ERROR'
            }

            $processed++
        }
        Set-ExportProgress -Current $processed -Total $selectedObjects.Count -Status "Building combined scripts"

        Write-CombinedScript -FolderPath $folders.Tables           -CombinedFileName "_ALL_SELECTED_TABLES.sql"            -HeaderTitle "Combined DDL Script for Selected Tables"            -DatabaseName $dbName -Entries $entries['Tables'] -Deferred $deferred['Tables']
        Write-CombinedScript -FolderPath $folders.Views            -CombinedFileName "_ALL_SELECTED_VIEWS.sql"             -HeaderTitle "Combined DDL Script for Selected Views"             -DatabaseName $dbName -Entries $entries['Views'] -Deferred $deferred['Views']
        Write-CombinedScript -FolderPath $folders.StoredProcedures -CombinedFileName "_ALL_SELECTED_STORED_PROCEDURES.sql" -HeaderTitle "Combined DDL Script for Selected Stored Procedures" -DatabaseName $dbName -Entries $entries['Stored Procedures'] -Deferred $deferred['Stored Procedures']
        Write-CombinedScript -FolderPath $folders.Functions        -CombinedFileName "_ALL_SELECTED_FUNCTIONS.sql"         -HeaderTitle "Combined DDL Script for Selected Functions"         -DatabaseName $dbName -Entries $entries['Functions'] -Deferred $deferred['Functions']

        $secs = [Math]::Round($sw.Elapsed.TotalSeconds,1)
        $doneLabel = if ($cancelled) { "CANCELLED after $processed of $($selectedObjects.Count)" } else { "Completed in ${secs}s" }
        Set-ExportProgress -Current $processed -Total $selectedObjects.Count -Status $doneLabel

        $lvl = if ($cancelled) { 'WARN' } else { 'SUCCESS' }
        Write-Log "Export $doneLabel. Success: $successCount. Errors: $errorCount. Output folder: $($script:State.OutputPath)" $lvl
        if (-not $cancelled) { Save-Settings }

        Show-InfoDialog @"
Export $doneLabel.

Database: $dbName
Selected objects: $($selectedObjects.Count)
Successful exports: $successCount
Errors: $errorCount

Output folder:
$($script:State.OutputPath)

Diagnostic folder:
$($script:DiagFolder)
"@
    }
    catch {
        Write-DebugError -ErrorRecord $_ -Context 'Export-SelectedObjects'
        Write-Log "Fatal export failure: $($_.Exception.Message)" 'ERROR'
        Show-ErrorDialog @"
Fatal export failure.

Diagnostic folder:
$($script:DiagFolder)

Last error:
$($_.Exception.Message)
"@
    }
    finally {
        $script:State.ExportInProgress = $false
        Set-Busy $false
        if ($script:State.ObjectsLoaded) {
            Set-ControlStates -Subscription $true -Server $true -Database $true -Output $true -Objects $true -Export $true
        }
        else {
            Set-ControlStates -Subscription $true -Server $true -Database $true -Output $true
        }
    }
}

# -----------------------------
# Settings (remember last selections) - JSON next to the script
# -----------------------------
function Get-SettingVal {
    param([string]$Name)
    $s = $script:Settings
    if ($null -eq $s -or -not $s.PSObject.Properties[$Name]) { return $null }
    return $s.$Name
}

function Read-Settings {
    $script:Settings = $null
    if (-not $script:SettingsFile -or -not (Test-Path -LiteralPath $script:SettingsFile)) { return }
    try { $script:Settings = Get-Content -LiteralPath $script:SettingsFile -Raw | ConvertFrom-Json }
    catch { Write-Log "Could not read settings file: $($_.Exception.Message)" 'WARN' }
}

function Save-Settings {
    if (-not $script:SettingsFile) { return }
    try {
        function Pick { param($New,[string]$Name) if (-not [string]::IsNullOrWhiteSpace([string]$New)) { [string]$New } else { Get-SettingVal $Name } }
        $o = [ordered]@{
            Subscription = Pick $(if ($script:State.Subscription) { $script:State.Subscription.Name }) 'Subscription'
            Server       = Pick $(if ($script:State.Server)       { $script:State.Server.ServerName }) 'Server'
            Database     = Pick $(if ($script:State.Database)     { $script:State.Database.DatabaseName }) 'Database'
            OutputPath   = Pick $script:State.ChosenOutputPath 'OutputPath'
            SavedAt      = (Get-Date).ToString('s')
        }
        $json = [pscustomobject]$o | ConvertTo-Json
        Set-Content -LiteralPath $script:SettingsFile -Value $json -Encoding UTF8
        $script:Settings = $json | ConvertFrom-Json
    }
    catch { Write-Log "Could not save settings: $($_.Exception.Message)" 'WARN' }
}

function Restore-SavedSelections {
    <# Re-selects last subscription / server / database / output folder after login, then loads objects. #>
    if ($null -eq $script:Settings) { return }
    $sub = [string](Get-SettingVal 'Subscription'); $srv = [string](Get-SettingVal 'Server')
    $db  = [string](Get-SettingVal 'Database');     $out = [string](Get-SettingVal 'OutputPath')
    try {
        if ($sub) {
            $i = $cmbSubscription.Items.IndexOf($sub)
            if ($i -gt 0) { $cmbSubscription.SelectedIndex = $i }
        }
        if ($srv -and $script:State.Servers) {
            for ($k = 0; $k -lt @($script:State.Servers).Count; $k++) {
                if ($script:State.Servers[$k].ServerName -eq $srv) { $cmbServer.SelectedIndex = $k + 1; break }
            }
        }
        if ($db) {
            $i = $cmbDatabase.Items.IndexOf($db)
            if ($i -gt 0) {
                $cmbDatabase.SelectedIndex = $i
                if ($out -and (Test-Path -LiteralPath $out)) {
                    $script:State.OutputPath = $out
                    $script:State.ChosenOutputPath = $out
                    $txtOutputFolder.Text    = $out
                    Write-Log "Output folder restored: $out" 'INFO'
                }
                if ($script:State.Database -and $script:State.Database.DatabaseName -eq $db) {
                    Set-ControlStates -Subscription $true -Server $true -Database $true -Output $true
                    Load-ObjectsForDatabase
                }
            }
        }
        Write-Log 'Restored last-used selections.' 'INFO'
    }
    catch {
        Write-DebugError -ErrorRecord $_ -Context 'Restore-SavedSelections'
        Write-Log "Could not fully restore last selections: $($_.Exception.Message)" 'WARN'
    }
}

# -----------------------------
# UI helper
# -----------------------------
function New-StepGroup {
    param(
        [string]$Title,
        [int]$Height
    )

    $group = New-Object System.Windows.Forms.GroupBox
    $group.Text = $Title
    $group.Size = New-Object System.Drawing.Size(900, $Height)
    $group.Font = New-Object System.Drawing.Font("Segoe UI Semibold", 10)
    $group.BackColor = [System.Drawing.Color]::White
    return $group
}

function Add-DisabledLook {
    # A flat button keeps its fill when disabled, which leaves dark text on a dark fill.
    param([System.Windows.Forms.Button]$Button)
    $state = @{ Back = $Button.BackColor }
    $apply = {
        if ($Button.Enabled) { $Button.BackColor = $state.Back }
        else { $state.Back = $Button.BackColor; $Button.BackColor = [System.Drawing.Color]::FromArgb(214, 214, 214) }
    }.GetNewClosure()
    $Button.Add_EnabledChanged($apply)
    if (-not $Button.Enabled) { & $apply }
}

# -----------------------------
# Build UI
# -----------------------------
$form = New-Object System.Windows.Forms.Form
$form.Text = "Azure SQL DDL Exporter"
$form.StartPosition = 'CenterScreen'
# Keep the window inside the screen, above the taskbar.
$area = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
$form.Size = New-Object System.Drawing.Size([Math]::Min(1500, $area.Width), [Math]::Min(1060, $area.Height))
$form.MinimumSize = New-Object System.Drawing.Size(1200, 900)
$form.BackColor = [System.Drawing.Color]::FromArgb(245, 245, 245)
$form.Font = New-Object System.Drawing.Font("Segoe UI", 10)

$headerPanel = New-Object System.Windows.Forms.Panel
$headerPanel.Dock = 'Top'
$headerPanel.Height = 66
$headerPanel.BackColor = [System.Drawing.Color]::FromArgb(48, 48, 48)

$lblTitle = New-Object System.Windows.Forms.Label
$lblTitle.Text = "Azure SQL DDL Exporter"
$lblTitle.ForeColor = [System.Drawing.Color]::White
$lblTitle.Font = New-Object System.Drawing.Font("Segoe UI Semibold", 16, [System.Drawing.FontStyle]::Bold)
$lblTitle.AutoSize = $true
$lblTitle.Location = New-Object System.Drawing.Point(18, 8)

$lblSubtitle = New-Object System.Windows.Forms.Label
$lblSubtitle.Text = "Script Azure SQL Database objects to .sql files"
$lblSubtitle.ForeColor = [System.Drawing.Color]::FromArgb(212, 212, 212)
$lblSubtitle.Font = New-Object System.Drawing.Font("Segoe UI", 9)
$lblSubtitle.AutoSize = $true
$lblSubtitle.Location = New-Object System.Drawing.Point(20, 40)

$headerPanel.Controls.AddRange(@($lblTitle, $lblSubtitle))
$form.Controls.Add($headerPanel)

$progressBar = New-Object System.Windows.Forms.ProgressBar
$progressBar.Dock = 'Bottom'
$progressBar.Height = 6
$form.Controls.Add($progressBar)

$mainPanel = New-Object System.Windows.Forms.Panel
$mainPanel.Dock = 'Fill'
$mainPanel.Padding = New-Object System.Windows.Forms.Padding(8)
$form.Controls.Add($mainPanel)
$mainPanel.BringToFront()   # docked last, so it fills what the header and progress bar leave

$split = New-Object System.Windows.Forms.SplitContainer
$split.Dock = 'Fill'
$split.FixedPanel = 'Panel2'
$split.IsSplitterFixed = $false
$split.BackColor = $form.BackColor
$mainPanel.Controls.Add($split)

$leftFlow = New-Object System.Windows.Forms.FlowLayoutPanel
$leftFlow.Dock = 'Fill'
$leftFlow.FlowDirection = 'TopDown'
$leftFlow.WrapContents = $false
$leftFlow.AutoScroll = $true
$leftFlow.Padding = New-Object System.Windows.Forms.Padding(12, 18, 12, 12)
$split.Panel1.Controls.Add($leftFlow)

# Step 1
$grpLogin = New-StepGroup -Title "Step 1 - Login" -Height 130

$btnLogin = New-Object System.Windows.Forms.Button
$btnLogin.Name = 'btnLogin'
$btnLogin.Text = "Sign in to Azure"
$btnLogin.Size = New-Object System.Drawing.Size(165, 38)
$btnLogin.Location = New-Object System.Drawing.Point(18, 40)
$btnLogin.FlatStyle = 'Flat'
$btnLogin.BackColor = [System.Drawing.Color]::FromArgb(82, 82, 82)
$btnLogin.ForeColor = [System.Drawing.Color]::White

$lblAccount = New-Object System.Windows.Forms.Label
$lblAccount.Text = "Not signed in"
$lblAccount.AutoSize = $true
$lblAccount.Location = New-Object System.Drawing.Point(205, 48)
$lblAccount.Font = New-Object System.Drawing.Font("Segoe UI", 10)

$lblDiag = New-Object System.Windows.Forms.Label
$lblDiag.Text = "Diagnostics: $($script:DiagFolder)"
$lblDiag.AutoSize = $true
$lblDiag.Location = New-Object System.Drawing.Point(18, 86)
$lblDiag.Font = New-Object System.Drawing.Font("Segoe UI", 8)

Add-DisabledLook $btnLogin
$grpLogin.Controls.AddRange(@($btnLogin, $lblAccount, $lblDiag))
$leftFlow.Controls.Add($grpLogin)

# Step 2
$grpSubscription = New-StepGroup -Title "Step 2 - Choose subscription" -Height 110

$cmbSubscription = New-Object System.Windows.Forms.ComboBox
$cmbSubscription.Name = 'cmbSubscription'
$cmbSubscription.Location = New-Object System.Drawing.Point(18, 44)
$cmbSubscription.Size = New-Object System.Drawing.Size(850, 30)
$cmbSubscription.DropDownStyle = 'DropDownList'
$cmbSubscription.Enabled = $false

$grpSubscription.Controls.Add($cmbSubscription)
$leftFlow.Controls.Add($grpSubscription)

# Step 3
$grpServer = New-StepGroup -Title "Step 3 - Choose server" -Height 110

$cmbServer = New-Object System.Windows.Forms.ComboBox
$cmbServer.Name = 'cmbServer'
$cmbServer.Location = New-Object System.Drawing.Point(18, 44)
$cmbServer.Size = New-Object System.Drawing.Size(850, 30)
$cmbServer.DropDownStyle = 'DropDownList'
$cmbServer.Enabled = $false

$grpServer.Controls.Add($cmbServer)
$leftFlow.Controls.Add($grpServer)

# Step 4
$grpDatabase = New-StepGroup -Title "Step 4 - Choose database" -Height 110

$cmbDatabase = New-Object System.Windows.Forms.ComboBox
$cmbDatabase.Name = 'cmbDatabase'
$cmbDatabase.Location = New-Object System.Drawing.Point(18, 44)
$cmbDatabase.Size = New-Object System.Drawing.Size(850, 30)
$cmbDatabase.DropDownStyle = 'DropDownList'
$cmbDatabase.Enabled = $false

$grpDatabase.Controls.Add($cmbDatabase)
$leftFlow.Controls.Add($grpDatabase)

# Step 5
$grpOutput = New-StepGroup -Title "Step 5 - Choose output folder" -Height 110

$txtOutputFolder = New-Object System.Windows.Forms.TextBox
$txtOutputFolder.Name = 'txtOutputFolder'
$txtOutputFolder.Location = New-Object System.Drawing.Point(18, 44)
$txtOutputFolder.Size = New-Object System.Drawing.Size(690, 30)
$txtOutputFolder.ReadOnly = $true
$txtOutputFolder.BackColor = [System.Drawing.Color]::White
$txtOutputFolder.Text = $script:DefaultOutputPath

$btnBrowseOutput = New-Object System.Windows.Forms.Button
$btnBrowseOutput.Name = 'btnBrowseOutput'
$btnBrowseOutput.Text = "Browse"
$btnBrowseOutput.Location = New-Object System.Drawing.Point(725, 42)
$btnBrowseOutput.Size = New-Object System.Drawing.Size(145, 34)
$btnBrowseOutput.FlatStyle = 'Flat'
$btnBrowseOutput.Enabled = $false

$grpOutput.Controls.AddRange(@($txtOutputFolder, $btnBrowseOutput))
$leftFlow.Controls.Add($grpOutput)

# Step 6
$grpObjects = New-StepGroup -Title "Step 6 - Choose objects" -Height 500

$lblObjectsHelp = New-Object System.Windows.Forms.Label
$lblObjectsHelp.Text = "Objects are grouped by schema and object type. Click or check a schema or section to select everything underneath it."
$lblObjectsHelp.AutoSize = $true
$lblObjectsHelp.Location = New-Object System.Drawing.Point(18, 30)
$lblObjectsHelp.Font = New-Object System.Drawing.Font("Segoe UI", 9)

$treeObjects = New-Object System.Windows.Forms.TreeView
$treeObjects.Name = 'treeObjects'
$treeObjects.Location = New-Object System.Drawing.Point(18, 58)
$treeObjects.Size = New-Object System.Drawing.Size(850, 345)
$treeObjects.CheckBoxes = $true
$treeObjects.HideSelection = $false
$treeObjects.Font = New-Object System.Drawing.Font("Segoe UI", 10)
$treeObjects.BackColor = [System.Drawing.Color]::White
$treeObjects.BorderStyle = 'FixedSingle'
$treeObjects.Enabled = $false

$btnSelectAll = New-Object System.Windows.Forms.Button
$btnSelectAll.Name = 'btnSelectAll'
$btnSelectAll.Text = "Select All"
$btnSelectAll.Location = New-Object System.Drawing.Point(18, 420)
$btnSelectAll.Size = New-Object System.Drawing.Size(120, 34)
$btnSelectAll.FlatStyle = 'Flat'
$btnSelectAll.Enabled = $false

$btnClearAll = New-Object System.Windows.Forms.Button
$btnClearAll.Name = 'btnClearAll'
$btnClearAll.Text = "Clear All"
$btnClearAll.Location = New-Object System.Drawing.Point(153, 420)
$btnClearAll.Size = New-Object System.Drawing.Size(120, 34)
$btnClearAll.FlatStyle = 'Flat'
$btnClearAll.Enabled = $false

$lblSelectionSummary = New-Object System.Windows.Forms.Label
$lblSelectionSummary.Text = "Selected objects: 0"
$lblSelectionSummary.AutoSize = $true
$lblSelectionSummary.Location = New-Object System.Drawing.Point(300, 427)
$lblSelectionSummary.Font = New-Object System.Drawing.Font("Segoe UI Semibold", 10)

$grpObjects.Controls.AddRange(@(
    $lblObjectsHelp,
    $treeObjects,
    $btnSelectAll,
    $btnClearAll,
    $lblSelectionSummary
))
$leftFlow.Controls.Add($grpObjects)

# Step 7
$grpExport = New-StepGroup -Title "Step 7 - Diagnostics and export" -Height 190

$btnTestConnection = New-Object System.Windows.Forms.Button
$btnTestConnection.Name = 'btnTestConnection'
$btnTestConnection.Text = "Run Connection Diagnostics"
$btnTestConnection.Location = New-Object System.Drawing.Point(18, 30)
$btnTestConnection.Size = New-Object System.Drawing.Size(235, 38)
$btnTestConnection.FlatStyle = 'Flat'
$btnTestConnection.Enabled = $false

$btnExport = New-Object System.Windows.Forms.Button
$btnExport.Name = 'btnExport'
$btnExport.Text = "Export Selected DDL"
$btnExport.Location = New-Object System.Drawing.Point(270, 30)
$btnExport.Size = New-Object System.Drawing.Size(220, 38)
$btnExport.FlatStyle = 'Flat'
$btnExport.BackColor = [System.Drawing.Color]::FromArgb(22, 128, 61)
$btnExport.ForeColor = [System.Drawing.Color]::White
$btnExport.Enabled = $false
Add-DisabledLook $btnExport

$btnClose = New-Object System.Windows.Forms.Button
$btnClose.Name = 'btnClose'
$btnClose.Text = "Close"
$btnClose.Location = New-Object System.Drawing.Point(505, 30)
$btnClose.Size = New-Object System.Drawing.Size(120, 38)
$btnClose.FlatStyle = 'Flat'

$btnCancelExport = New-Object System.Windows.Forms.Button
$btnCancelExport.Name = 'btnCancelExport'
$btnCancelExport.Text = "Cancel"
$btnCancelExport.Location = New-Object System.Drawing.Point(640, 30)
$btnCancelExport.Size = New-Object System.Drawing.Size(110, 38)
$btnCancelExport.FlatStyle = 'Flat'
$btnCancelExport.Enabled = $false

$exportProgressBar = New-Object System.Windows.Forms.ProgressBar
$exportProgressBar.Name = 'exportProgressBar'
$exportProgressBar.Location = New-Object System.Drawing.Point(18, 90)
$exportProgressBar.Size = New-Object System.Drawing.Size(700, 22)
$exportProgressBar.Style = 'Blocks'
$exportProgressBar.Minimum = 0
$exportProgressBar.Maximum = 100
$exportProgressBar.Value = 0

$lblExportPercent = New-Object System.Windows.Forms.Label
$lblExportPercent.Text = "0%"
$lblExportPercent.AutoSize = $true
$lblExportPercent.Location = New-Object System.Drawing.Point(730, 92)
$lblExportPercent.Font = New-Object System.Drawing.Font("Segoe UI Semibold", 10)

$lblExportStatus = New-Object System.Windows.Forms.Label
$lblExportStatus.Text = "Export status: idle"
$lblExportStatus.AutoSize = $true
$lblExportStatus.Location = New-Object System.Drawing.Point(18, 122)
$lblExportStatus.Font = New-Object System.Drawing.Font("Segoe UI", 9)

$lblDiagHint = New-Object System.Windows.Forms.Label
$lblDiagHint.Text = "Connection diagnostics write token expiry, Azure context type and master/target DB test results to the diagnostic folder."
$lblDiagHint.AutoSize = $true
$lblDiagHint.Location = New-Object System.Drawing.Point(18, 147)
$lblDiagHint.Font = New-Object System.Drawing.Font("Segoe UI", 8)

$grpExport.Controls.AddRange(@(
    $btnTestConnection,
    $btnExport,
    $btnClose,
    $btnCancelExport,
    $exportProgressBar,
    $lblExportPercent,
    $lblExportStatus,
    $lblDiagHint
))
$leftFlow.Controls.Add($grpExport)

# Right
$rightPanel = New-Object System.Windows.Forms.Panel
$rightPanel.Dock = 'Fill'
$rightPanel.Padding = New-Object System.Windows.Forms.Padding(12)
$split.Panel2.Controls.Add($rightPanel)

$grpLog = New-Object System.Windows.Forms.GroupBox
$grpLog.Text = "Verbose activity log"
$grpLog.Dock = 'Fill'
$grpLog.Font = New-Object System.Drawing.Font("Segoe UI Semibold", 10)
$grpLog.BackColor = [System.Drawing.Color]::White
$rightPanel.Controls.Add($grpLog)

$script:rtbLog = New-Object System.Windows.Forms.RichTextBox
$script:rtbLog.Dock = 'Fill'
$script:rtbLog.ReadOnly = $true
$script:rtbLog.BackColor = [System.Drawing.Color]::White
$script:rtbLog.BorderStyle = 'None'
$script:rtbLog.Font = New-Object System.Drawing.Font("Consolas", 10)
$script:rtbLog.ForeColor = [System.Drawing.Color]::FromArgb(50, 50, 50)
$grpLog.Controls.Add($script:rtbLog)

# -----------------------------
# Events
# -----------------------------
$btnLogin.Add_Click({
    Set-Busy $true
    try {
        # Run Connect-AzAccount in a background runspace so the WinForms message loop
        # (DoEvents) keeps pumping on the main thread.  This is required for the
        # localhost:8400 OAuth redirect callback to be processed -- if auth blocks the
        # main thread, the local HTTP listener Az starts never gets to handle the reply.
        $script:_syncHash = [hashtable]::Synchronized(@{
            Done    = $false
            Success = $false
            Error   = $null
            Account = $null
        })

        Write-Log "Launching browser login..." 'INFO'

        $script:_runspace = [RunspaceFactory]::CreateRunspace($Host)
        $script:_runspace.Open()
        $script:_ps = [PowerShell]::Create()
        $script:_ps.Runspace = $script:_runspace

        [void]$script:_ps.AddScript({
            param($SyncHash, $TenantId)
            try {
                Import-Module Az.Accounts -ErrorAction Stop

                # Process scope: the saved Az configuration is left as it was.
                try { Update-AzConfig -LoginExperienceV2 Off -Scope Process -ErrorAction SilentlyContinue | Out-Null } catch {}

                $connect = @{ ErrorAction = 'Stop' }
                if ($TenantId) { $connect['TenantId'] = $TenantId }
                Connect-AzAccount @connect | Out-Null
                $ctx = Get-AzContext -ErrorAction Stop

                $SyncHash.Account = $ctx.Account.Id
                $SyncHash.Success = $true
            }
            catch {
                $SyncHash.Error   = $_.Exception.Message
                $SyncHash.Success = $false
            }
            finally {
                $SyncHash.Done = $true
            }
        }).AddArgument($script:_syncHash).AddArgument($script:TenantId)

        $script:_asyncResult = $script:_ps.BeginInvoke()

        # Keep the GUI message loop alive while waiting for auth to complete.
        while (-not $script:_syncHash.Done) {
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 100
        }

        $script:_ps.EndInvoke($script:_asyncResult)
        $script:_ps.Dispose()
        $script:_runspace.Close()
        $script:_runspace.Dispose()

        if (-not $script:_syncHash.Success) {
            throw $script:_syncHash.Error
        }

        $script:tmpCtx = Get-AzContext -ErrorAction Stop

        if (-not $script:tmpCtx) {
            throw "Azure authentication did not return a valid context."
        }

        $script:State.Context = $script:tmpCtx
        $lblAccount.Text = "Signed in as: $($script:tmpCtx.Account.Id)"
        Write-Log "Authenticated as $($script:tmpCtx.Account.Id)" 'SUCCESS'
        Write-ContextDiagnostics

        Reset-AllSelections
        Set-ControlStates -Subscription $true
        Load-Subscriptions
        Restore-SavedSelections
    }
    catch {
        try { $script:State.SuppressEvents = $false } catch {}
        Write-DebugError -ErrorRecord $_ -Context 'btnLogin.Add_Click'
        Write-Log "Login failed: $($_.Exception.Message)" 'ERROR'
        Show-ErrorDialog @"
Login failed.

Diagnostic folder:
$($script:DiagFolder)

Last error:
$($_.Exception.Message)
"@
        Set-ControlStates
    }
    finally {
        Set-Busy $false
    }
})

$cmbSubscription.Add_SelectedIndexChanged({
    if ($script:State.SuppressEvents) { return }

    try {
        $selected = Get-SelectedSubscription
        if (-not $selected) { return }

        $script:State.Subscription = $selected
        Write-Log "Selected subscription: $($selected.Name)" 'INFO'
        Load-ServersForSubscription -Subscription $selected
    }
    catch {
        Write-DebugError -ErrorRecord $_ -Context 'cmbSubscription.SelectedIndexChanged'
        throw
    }
})

$cmbServer.Add_SelectedIndexChanged({
    if ($script:State.SuppressEvents) { return }

    try {
        $selected = Get-SelectedServer
        if (-not $selected) { return }

        $script:State.Server = $selected
        Write-Log "Selected server: $($selected.ServerName)" 'INFO'
        Load-DatabasesForServer -Server $selected
    }
    catch {
        Write-DebugError -ErrorRecord $_ -Context 'cmbServer.SelectedIndexChanged'
        throw
    }
})

$cmbDatabase.Add_SelectedIndexChanged({
    if ($script:State.SuppressEvents) { return }

    try {
        $selected = Get-SelectedDatabase
        if (-not $selected) { return }

        $script:State.Database = $selected
        Reset-AfterDatabase
        Set-ControlStates -Subscription $true -Server $true -Database $true -Output $true
        Write-Log "Selected database: $($selected.DatabaseName)" 'INFO'
        Write-Log "Choose an output folder to continue to object discovery." 'INFO'
    }
    catch {
        Write-DebugError -ErrorRecord $_ -Context 'cmbDatabase.SelectedIndexChanged'
        throw
    }
})

$btnBrowseOutput.Add_Click({
    try {
        $folder = Get-FolderPath
        if (-not $folder) { return }

        $script:State.OutputPath = $folder
        $script:State.ChosenOutputPath = $folder
        $txtOutputFolder.Text = $folder
        Write-Log "Output folder selected: $folder" 'SUCCESS'

        Set-ControlStates -Subscription $true -Server $true -Database $true -Output $true
        Load-ObjectsForDatabase
    }
    catch {
        Write-DebugError -ErrorRecord $_ -Context 'btnBrowseOutput.Add_Click'
        throw
    }
})

$btnTestConnection.Add_Click({
    try {
        $ok = Run-ConnectionDiagnostics -ThrowOnTargetFailure $false
        if ($ok) {
            Show-InfoDialog @"
Connection diagnostics succeeded.

Diagnostic folder:
$($script:DiagFolder)

Files:
- $($script:DiagTokenJson)
- $($script:DiagContextJson)
- $($script:DiagConnJson)
"@
        }
        else {
            Show-ErrorDialog @"
Connection diagnostics found a failure.

Diagnostic folder:
$($script:DiagFolder)

Files:
- $($script:DiagTokenJson)
- $($script:DiagContextJson)
- $($script:DiagConnJson)
- $($script:DiagTxtFile)
"@
        }
    }
    catch {
        Write-DebugError -ErrorRecord $_ -Context 'btnTestConnection.Add_Click'
        throw
    }
})

$treeObjects.Add_AfterCheck({
    param($sender, $e)

    if ($script:State.IsTreeUpdating) { return }

    try {
        $script:State.IsTreeUpdating = $true
        Set-ChildCheckState -Node $e.Node -Checked $e.Node.Checked
        Update-ParentCheckState -Node $e.Node.Parent
        Update-SelectionSummary
    }
    catch {
        Write-DebugError -ErrorRecord $_ -Context 'treeObjects.AfterCheck'
        throw
    }
    finally {
        $script:State.IsTreeUpdating = $false
    }
})

$treeObjects.Add_NodeMouseClick({
    param($sender, $e)

    try {
        if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
        if (-not $e.Node) { return }

        $hit = $sender.HitTest($e.Location)
        if (($hit.Location -band [System.Windows.Forms.TreeViewHitTestLocations]::Label) -or
            ($hit.Location -band [System.Windows.Forms.TreeViewHitTestLocations]::Image)) {
            $e.Node.Checked = -not $e.Node.Checked
        }
    }
    catch {
        Write-DebugError -ErrorRecord $_ -Context 'treeObjects.NodeMouseClick'
        throw
    }
})

$btnSelectAll.Add_Click({
    try {
        $script:State.IsTreeUpdating = $true
        foreach ($node in $treeObjects.Nodes) {
            $node.Checked = $true
            Set-ChildCheckState -Node $node -Checked $true
        }
        Update-SelectionSummary
        Write-Log "All displayed objects selected." 'INFO'
    }
    catch {
        Write-DebugError -ErrorRecord $_ -Context 'btnSelectAll.Add_Click'
        throw
    }
    finally {
        $script:State.IsTreeUpdating = $false
    }
})

$btnClearAll.Add_Click({
    try {
        $script:State.IsTreeUpdating = $true
        foreach ($node in $treeObjects.Nodes) {
            $node.Checked = $false
            Set-ChildCheckState -Node $node -Checked $false
        }
        Update-SelectionSummary
        Write-Log "All selections cleared." 'INFO'
    }
    catch {
        Write-DebugError -ErrorRecord $_ -Context 'btnClearAll.Add_Click'
        throw
    }
    finally {
        $script:State.IsTreeUpdating = $false
    }
})

$btnExport.Add_Click({
    try {
        Export-SelectedObjects
    }
    catch {
        Write-DebugError -ErrorRecord $_ -Context 'btnExport.Add_Click'
        throw
    }
})

$btnCancelExport.Add_Click({
    $script:State.CancelRequested = $true
    $btnCancelExport.Enabled = $false
    Write-Log 'Cancel requested - stopping after the current step (a running SQL query finishes first)...' 'WARN'
})

$btnClose.Add_Click({
    try {
        $form.Close()
    }
    catch {
        Write-DebugError -ErrorRecord $_ -Context 'btnClose.Add_Click'
        throw
    }
})

$form.Add_Shown({
    try {
        Write-Log "Diagnostic folder: $($script:DiagFolder)" 'INFO'
        Write-Log "PowerShell version: $($PSVersionTable.PSVersion)" 'INFO'
        Write-Log "Host: $($Host.Name)" 'INFO'
        Write-Log "OS: $([Environment]::OSVersion.VersionString)" 'INFO'

        $azAccounts = Get-Module Az.Accounts -ListAvailable | Sort-Object Version -Descending | Select-Object -First 1
        $azSql = Get-Module Az.Sql -ListAvailable | Sort-Object Version -Descending | Select-Object -First 1
        $sqlServer = Get-Module SqlServer -ListAvailable | Sort-Object Version -Descending | Select-Object -First 1

        if ($azAccounts) { Write-Log "Az.Accounts module: $($azAccounts.Version)" 'INFO' }
        if ($azSql) { Write-Log "Az.Sql module: $($azSql.Version)" 'INFO' }
        if ($sqlServer) { Write-Log "SqlServer module: $($sqlServer.Version)" 'INFO' }

        $split.Panel1MinSize = 720
        $split.Panel2MinSize = 300

        $totalWidth = $split.ClientSize.Width
        $desiredRightPanelWidth = 430
        $maxLeft = $totalWidth - $split.Panel2MinSize - $split.SplitterWidth
        $desiredLeft = $totalWidth - $desiredRightPanelWidth - $split.SplitterWidth

        if ($maxLeft -lt $split.Panel1MinSize) {
            $split.Panel1MinSize = 500
            $maxLeft = $totalWidth - $split.Panel2MinSize - $split.SplitterWidth
        }

        $split.SplitterDistance = [Math]::Max($split.Panel1MinSize, [Math]::Min($desiredLeft, $maxLeft))

        Reset-ExportProgress
        Set-ControlStates
        Read-Settings
        if ($null -ne $script:Settings) {
            Write-Log "Loaded last-used settings from $($script:SettingsFile). They are re-selected after login." 'INFO'
        }
        Write-Log "GUI ready. Start with Step 1 - Login." 'INFO'
    }
    catch {
        Write-DebugError -ErrorRecord $_ -Context 'form.Add_Shown'
        throw
    }
})

$form.Add_FormClosing({
    if ($script:State.ExportInProgress) { $script:State.CancelRequested = $true }
    try { Save-Settings } catch {}
})

$form.Add_FormClosed({
    try {
        Write-Log "Form closed. Diagnostic folder: $($script:DiagFolder)" 'INFO'
    }
    catch {
    }
})

[void]$form.ShowDialog()