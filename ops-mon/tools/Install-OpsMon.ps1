<#
.SYNOPSIS
    Installs / upgrades OPS.mon on one or more SQL Servers (Amazon RDS) from one place.

.DESCRIPTION
    For each server in servers.json (in file order, so put STG first):
      1. gets the SQL login: AWS Secrets Manager (AWS CLI, your profile / SSO), or asks once (Get-Credential), or Windows auth
      2. takes install\MON_Install.sql; server_label from servers.json is used ONLY for a new server - a server that
         already runs OPS.mon keeps its label (and its mail profile / recipients)
      3. runs it batch by batch (split on GO) on one connection, exactly like SSMS: every PRINT / error goes to the
         screen and to logs\<server>_<time>.log; an error in a batch does not stop the script (SSMS behaviour),
         the installer's own self-test gate decides
      4. reads OPS.mon.ReleaseHistory: COMPLETED = PASS, anything else = FAIL
    Stops at the first FAIL unless -ContinueOnFail. Nothing else on the server is touched.

    No modules needed: uses .NET System.Data.SqlClient that ships with Windows PowerShell 5.1.

.PARAMETER Config
    servers.json (default: next to this script). See servers.sample.json.
.PARAMETER Only
    Install only these server names from the file, e.g. -Only MS-APP-STG
.PARAMETER Installer
    Default: ..\install\MON_Install.sql relative to this script.
.PARAMETER WhatIf
    Connect, check version and print what would run; install nothing.

.EXAMPLE
    powershell.exe -ExecutionPolicy Bypass -File .\Install-OpsMon.ps1 -Only MS-APP-STG
.EXAMPLE
    .\Install-OpsMon.ps1                     # every server in servers.json, STG first, stop on first failure
