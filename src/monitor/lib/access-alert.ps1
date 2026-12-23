<#
  Teams alert for cycles that abort because ADO rejects the access (expired sign-in, revoked PAT,
  conditional access policy).

  Dot-source this file after detection.ps1. The count of consecutive failures lives in
  <StateDir>/access-alert.json, not in monitor-state.json: a failing cycle may not hold the monitor
  lock, and only its holder may write that file. Windows PowerShell 5.1, StrictMode Latest
  compatible. Pure ASCII on purpose.
#>

# A single failed cycle is often transient (network change, policy not evaluated yet).
function Get-MonitorAccessAlertThreshold { return 2 }
function Get-MonitorAccessAlertRepeatHours { return 24 }

function Get-MonitorSessionErrorMessage {
    return 'ADO session could not be started: no usable credential. Sign in through Git Credential Manager or set ADO_PAT in config.ps1.'
}

function Test-MonitorAccessFailure {
    # Messages of Invoke-AdoRequest (ado-base.ps1) and of the poller itself. Anchored: the same text
    # inside another error (a response body, a Teams post) is not an access failure.
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Message)
    if ($Message -ceq (Get-MonitorSessionErrorMessage)) { return $true }
    return $Message -cmatch '\A(401 Unauthorized - |403 Forbidden - |(Failed after \d+ attempts\. Last error: )?Server returned HTML\.)'
}

function Get-MonitorAccessFailureReason {
    # Short text for the card. Never the message itself: it carries the request URL.
    param([Parameter(Mandatory)][string]$Message)
    if ($Message -cmatch '\A(401|403) ') {
        $reason = "HTTP $($Matches[1])"
        if ($Message -cmatch '(?m)^ADO service error: ((?:VS|TF)\d+)\b') { $reason += " ($($Matches[1]))" }
        return $reason
    }
    if ($Message -cmatch 'Server returned HTML') { return "ADO devolvi$([char]0xF3) la p$([char]0xE1)gina de inicio de sesi$([char]0xF3)n" }
    return 'no hay una credencial utilizable'
}

function Get-MonitorAccessAlertPath {
    param([Parameter(Mandatory)][string]$StateDir)
    return (Join-Path $StateDir 'access-alert.json')
}

function Read-MonitorAccessRecord {
    # A missing or unreadable file starts from zero: at worst the alert is one cycle late.
    param([Parameter(Mandatory)][string]$Path)
    try {
        $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $record = @{
            failures       = [int](Get-MonitorField $raw 'failures')
            firstFailureAt = ConvertTo-MonitorUtc (Get-MonitorField $raw 'firstFailureAt')
            lastAlertAt    = ConvertTo-MonitorUtc (Get-MonitorField $raw 'lastAlertAt')
        }
        if ($record.failures -gt 0 -and $null -ne $record.firstFailureAt) { return $record }
    } catch { }
    return @{ failures = 0; firstFailureAt = $null; lastAlertAt = $null }
}

function Save-MonitorAccessRecord {
    param([Parameter(Mandatory)][hashtable]$Record, [Parameter(Mandatory)][string]$Path)
    # Save-MonitorState is a generic atomic JSON writer (temporary file, then swap).
    Save-MonitorState -Path $Path -State @{
        failures       = $Record.failures
        firstFailureAt = Format-MonitorUtc $Record.firstFailureAt
        lastAlertAt    = Format-MonitorUtc $Record.lastAlertAt
    }
}

function Register-MonitorAccessFailure {
    # Counts one failed cycle and calls -Send with {Failures, Since} when an alert is due. If -Send
    # throws, the alert time is not recorded and the next failed cycle tries again.
    param(
        [Parameter(Mandatory)][string]$StateDir,
        [Parameter(Mandatory)][datetime]$Now,
        [Parameter(Mandatory)][scriptblock]$Send
    )
    $path = Get-MonitorAccessAlertPath $StateDir
    $record = Read-MonitorAccessRecord -Path $path
    $record.failures++
    if ($null -eq $record.firstFailureAt) { $record.firstFailureAt = $Now }
    Save-MonitorAccessRecord -Record $record -Path $path

    if ($record.failures -lt (Get-MonitorAccessAlertThreshold)) { return }
    if ($null -ne $record.lastAlertAt -and ($Now - $record.lastAlertAt).TotalHours -lt (Get-MonitorAccessAlertRepeatHours)) { return }
    & $Send ([pscustomobject]@{ Failures = $record.failures; Since = $record.firstFailureAt }) | Out-Null
    $record.lastAlertAt = $Now
    Save-MonitorAccessRecord -Record $record -Path $path
}

function Clear-MonitorAccessFailure {
    param([Parameter(Mandatory)][string]$StateDir)
    $path = Get-MonitorAccessAlertPath $StateDir
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
}
