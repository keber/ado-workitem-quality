<#
.SYNOPSIS
  Sends a test Adaptive Card to the Teams webhook configured in $env:TEAMS_WEBHOOK_URL, or to
  the one of a project with -Project.
.USAGE
  From the repo root, in ONE PowerShell session:
  . ./config.ps1
  ./src/monitor/test-teams-webhook.ps1
  ./src/monitor/test-teams-webhook.ps1 -Project <name>
.PARAMETER Project
  Optional. Uses the variable named by teamsWebhookEnvVar in projects/<name>/config.json (without
  that key, TEAMS_WEBHOOK_URL).
.NOTES
  Posts a real message to the configured Teams channel.
  The body is sent as explicit UTF-8 bytes: Windows PowerShell 5.1's Invoke-RestMethod encodes
  a [string] body with the system codepage (docs/context.md, technical gotcha 7).
  Keep this file pure ASCII: PS 5.1 parses BOM-less .ps1 files as Windows-1252.
#>

param([string]$Project)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RepoRoot = (Resolve-Path "$PSScriptRoot/../..").Path
. (Join-Path $PSScriptRoot 'lib/teams-webhook.ps1')

$config = $null
if ($PSBoundParameters.ContainsKey('Project')) {
    # -cnotmatch (case-sensitive): the project name builds file paths.
    if ($Project -cnotmatch '^[a-z0-9-]+$') {
        throw "Invalid -Project '$Project'. Use only lowercase letters, digits and dashes (^[a-z0-9-]+$)."
    }
    $configPath = Join-Path $RepoRoot "projects/$Project/config.json"
    if (-not (Test-Path -LiteralPath $configPath)) { throw "Project config not found: projects/$Project/config.json." }
    $config = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
}
$webhookVar = Get-MonitorWebhookVarName -Config $config
try {
    $webhookUrl = Resolve-MonitorWebhookUrl -VarName $webhookVar
} catch {
    throw "$($_.Exception.Message) Dot-source config.ps1 before running this script."
}

$card = @{
    type        = 'message'
    attachments = @(
        @{
            contentType = 'application/vnd.microsoft.card.adaptive'
            content     = @{
                '$schema' = 'http://adaptivecards.io/schemas/adaptive-card.json'
                type      = 'AdaptiveCard'
                version   = '1.4'
                body      = @(
                    @{
                        type   = 'TextBlock'
                        text   = 'ADO Monitor: webhook de prueba'
                        weight = 'Bolder'
                        size   = 'Medium'
                    },
                    @{
                        type = 'TextBlock'
                        text = 'Si ves este mensaje, el webhook de Teams esta configurado correctamente.'
                        wrap = $true
                    }
                )
            }
        }
    )
}

$json  = $card | ConvertTo-Json -Depth 10
$bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
try {
    Invoke-RestMethod -Method POST -Uri $webhookUrl -Body $bytes -ContentType 'application/json; charset=utf-8'
} catch {
    # Never echo the webhook URL (it is a secret).
    throw "POST to the webhook of $webhookVar failed: $($_.Exception.Message.Replace($webhookUrl, '(webhook URL)'))"
}
Write-Host "(ok) Test message sent to Teams webhook ($webhookVar)" -ForegroundColor Green