#>
[CmdletBinding()]
param(
    [string]$Config = (Join-Path $PSScriptRoot 'servers.json'),
    [string[]]$Only = @(),
    [string]$Installer = (Join-Path (Split-Path $PSScriptRoot -Parent) 'install\MON_Install.sql'),
    [switch]$ContinueOnFail,
    [switch]$WhatIf
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Data

function Write-Line([string]$Text, [string]$Color = 'Gray') {
    Write-Host $Text -ForegroundColor $Color
    if ($script:LogFile) { Add-Content -LiteralPath $script:LogFile -Value $Text -Encoding UTF8 }
}

function Get-SqlLogin($s) {
    $auth = if ($s.PSObject.Properties['auth']) { [string]$s.auth } else { 'secret' }
    switch ($auth) {
        'windows' { return $null }
        'secret' {
            if (-not (Get-Command aws -ErrorAction SilentlyContinue)) {
                Write-Line '  AWS CLI not found - asking for the login instead.' 'Yellow'
                return (Get-Credential -Message "SQL login for $($s.name)")
            }
            $cliArgs = @('secretsmanager', 'get-secret-value', '--secret-id', [string]$s.secret_id, '--query', 'SecretString', '--output', 'text')
            if ($s.PSObject.Properties['aws_region'] -and $s.aws_region) { $cliArgs += @('--region', [string]$s.aws_region) }
            if ($s.PSObject.Properties['aws_profile'] -and $s.aws_profile) { $cliArgs += @('--profile', [string]$s.aws_profile) }
            $out = & aws @cliArgs 2>&1
            if ($LASTEXITCODE -ne 0) {
                throw ("AWS Secrets Manager: {0}`n  (expired SSO? run: aws sso login{1})" -f ($out -join ' '),
                       $(if ($s.PSObject.Properties['aws_profile'] -and $s.aws_profile) { " --profile $($s.aws_profile)" } else { '' }))
            }
            $j = ($out -join '') | ConvertFrom-Json
            $user = @('username', 'user', 'login') | ForEach-Object { if ($j.PSObject.Properties[$_]) { [string]$j.$_ } } | Select-Object -First 1
            $pass = @('password', 'pwd') | ForEach-Object { if ($j.PSObject.Properties[$_]) { [string]$j.$_ } } | Select-Object -First 1
            if (-not $user -or $null -eq $pass) { throw "Secret $($s.secret_id) has no username / password." }
            $sec = ConvertTo-SecureString $pass -AsPlainText -Force
            Remove-Variable pass, j, out
            return New-Object System.Management.Automation.PSCredential($user, $sec)
        }
        default { return (Get-Credential -Message "SQL login for $($s.name)") }
    }
}

function New-Connection($s, $cred) {
    $b = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    $port = if ($s.PSObject.Properties['port'] -and $s.port) { [int]$s.port } else { 1433 }
    $b['Data Source'] = "tcp:$($s.endpoint),$port"
    $b['Initial Catalog'] = 'master'
    $b['Encrypt'] = $true
    $b['TrustServerCertificate'] = $true
    $b['Application Name'] = 'OPS.mon installer'
    $b['Connect Timeout'] = 20
    if ($null -eq $cred) {
        $b['Integrated Security'] = $true
        return New-Object System.Data.SqlClient.SqlConnection($b.ConnectionString)
    }
    $cred.Password.MakeReadOnly()
    $sqlCred = New-Object System.Data.SqlClient.SqlCredential($cred.UserName, $cred.Password)
    return New-Object System.Data.SqlClient.SqlConnection($b.ConnectionString, $sqlCred)
}

function Get-Scalar($conn, [string]$sql) {
    $c = $conn.CreateCommand(); $c.CommandText = $sql; $c.CommandTimeout = 60
    try { return $c.ExecuteScalar() } catch { return $null }
}

function Set-ServerLabel([string]$text, [string]$label) {
    if (-not $label) { return $text }
    $safe = $label.Replace("'", "''")
    $rx = [regex]"(DECLARE @NewServerLabel nvarchar\(128\) = N')([^']*)(')"
    if (-not $rx.IsMatch($text)) { throw "@NewServerLabel line not found in the installer (needs MON_Install.sql 5.11 or later)." }
    return $rx.Replace($text, { param($m) $m.Groups[1].Value + $safe + $m.Groups[3].Value }, 1)
}

# ---------------------------------------------------------------------------------------------------
if (-not (Test-Path -LiteralPath $Config)) { throw "Config not found: $Config  (copy servers.sample.json to servers.json and fill it in)" }
if (-not (Test-Path -LiteralPath $Installer)) { throw "Installer not found: $Installer" }
$servers = @(Get-Content -LiteralPath $Config -Raw -Encoding UTF8 | ConvertFrom-Json | ForEach-Object { $_ })   # PS 5.1: unroll the array
if ($Only.Count) { $servers = @($servers | Where-Object { $Only -contains $_.name }) }
if (-not $servers.Count) { throw 'No server selected.' }
$installText = Get-Content -LiteralPath $Installer -Raw -Encoding UTF8
$newVersion = ([regex]"DECLARE @version varchar\(20\) = '([^']+)'").Match($installText).Groups[1].Value
$logDir = Join-Path $PSScriptRoot 'logs'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null

$summary = @()
foreach ($s in $servers) {
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $script:LogFile = Join-Path $logDir ("{0}_{1}.log" -f ($s.name -replace '[^\w.-]', '_'), $stamp)
    Write-Line ''
    Write-Line ("=== {0}  ({1})  -> OPS.mon {2} ===" -f $s.name, $s.endpoint, $newVersion) 'Cyan'
    $result = 'FAIL'; $detail = ''
    try {
        $cred = Get-SqlLogin $s
        $conn = New-Connection $s $cred
        $msgs = New-Object System.Collections.Generic.List[string]
        $errs = New-Object System.Collections.Generic.List[string]
        $script:hidden8153 = 0
        $conn.FireInfoMessageEventOnUserErrors = $true          # errors do not abort the batch loop (SSMS behaviour)
        $handler = [System.Data.SqlClient.SqlInfoMessageEventHandler]{
            param($sender, $e)
            foreach ($er in $e.Errors) {
                if ($er.Number -eq 8153) { $script:hidden8153++; continue }   # "Null value is eliminated by an aggregate" - informational
                if ($er.Class -gt 10) {
                    $line = "Msg {0}, Level {1}, State {2}, Line {3}: {4}" -f $er.Number, $er.Class, $er.State, $er.LineNumber, $er.Message
                    $errs.Add($line); Write-Line "  $line" 'Red'
                } else { Write-Line "  $($er.Message)" }
            }
        }
        $conn.add_InfoMessage($handler)
        $conn.Open()
        $before = Get-Scalar $conn "IF OBJECT_ID(N'OPS.mon.ReleaseHistory') IS NOT NULL SELECT TOP (1) CONCAT(version, ' ', status) FROM OPS.mon.ReleaseHistory ORDER BY release_id DESC ELSE SELECT 'not installed';"
        $curLabel = Get-Scalar $conn "IF OBJECT_ID(N'OPS.mon.Setting') IS NOT NULL SELECT setting_value FROM OPS.mon.Setting WHERE setting_name = N'server_label';"
        $labelInfo = if ($curLabel) { "'$curLabel' (kept)" } elseif ($s.server_label) { "'$($s.server_label)' (new)" } else { 'MISSING - set server_label in servers.json' }
        Write-Line ("  connected as {0}; current: {1}; server label: {2}" -f $(if ($cred) { $cred.UserName } else { 'Windows' }), $before, $labelInfo)
        if ($WhatIf) { $result = 'WHATIF'; $detail = "current $before"; $conn.Close(); $summary += [pscustomobject]@{ Server = $s.name; Result = $result; Detail = $detail; Log = $script:LogFile }; continue }

        $text = Set-ServerLabel $installText ([string]$s.server_label)
        $batches = [regex]::Split($text, '(?im)^[ \t]*GO[ \t]*(?:--[^\r\n]*)?\r?$')
        $n = 0; $t0 = Get-Date
        foreach ($b in $batches) {
            if ($b.Trim().Length -eq 0) { continue }
            $n++
            $cmd = $conn.CreateCommand(); $cmd.CommandText = $b; $cmd.CommandTimeout = 0
            try { [void]$cmd.ExecuteNonQuery() }
            catch { $errs.Add("batch ${n}: $($_.Exception.Message)"); Write-Line "  batch ${n}: $($_.Exception.Message)" 'Red' }
        }
        if ($script:hidden8153) { Write-Line ("  ({0} informational 'Null value is eliminated by an aggregate' warning(s) hidden)" -f $script:hidden8153) 'DarkGray' }
        $status = Get-Scalar $conn "SELECT TOP (1) CONCAT(version, '|', status) FROM OPS.mon.ReleaseHistory ORDER BY release_id DESC;"
        $engine = Get-Scalar $conn "SELECT setting_value FROM OPS.mon.Setting WHERE setting_name = 'engine_enabled';"
        $conn.Close()
        $parts = ([string]$status).Split('|')
        $detail = "{0} batches in {1:n0}s; release {2} {3}; engine_enabled={4}; {5} error message(s)" -f $n, ((Get-Date) - $t0).TotalSeconds, $parts[0], $(if ($parts.Count -gt 1) { $parts[1] } else { '?' }), $engine, $errs.Count
        if ($parts.Count -gt 1 -and $parts[0] -eq $newVersion -and $parts[1] -eq 'COMPLETED') { $result = 'PASS' }
    } catch {
        $detail = $_.Exception.Message
        Write-Line "  $detail" 'Red'
    }
    $color = if ($result -eq 'PASS') { 'Green' } elseif ($result -eq 'WHATIF') { 'Yellow' } else { 'Red' }
    Write-Line ("  {0}: {1}" -f $result, $detail) $color
    $summary += [pscustomobject]@{ Server = $s.name; Result = $result; Detail = $detail; Log = $script:LogFile }
    if ($result -eq 'FAIL' -and -not $ContinueOnFail) { Write-Line '  Stopped: fix this server first (the engine stays paused there, alerts keep the old version).' 'Red'; break }
}
$script:LogFile = $null
Write-Host ''
$summary | Format-Table -AutoSize -Wrap
