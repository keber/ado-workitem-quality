<#
  Teams webhook of one project. Dot-source it. Shared by the poller, setup.ps1 and
  test-teams-webhook.ps1.

  Optional config.json key teamsWebhookEnvVar: the NAME of the environment variable (set in the
  gitignored config.ps1) that holds the webhook URL, never the URL. Without it the variable is
  TEAMS_WEBHOOK_URL. The mandatory prefix keeps other secrets (ADO_PAT) from being named and lets
  every webhook variable be removed by prefix.
  Windows PowerShell 5.1, StrictMode Latest compatible. Pure ASCII on purpose.
#>

function Get-MonitorWebhookVarName {
    # The error never echoes the configured value: someone may paste the URL itself there.
    param($Config)
    $p = if ($null -ne $Config) { $Config.PSObject.Properties['teamsWebhookEnvVar'] } else { $null }
    if (-not $p) { return 'TEAMS_WEBHOOK_URL' }
    # \z and not $, which would accept a trailing newline.
    if ($p.Value -isnot [string] -or $p.Value -cnotmatch '^TEAMS_WEBHOOK_URL(_[A-Z0-9_]+)?\z') {
        throw "config.json: 'teamsWebhookEnvVar' must be the NAME of an environment variable set in config.ps1, never the URL: TEAMS_WEBHOOK_URL, optionally followed by _ and uppercase letters, digits or underscores. The configured value is not shown."
    }
    return $p.Value
}

function Resolve-MonitorWebhookUrl {
    # Never falls back to another variable: the cards would reach the wrong channel.
    param([Parameter(Mandatory)][string]$VarName)
    $url = [Environment]::GetEnvironmentVariable($VarName, 'Process')
    if ([string]::IsNullOrWhiteSpace($url)) { throw "$VarName is not set. Define it in config.ps1 (never hardcode it)." }
    return $url
}

function Remove-MonitorWebhookVars {
    # Removes every webhook variable from this process environment (dry run).
    foreach ($name in @([Environment]::GetEnvironmentVariables('Process').Keys)) {
        if ($name.StartsWith('TEAMS_WEBHOOK_URL', [System.StringComparison]::OrdinalIgnoreCase)) {
            [Environment]::SetEnvironmentVariable($name, $null, 'Process')
        }
    }
}
