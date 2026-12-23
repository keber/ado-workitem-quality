<#
  config.json helpers of src/monitor/setup.ps1. Dot-source it. Windows PowerShell 5.1, StrictMode
  Latest compatible. Pure ASCII on purpose.
#>

function Merge-MonitorConfig {
    # Existing config.json (parsed, or $null) plus the answers of setup: every key setup does not
    # ask about is preserved, the asked ones are replaced.
    param(
        $Existing,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Answers
    )
    $merged = [ordered]@{}
    if ($null -ne $Existing) { foreach ($p in $Existing.PSObject.Properties) { $merged[$p.Name] = $p.Value } }
    foreach ($k in $Answers.Keys) { $merged[$k] = $Answers[$k] }
    return $merged
}

function ConvertTo-MonitorConfigJson {
    # -Depth: the default (2) would flatten nested keys that setup only passes through.
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Config)
    return ($Config | ConvertTo-Json -Depth 20)
}

function ConvertTo-MonitorWebhookLine {
    # Line setup appends to config.ps1. Single quotes are doubled: the URL stays literal text.
    param([Parameter(Mandatory)][string]$VarName, [Parameter(Mandatory)][string]$Url)
    return "`n`$env:$VarName = '$($Url -replace "'", "''")'   # nunca lo subas a git"
}
