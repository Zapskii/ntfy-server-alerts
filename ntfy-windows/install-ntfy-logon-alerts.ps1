#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Installs ntfy Windows logon/logon-failure alerts via a scheduled task.

.DESCRIPTION
    Installs notify-login.ps1 (from the installer's folder) and registers a scheduled task that
    triggers on Security Event IDs 4624 (successful logon) and 4625 (failed
    logon), posting a notification to an ntfy topic.

.PARAMETER NtfyEndpoint
    URL of the ntfy server, e.g. https://ntfy.example.com

.PARAMETER NtfyTopic
    ntfy topic name to publish to

.PARAMETER NtfyAccessToken
    Optional ntfy access token (Bearer auth)

.PARAMETER InstallPath
    Directory where notify-login.ps1 will be created. Default: C:\Scripts

.PARAMETER TaskName
    Name of the scheduled task. Default: NtfyLogonAlert

.PARAMETER ThrottleSeconds
    Suppress repeat alerts for the same user+IP+logon type within this many
    seconds. Windows Admin Center authenticates several times per session and
    would otherwise send one alert per WinRM call. 0 disables throttling.
    Failed logons (4625) are never throttled. Default: 60

.PARAMETER Uninstall
    Remove the scheduled task, script file, config and throttle state

.PARAMETER WhatIf
    Show what would be done without making changes

.EXAMPLE
    .\install-ntfy-logon-alerts.ps1 -NtfyEndpoint https://ntfy.example.com -NtfyTopic hyperv-alerts

.EXAMPLE
    .\install-ntfy-logon-alerts.ps1 -NtfyEndpoint https://ntfy.example.com -NtfyTopic hyperv-alerts -NtfyAccessToken tk_xxxxxxxx -Uninstall
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $false)]
    [string]$NtfyEndpoint,

    [Parameter(Mandatory = $false)]
    [string]$NtfyTopic,

    [Parameter(Mandatory = $false)]
    [string]$NtfyAccessToken,

    [Parameter(Mandatory = $false)]
    [string]$InstallPath = "C:\Scripts",

    [Parameter(Mandatory = $false)]
    [string]$TaskName = "NtfyLogonAlert",

    [Parameter(Mandatory = $false)]
    [int]$ThrottleSeconds = 60,

    [Parameter(Mandatory = $false)]
    [switch]$Uninstall
)

$ErrorActionPreference = "Stop"

$scriptPath = Join-Path $InstallPath "notify-login.ps1"
$stateDir = Join-Path $env:ProgramData "ntfy-logon-alerts"
$configPath = Join-Path $stateDir "config.json"

function Write-Info {
    param([string]$Message)
    Write-Host "[ntfy-logon-install] $Message" -ForegroundColor Cyan
}

function Write-Success {
    param([string]$Message)
    Write-Host "[ntfy-logon-install] $Message" -ForegroundColor Green
}

function Write-Warn {
    param([string]$Message)
    Write-Host "[ntfy-logon-install] $Message" -ForegroundColor Yellow
}

# --- Uninstall mode ----------------------------------------------------------
if ($Uninstall) {
    if ($PSCmdlet.ShouldProcess($TaskName, "Unregister scheduled task")) {
        $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($task) {
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
            Write-Success "Unregistered scheduled task '$TaskName'"
        } else {
            Write-Warn "Scheduled task '$TaskName' not found"
        }
    }

    if ($PSCmdlet.ShouldProcess($scriptPath, "Remove notification script")) {
        if (Test-Path $scriptPath) {
            Remove-Item -Path $scriptPath -Force
            Write-Success "Removed $scriptPath"
        } else {
            Write-Warn "Script not found at $scriptPath"
        }
    }

    if (Test-Path $stateDir) {
        Remove-Item -Path $stateDir -Recurse -Force
        Write-Success "Removed $stateDir"
    }

    exit 0
}

# --- Install mode ------------------------------------------------------------
$sourceScript = Join-Path $PSScriptRoot "notify-login.ps1"
if (-not (Test-Path $sourceScript)) {
    throw "notify-login.ps1 not found next to the installer: $sourceScript"
}

# Settings not passed on the command line are kept from an earlier install.
$tokenKnown = $PSBoundParameters.ContainsKey('NtfyAccessToken')
if (Test-Path $configPath) {
    $old = Get-Content -Path $configPath -Raw | ConvertFrom-Json
    if (-not $NtfyEndpoint) { $NtfyEndpoint = $old.Endpoint }
    if (-not $NtfyTopic) { $NtfyTopic = $old.Topic }
    if (-not $tokenKnown) { $NtfyAccessToken = $old.AccessToken; $tokenKnown = $true }
    if (-not $PSBoundParameters.ContainsKey('ThrottleSeconds')) { $ThrottleSeconds = $old.ThrottleSeconds }
}

