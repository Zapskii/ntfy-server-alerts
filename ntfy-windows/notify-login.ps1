# Sends one ntfy notification for one Security event:
#   4624 - successful logon
#   4625 - failed logon
#   4634 - account logged off
#   4647 - user initiated logoff
#
# The scheduled task passes -EventRecordId. Settings come from
# %ProgramData%\ntfy-logon-alerts\config.json.
#
# Self-check: powershell -ExecutionPolicy Bypass -File notify-login.ps1 -SelfTest

param(
    [long]$EventRecordId,
    [switch]$SelfTest
)

# Windows Admin Center / WinRM authenticates several times per session. Repeats
# of a key within the window are suppressed. Failed logons are never throttled.
function Test-NtfyShouldSend {
    param([int]$EventId, [string]$Key, [string]$StatePath, [int]$WindowSeconds)

    if ($EventId -eq 4625) { return $true }
    if ($WindowSeconds -le 0) { return $true }

    $now = (Get-Date).Ticks
    $fullKey = "$EventId|$Key"
    # One line per recently sent key, so interleaved events don't reset each other.
    $recent = @()
    if (Test-Path $StatePath) {
        try {
            foreach ($line in (Get-Content -Path $StatePath -ErrorAction Stop)) {
                $ticks, $seen = $line -split '\|', 2
                if (($now - [int64]$ticks) -lt ($WindowSeconds * 10000000)) {
                    if ($seen -eq $fullKey) { return $false }
                    $recent += $line
                }
            }
        } catch { }
    }

    # Fail open: if the state file can't be written we send anyway.
    try { Set-Content -Path $StatePath -Value ($recent + "$now|$fullKey") -Encoding UTF8 -ErrorAction Stop } catch { }
    return $true
}

if ($SelfTest) {
    function Assert-True($Condition, $Message) { if (-not $Condition) { throw "FAIL: $Message" } }
    $t = Join-Path ([IO.Path]::GetTempPath()) "ntfy-throttle-selftest.txt"
    Remove-Item $t -ErrorAction SilentlyContinue

    Assert-True (Test-NtfyShouldSend 4624 "alice|10.0.0.5|3" $t 60) "first logon sends"
    Assert-True (-not (Test-NtfyShouldSend 4624 "alice|10.0.0.5|3" $t 60)) "repeat logon suppressed"
    Assert-True (Test-NtfyShouldSend 4624 "bob|10.0.0.9|3" $t 60) "different user sends"
    Assert-True (-not (Test-NtfyShouldSend 4624 "alice|10.0.0.5|3" $t 60)) "repeat suppressed after another user"
    Assert-True (Test-NtfyShouldSend 4634 "alice|10.0.0.5|3" $t 60) "different event sends"
    Assert-True (Test-NtfyShouldSend 4625 "alice|10.0.0.5|3" $t 60) "failed logon sends"
    Assert-True (Test-NtfyShouldSend 4625 "alice|10.0.0.5|3" $t 60) "failed logon never throttled"
    Assert-True (Test-NtfyShouldSend 4624 "alice|10.0.0.5|3" $t 0) "throttle disabled sends"

    Remove-Item $t -ErrorAction SilentlyContinue
    Write-Output "Self-test passed"
    exit 0
}

$stateDir = Join-Path $env:ProgramData "ntfy-logon-alerts"

try {
    $config = Get-Content -Path (Join-Path $stateDir "config.json") -Raw -ErrorAction Stop | ConvertFrom-Json
    $record = Get-WinEvent -LogName Security -FilterXPath "*[System[EventRecordID=$EventRecordId]]" -ErrorAction Stop
} catch {
    Write-Output "Could not read config or Security event ${EventRecordId}: $_"
    exit 1
}

$data = ([xml]$record.ToXml()).Event.EventData.Data
$eventId = $record.Id
$user = ($data | Where-Object { $_.Name -eq 'TargetUserName' }).'#text'
$sourceIp = ($data | Where-Object { $_.Name -eq 'IpAddress' }).'#text'
if (-not $sourceIp -or $sourceIp -eq '-') { $sourceIp = 'local' }
$logonType = ($data | Where-Object { $_.Name -eq 'LogonType' }).'#text'
if (-not $logonType) { $logonType = '-' }

if (-not (Test-NtfyShouldSend $eventId "$user|$sourceIp|$logonType" (Join-Path $stateDir "throttle.txt") $config.ThrottleSeconds)) {
    exit 0
}

$computer = $env:COMPUTERNAME
$time = $record.TimeCreated.ToString("yyyy-MM-dd HH:mm:ss")
$logonTypeMap = @{ "2"="Console"; "3"="Network"; "10"="RemoteDesktop"; "5"="Service" }

switch ($eventId) {
    4625 {
        $title = "Hyper-V Host Failed Login"
        $body = "Failed login for $user from $sourceIp at $time"
        $priority = "urgent"
        $tags = "warning,security,failed-login"
    }
    { $_ -in 4634, 4647 } {
        $title = "Hyper-V Host Logoff"
        $body = "Logoff by $user from $sourceIp at $time"
        $priority = "low"
        $tags = "computer,logoff"
    }
    default {
        $typeText = $logonTypeMap[$logonType]
        if (-not $typeText) { $typeText = "Type $logonType" }

        $title = "Hyper-V Host Login Alert"
        $body = "Login on $computer by $user ($typeText) from $sourceIp at $time"
        $priority = "high"
        $tags = "server,warning"
    }
}

$headers = @{ "Title" = $title; "Priority" = $priority; "Tags" = $tags }
if ($config.AccessToken) { $headers["Authorization"] = "Bearer $($config.AccessToken)" }

try {
    # Timeout keeps a dead ntfy server from stalling the task queue for long.
    Invoke-RestMethod -Uri "$($config.Endpoint)/$($config.Topic)" -Method Post -Body $body -Headers $headers -TimeoutSec 10 -ErrorAction Stop
} catch {
    Write-Output "ntfy notification failed: $_"
}
