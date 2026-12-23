<#
  ADO scope (organization and project) of one projects/<name>/config.json.

  Dot-source this file and call Set-AdoProjectScope AFTER config.ps1 (which sets the default
  ADO_ORG / ADO_PROJECT) and BEFORE src/lib/ado-powershell/load.ps1 (which builds the session from
  those variables). Every script that opens a session for a monitored project must do it: the
  poller and the scratch scripts of wi-reader.

  Optional keys in config.json: adoProject, and adoOrg (only together with adoProject). Without
  them the scope of config.ps1 stays. Windows PowerShell 5.1, StrictMode Latest compatible.
  Pure ASCII on purpose.
#>

function Set-AdoProjectScope {
    param([Parameter(Mandatory)][string]$ConfigPath)

    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) { throw "Project config not found: '$ConfigPath'." }
    # -Encoding UTF8: PS 5.1 reads BOM-less files as Windows-1252 (gotcha 8).
    $config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $values = @{}
    foreach ($name in 'adoOrg', 'adoProject', 'areaPath') {
        $p = $config.PSObject.Properties[$name]
        $values[$name] = if ($p -and $null -ne $p.Value) { ([string]$p.Value).Trim() } else { '' }
    }

    if ($values.adoOrg -and -not $values.adoProject) {
        throw "config.json sets 'adoOrg' without 'adoProject': the default project belongs to another organization."
    }
    # Both names are used to build request URLs that carry the ADO credential.
    if ($values.adoOrg -and $values.adoOrg -notmatch '^[A-Za-z0-9][A-Za-z0-9-]*$') { throw "config.json has an invalid 'adoOrg'." }
    if ($values.adoProject -and ($values.adoProject -match '[\\/:*?"<>|;#$%{},+=\[\]&@]' -or $values.adoProject -match '^[._]|\.$')) {
        throw "config.json has an invalid 'adoProject'."
    }

    # An area of another project makes every query return nothing, without any error: fail instead.
    $project = if ($values.adoProject) { $values.adoProject } else { [string]$env:ADO_PROJECT }
    if ($values.areaPath -and $project) {
        $root = ($values.areaPath -split '\\')[0]
        if ($root -ine $project) {
            throw "config.json 'areaPath' ('$($values.areaPath)') is not in the ADO project '$project'. Set 'adoProject' or fix the area."
        }
    }

    if ($values.adoOrg) { $env:ADO_ORG = $values.adoOrg }
    if ($values.adoProject) { $env:ADO_PROJECT = $values.adoProject }
}