if (-not $NtfyEndpoint) {
    $NtfyEndpoint = Read-Host "ntfy server endpoint (e.g. https://ntfy.example.com)"
}
if (-not $NtfyTopic) {
    $NtfyTopic = Read-Host "ntfy topic"
}
if (-not $tokenKnown) {
    $secureToken = Read-Host "ntfy access token (optional, press Enter to skip)" -AsSecureString
    if ($secureToken.Length -gt 0) {
        $NtfyAccessToken = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto(
            [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($secureToken)
        )
    }
}

if (-not $NtfyEndpoint -or -not $NtfyTopic) {
    throw "NtfyEndpoint and NtfyTopic are required."
}

# Normalise endpoint.
$NtfyEndpoint = $NtfyEndpoint.TrimEnd('/')
$uri = "$NtfyEndpoint/$NtfyTopic"

# Enable logon auditing.
Write-Info "Enabling logon auditing..."
if ($PSCmdlet.ShouldProcess("auditpol Logon", "Enable success and failure auditing")) {
    auditpol /set /subcategory:"Logon" /success:enable /failure:enable | Out-Null
    Write-Success "Logon auditing enabled"
}

# Create install directory.
if (-not (Test-Path $InstallPath)) {
    if ($PSCmdlet.ShouldProcess($InstallPath, "Create directory")) {
        New-Item -ItemType Directory -Path $InstallPath -Force | Out-Null
        Write-Success "Created $InstallPath"
    }
}

# Lock the config folder to SYSTEM and Administrators: it holds the token.
if ($PSCmdlet.ShouldProcess($configPath, "Write config")) {
    New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
    icacls $stateDir /setowner "*S-1-5-32-544" /T /Q | Out-Null
    icacls $stateDir /reset /T /Q | Out-Null
    icacls $stateDir /inheritance:r /grant:r "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-544:(OI)(CI)F" /Q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Could not restrict permissions on $stateDir" }

    @{
        Endpoint        = $NtfyEndpoint
        Topic           = $NtfyTopic
        AccessToken     = $NtfyAccessToken
        ThrottleSeconds = $ThrottleSeconds
    } | ConvertTo-Json | Set-Content -Path $configPath -Encoding UTF8
    Write-Success "Wrote $configPath"
}

# Install the script. It runs as SYSTEM, so only admins may change it.
if ($PSCmdlet.ShouldProcess($scriptPath, "Install notification script")) {
    Copy-Item -Path $sourceScript -Destination $scriptPath -Force
    icacls $scriptPath /inheritance:r /grant:r "*S-1-5-18:F" "*S-1-5-32-544:F" /Q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Could not restrict permissions on $scriptPath" }
    Write-Success "Installed $scriptPath"
}

# Register the scheduled task.
Write-Info "Registering scheduled task '$TaskName'..."
if ($PSCmdlet.ShouldProcess($TaskName, "Register scheduled task")) {
    $action = New-ScheduledTaskAction -Execute "powershell.exe" `
        -Argument "-ExecutionPolicy Bypass -File `"$scriptPath`" -EventRecordId `$(eventRecordID)"

    $CIMTriggerClass = Get-CimClass -ClassName MSFT_TaskEventTrigger -Namespace Root/Microsoft/Windows/TaskScheduler
    $trigger = New-CimInstance -CimClass $CIMTriggerClass -ClientOnly
    $trigger.Subscription = @"
<QueryList>
  <Query Id="0" Path="Security">
    <Select Path="Security">*[System[(EventID=4624 or EventID=4625 or EventID=4634 or EventID=4647)]]</Select>
  </Query>
</QueryList>
"@
    # Hand the script the record ID of the event that fired the task.
    $valueClass = Get-CimClass -ClassName MSFT_TaskNamedValue -Namespace Root/Microsoft/Windows/TaskScheduler
    $trigger.ValueQueries = [CimInstance[]]@(
        New-CimInstance -CimClass $valueClass -ClientOnly -Property @{
            Name  = "eventRecordID"
            Value = "Event/System/EventRecordID"
        }
    )
    $trigger.Enabled = $true

    $principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest

    # Queue, not the default IgnoreNew, so events in a burst are not dropped.
    $settings = New-ScheduledTaskSettingsSet -MultipleInstances Queue

    $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($existing) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Warn "Existing task '$TaskName' removed and recreated"
    }

    Register-ScheduledTask -TaskName $TaskName `
        -Action $action -Trigger $trigger -Principal $principal -Settings $settings `
        -Description "Sends ntfy alert on logon, logoff, and failed logons" | Out-Null

    Write-Success "Registered scheduled task '$TaskName'"
}

# Test notification.
Write-Info "Sending test notification..."
$testHeaders = @{
    "Title" = "Hyper-V Logon Alert Test"
    "Priority" = "high"
    "Tags" = "server,test"
}
if ($NtfyAccessToken) {
    $testHeaders["Authorization"] = "Bearer $NtfyAccessToken"
}

if ($PSCmdlet.ShouldProcess($uri, "Send test notification")) {
    try {
        Invoke-RestMethod -Uri $uri -Method Post `
            -Body "ntfy logon alerts configured on $env:COMPUTERNAME" `
            -Headers $testHeaders -ErrorAction Stop | Out-Null
        Write-Success "Test notification sent successfully"
    } catch {
        Write-Warn "Test notification failed: $_"
    }
}

Write-Success "Installation complete. Task: $TaskName, Script: $scriptPath"
