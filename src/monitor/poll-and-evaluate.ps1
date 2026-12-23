<#
.SYNOPSIS
  Monitor cycle: detects content changes (title, description, acceptance criteria) in User
  Stories / Tasks under the configured area path, groups them by family (User Story plus its
  Tasks), waits for a quiet period, runs the headless family review per due family and posts ONE
  Teams card per reviewed family.

.USAGE
  powershell -NoProfile -ExecutionPolicy Bypass -File src/monitor/poll-and-evaluate.ps1 -Project <name>
  Dry run (no Teams post, no headless review, separate state folder):
  powershell -NoProfile -ExecutionPolicy Bypass -File src/monitor/poll-and-evaluate.ps1 -Project <name> -DryRun -StateDir <folder>

.PARAMETER Project
  Mandatory. Project name (^[a-z0-9-]+$). Config: <ConfigRoot>/projects/<name>/config.json.
  State: <repo>/state/<name>/ (monitor-state.json, monitor.lock) unless -StateDir is given.

.PARAMETER InitialLookbackDays
  Window used when no state exists yet. Overrides config "initialLookbackDays" (default 7).

.PARAMETER WorkItemId
  Review the families of these work items now (comma separated). No WIQL, no cursor, no change
  to the stored hashes or the pending queue; only the run outcome is recorded.

.PARAMETER DryRun
  Posts nothing: cards are written as JSON to <StateDir>/dry-run-cards/. The headless review is
  NOT run (a result with Status 'dry-run' is used) unless -DryRunReview is also passed.
  The webhook variable is not required, and every TEAMS_WEBHOOK_URL* variable is removed from this
  process environment.
  Requires -StateDir, and refuses the default state folder (protects the live cursor).

.PARAMETER StateDir
  State folder override.

.PARAMETER ConfigRoot
  Folder holding config.ps1 and projects/<name>/config.json (default: this repo root), so a dry
  run from a worktree can use the main checkout configuration without copying secrets.

.PARAMETER Now
  ISO-8601 instant used as "now" (tests and replays). Default: current UTC time.

.PARAMETER QuietPeriodMinutes
  Overrides config "quietPeriodMinutes" (default 30).

.PARAMETER MaxFamiliesPerCycle
  Overrides config "maxFamiliesPerCycle" (default 3).

.PARAMETER IncludeProjectRootArea
  Also watch items whose area is exactly the project root (docs/context.md, detection gap 1:
  bulk-loaded items often sit there). Same as config "includeProjectRootArea": true.

.NOTES
  config.ps1, the ADO library loader and the ADO queries run in the SAME PowerShell invocation
  (docs/context.md, gotcha 1); every library call gets -Org/-Project/-ApiV/-Headers explicitly.
  Only read operations against ADO (WIQL, work items batch, work item type fields).
  Optional config keys without a parameter: rootWorkItemIds (only descendants of those items),
  monthlyBudgetUsd (spending limit per UTC month) and teamsWebhookEnvVar (name of the variable
  with the Teams webhook of the project). See docs/context.md, "Monitor (v1)".
  When ADO rejects the access in two consecutive cycles, a Teams alert is posted (lib/access-alert.ps1).
  WARNING: without -DryRun this posts real cards to a live Teams channel and runs headless
  reviews. If another monitor already covers the same scope, do not run it in polling mode.
#>

param(
    [Parameter(Mandatory)][string]$Project,
    [Nullable[int]]$InitialLookbackDays = $null,
    # [string[]] instead of [int[]]: "-File script.ps1 -WorkItemId 1,2,3" passes ONE string.
    [string[]]$WorkItemId = @(),
    [switch]$DryRun,
    [switch]$DryRunReview,
    [string]$StateDir,
    [string]$ConfigRoot,
    [string]$Now,
    [Nullable[int]]$QuietPeriodMinutes = $null,
    [Nullable[int]]$MaxFamiliesPerCycle = $null,
    [switch]$IncludeProjectRootArea
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Windows PowerShell 5.1 talks to native executables (claude) using legacy encodings: stdout is
# decoded with [Console]::OutputEncoding (CP850 by default) and piped input is encoded with
# $OutputEncoding (ASCII by default). Force UTF-8 both ways (docs/context.md, gotcha 6).
# Keep this file pure ASCII: PS 5.1 parses BOM-less .ps1 files as Windows-1252.
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)

# -cnotmatch (case-sensitive): the project name builds file paths.
if ($Project -cnotmatch '^[a-z0-9-]+$') {
    throw "Invalid -Project '$Project'. Use only lowercase letters, digits and dashes (^[a-z0-9-]+$)."
}
$ProjectName = $Project

$RepoRoot = (Resolve-Path "$PSScriptRoot/../..").Path
$CfgRoot = if ($ConfigRoot) { (Resolve-Path -LiteralPath $ConfigRoot).Path } else { $RepoRoot }

# Validate the state folder BEFORE loading config or touching ADO.
$DefaultStateDirs = @(
    [System.IO.Path]::GetFullPath((Join-Path $RepoRoot "state/$ProjectName")),
    [System.IO.Path]::GetFullPath((Join-Path $CfgRoot "state/$ProjectName"))
)
if ($DryRun) {
    if (-not $StateDir) {
        throw "-DryRun requires -StateDir <folder>: the default state folder holds the live cursor."
    }
    $resolved = [System.IO.Path]::GetFullPath($StateDir).TrimEnd('\', '/')
    foreach ($d in $DefaultStateDirs) {
        if ($resolved -ieq $d.TrimEnd('\', '/')) {
            throw "-DryRun refuses the default state folder '$d' (live cursor). Use another -StateDir."
        }
    }
}
if (-not $DryRun -and $DryRunReview) { throw "-DryRunReview only makes sense with -DryRun." }
$EffectiveStateDir = if ($StateDir) { [System.IO.Path]::GetFullPath($StateDir) } else { $DefaultStateDirs[0] }

# Per-day cycle log (RES-002): everything this cycle prints, plus a timestamped line for an error
# that aborts it. Never print secret values here: config.ps1 only assigns env vars, and no code
# below echoes the PAT or the webhook URL.
function Get-CycleStamp { return [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffZ', [System.Globalization.CultureInfo]::InvariantCulture) }
$CycleLogDir = Join-Path $EffectiveStateDir 'logs'
$CycleLogPath = Join-Path $CycleLogDir ('cycle-{0}.log' -f [datetime]::UtcNow.ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture))
$TranscriptOn = $false
$AccessAlert = $null
try {
    New-Item -ItemType Directory -Path $CycleLogDir -Force | Out-Null
    Start-Transcript -LiteralPath $CycleLogPath -Append | Out-Null
    $TranscriptOn = $true
} catch {
    Write-Warning "No se pudo iniciar el log del ciclo '$CycleLogPath': $($_.Exception.Message)"
}
Write-Host "(info) $(Get-CycleStamp) Inicio del ciclo del monitor '$ProjectName' (pid $PID)" -ForegroundColor Cyan

try {
    $rawIds = @($WorkItemId | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    foreach ($raw in $rawIds) {
        if ($raw -notmatch '^\d+$') { throw "WorkItemId invalido: '$raw' (se esperan IDs numericos separados por coma)" }
    }
    [int[]]$Ids = @($rawIds | ForEach-Object { [int]$_ })

    $NowUtc = if ($Now) {
        [datetime]::Parse($Now, [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal)
    } else { [datetime]::UtcNow }

    $ConfigPsPath = Join-Path $CfgRoot 'config.ps1'
    if (-not (Test-Path $ConfigPsPath)) {
        throw "config.ps1 not found in '$CfgRoot'. Copy config.example.ps1 to config.ps1 and fill it in (never commit it)."
    }
    $ConfigPath = Join-Path $CfgRoot "projects/$ProjectName/config.json"
    if (-not (Test-Path $ConfigPath)) {
        throw "No se encontro projects/$ProjectName/config.json en '$CfgRoot'. Corre src/monitor/setup.ps1 -Project $ProjectName primero."
    }
    . $ConfigPsPath
    # Optional adoOrg/adoProject of config.json win over config.ps1; load.ps1 opens the session.
    . (Join-Path $RepoRoot 'src/lib/project-scope.ps1')
    Set-AdoProjectScope -ConfigPath $ConfigPath
    . (Join-Path $RepoRoot 'src/lib/ado-powershell/load.ps1')
    . (Join-Path $PSScriptRoot 'lib/detection.ps1')
    . (Join-Path $PSScriptRoot 'lib/monitor-cycle.ps1')
    . (Join-Path $PSScriptRoot 'lib/teams-webhook.ps1')
    . (Join-Path $PSScriptRoot 'lib/access-alert.ps1')
    foreach ($lib in 'lib/family-review.ps1', 'lib/family-card.ps1') {
        $libPath = Join-Path $PSScriptRoot $lib
        if (Test-Path -LiteralPath $libPath) {
            . $libPath
        } elseif ($DryRun) {
            Write-Warning "$lib no existe: el dry run sigue, pero sin revision ni tarjeta para las familias."
        } else {
            throw "$lib not found next to the poller."
        }
    }

    # -Encoding UTF8: PS 5.1 reads BOM-less files as Windows-1252 (gotcha 8).
    $Config = Get-Content -Raw -Encoding UTF8 $ConfigPath | ConvertFrom-Json

    $WebhookVar = Get-MonitorWebhookVarName -Config $Config
    if ($DryRun) {
        # Defense in depth: nothing in a dry run (nor a child claude process) can reach the webhook.
        Remove-MonitorWebhookVars
        $WebhookUrl = 'dry-run-no-post'
    } else {
        $WebhookUrl = Resolve-MonitorWebhookUrl -VarName $WebhookVar
    }

    if (-not $env:ADO_ORG -or -not $env:ADO_PROJECT) { throw 'ADO_ORG or ADO_PROJECT is not set. Check config.ps1.' }
    # From here on an access failure can be alerted. Only regular cycles count: whoever runs
    # -WorkItemId sees the error.
    if ($Ids.Count -eq 0) {
        $AccessAlert = @{ StateDir = $EffectiveStateDir; Now = $NowUtc; WebhookUrl = $WebhookUrl }
        if ($DryRun) { $AccessAlert.DryRunDir = Join-Path $EffectiveStateDir 'dry-run-cards' }
    }
    function Reset-AccessAlert {
        if (-not $AccessAlert) { return }
        try { Clear-MonitorAccessFailure -StateDir $AccessAlert.StateDir }
        catch { Write-Warning "No se pudo borrar el registro de fallos de acceso: $($_.Exception.Message)" }
    }
    # load.ps1 leaves the variable unset (StrictMode would throw) when it cannot open the session.
    if (-not (Get-Variable -Name AdoSession -ValueOnly -ErrorAction SilentlyContinue)) { throw (Get-MonitorSessionErrorMessage) }

    function Get-ConfigValue([string]$Name, $Default) {
        $p = $Config.PSObject.Properties[$Name]
        if ($p -and $null -ne $p.Value -and "$($p.Value)" -ne '') { return $p.Value }
        return $Default
    }

    $AreaPath = Get-ConfigValue 'areaPath' $null
    $WorkItemTypes = @(Get-ConfigValue 'workItemTypes' @())
    if (-not $AreaPath) { throw "config.json no tiene 'areaPath' definido." }
    if ($WorkItemTypes.Count -eq 0) { throw "config.json no tiene 'workItemTypes' definido." }
    $Lookback = if ($InitialLookbackDays) { [int]$InitialLookbackDays } else { [int](Get-ConfigValue 'initialLookbackDays' 7) }
    $Quiet = if ($null -ne $QuietPeriodMinutes) { [int]$QuietPeriodMinutes } else { [int](Get-ConfigValue 'quietPeriodMinutes' 30) }
    $MaxFam = if ($null -ne $MaxFamiliesPerCycle) { [int]$MaxFamiliesPerCycle } else { [int](Get-ConfigValue 'maxFamiliesPerCycle' 3) }
    $ReviewTimeout = [int](Get-ConfigValue 'reviewTimeoutMinutes' 0)
    $IncludeRoot = [bool]$IncludeProjectRootArea -or ([string](Get-ConfigValue 'includeProjectRootArea' 'false') -eq 'True')
    [int[]]$RootIds = @(Get-MonitorRootWorkItemIds -Config $Config)
    $BudgetUsd = Get-MonitorMonthlyBudget -Config $Config
    if ($Quiet -lt 0) { throw "quietPeriodMinutes debe ser >= 0." }
    if ($MaxFam -lt 1) { throw "maxFamiliesPerCycle debe ser >= 1." }

    New-Item -ItemType Directory -Path $EffectiveStateDir -Force | Out-Null

    #region -- ADO reads (injected into the cycle) --

    $AdoArgs = @{ Org = $AdoSession.Org; Project = $AdoSession.Project; ApiV = $AdoSession.ApiV; Headers = $AdoSession.Headers }

    function Get-MonitorItemsBatched([int[]]$BatchIds) {
        # workitemsbatch accepts at most 200 IDs per call.
        $all = New-Object System.Collections.Generic.List[object]
        for ($i = 0; $i -lt $BatchIds.Count; $i += 200) {
            $chunk = @($BatchIds[$i..([Math]::Min($i + 199, $BatchIds.Count - 1))])
            foreach ($w in @(Get-AdoWorkItemsBatch -Ids $chunk @AdoArgs)) { $all.Add($w) }
        }
        return $all.ToArray()
    }

    function Get-MonitorScopeIds {
        # IDs under the configured roots. Runs every cycle, so a wrong root aborts even a quiet one.
        $body = @{ ids = $RootIds; errorPolicy = 'omit'; fields = @('System.Id') } | ConvertTo-Json -Depth 5
        $r = Invoke-AdoRequest -Method POST -Uri "$(Get-AdoBaseUrl $AdoSession.Org)/_apis/wit/workitemsbatch?api-version=$($AdoSession.ApiV)" -Body $body -ContentType 'application/json' -Headers $AdoSession.Headers
        Assert-MonitorRootsExist -RootIds $RootIds -RawItems @($r.value)
        # No $top: a truncated scope would silently drop changes.
        $body = @{ query = (Get-MonitorDescendantsQuery -RootIds $RootIds) } | ConvertTo-Json
        $r = Invoke-AdoRequest -Method POST -Uri "$(Get-AdoBaseUrl $AdoSession.Org)/$($AdoSession.Project)/_apis/wit/wiql?api-version=$($AdoSession.ApiV)" -Body $body -ContentType 'application/json' -Headers $AdoSession.Headers
        $ids = @(Get-MonitorLinkTargetIds -Response $r | Select-Object -Unique)
        $below = @($ids | Where-Object { $RootIds -notcontains $_ }).Count
        Write-Host "(info) Alcance limitado a [$($RootIds -join ',')]: $below descendiente(s)." -ForegroundColor Cyan
        if ($below -eq 0) { Write-Warning "Los rootWorkItemIds configurados no tienen descendientes: no se va a detectar ningun cambio." }
        return $ids
    }

    $AcDefaults = @{}
    $StateCategories = @{}
    $AdoDeps = @{
        QueryChanged = {
            param([datetime]$SinceUtc)
            # Test $RootIds, never $scopeIds: an empty scope must filter everything out, not nothing.
            $scopeIds = @(if ($RootIds.Count -gt 0) { Get-MonitorScopeIds })
            # WIQL date literals only accept day granularity (gotcha 2): filter by date one day wider
            # than needed (timezone of the literal) and the cycle applies the exact cut in .NET.
            $day = $SinceUtc.AddDays(-1).ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
            $typesClause = ($WorkItemTypes | ForEach-Object { "'" + ($_ -replace "'", "''") + "'" }) -join ', '
            $areaClause = "[System.AreaPath] UNDER '$($AreaPath -replace "'", "''")'"
            if ($IncludeRoot) {
                # Exact project root only (not UNDER it): items left at the root are probably
                # misclassified members of this scope.
                $areaClause = "($areaClause OR [System.AreaPath] = '$($AdoSession.Project -replace "'", "''")')"
            }
            $query = @"
SELECT [System.Id]
FROM WorkItems
WHERE [System.TeamProject] = '$($AdoSession.Project -replace "'", "''")'
AND $areaClause
AND [System.WorkItemType] IN ($typesClause)
AND [System.ChangedDate] >= '$day'
ORDER BY [System.ChangedDate] ASC
"@
            # With roots the cursor only advances on changes under them, so the window can span many
            # unrelated changes: use the WIQL maximum (only IDs travel, they are filtered below).
            $WiqlTop = if ($RootIds.Count -gt 0) { 19999 } else { 2000 }
            $uri = "$(Get-AdoBaseUrl $AdoSession.Org)/$($AdoSession.Project)/_apis/wit/wiql?`$top=$WiqlTop&api-version=$($AdoSession.ApiV)"
            $r = Invoke-AdoRequest -Method POST -Uri $uri -Body (@{ query = $query } | ConvertTo-Json) -ContentType 'application/json' -Headers $AdoSession.Headers
            $wiqlIds = @(if ($r.PSObject.Properties['workItems'] -and $r.workItems) { $r.workItems | ForEach-Object { [int]$_.id } })
            if ($wiqlIds.Count -ge $WiqlTop) {
                Write-Warning "La consulta WIQL devolvio exactamente el tope ($WiqlTop) -- puede haber items adicionales truncados silenciosamente. Considera correr el poller con mas frecuencia o subir `$WiqlTop."
            }
            if ($RootIds.Count -gt 0) { $wiqlIds = @(Select-MonitorIdsInScope -Ids $wiqlIds -ScopeIds $scopeIds) }
            if ($wiqlIds.Count -eq 0) { return @() }
            return Get-MonitorItemsBatched $wiqlIds
        }
        GetItems = {
            param([int[]]$ItemIds)
            if (-not $ItemIds -or $ItemIds.Count -eq 0) { return @() }
            return Get-MonitorItemsBatched $ItemIds
        }
        GetAcDefault = {
            param([string]$Type)
            # Process default of the AC field, fetched from the type definition, never hardcoded
            # (gotcha 5). Types without the field (Task) give $null.
            if ($AcDefaults.ContainsKey($Type)) { return $AcDefaults[$Type] }
            $uri = "$(Get-AdoBaseUrl $AdoSession.Org)/$($AdoSession.Project)/_apis/wit/workitemtypes/$([uri]::EscapeDataString($Type))/fields?api-version=7.1"
            $fields = @((Invoke-AdoGet -Uri $uri -Headers $AdoSession.Headers).value)
            $ac = @($fields | Where-Object { $_.referenceName -eq 'Microsoft.VSTS.Common.AcceptanceCriteria' })
            $default = $null
            if ($ac.Count -gt 0 -and $ac[0].PSObject.Properties['defaultValue']) { $default = $ac[0].defaultValue }
            $AcDefaults[$Type] = $default
            return $default
        }
        GetItemsAsOf = {
            param([int[]]$ItemIds, [datetime]$AsOfUtc)
            # Read-only workitemsbatch POST with asOf (content at the baseline instant, REL-002).
            # errorPolicy omit: items that did not exist then come back as null and are dropped;
            # items that were outside the scope (area/type/project) then are dropped too.
            if (-not $ItemIds -or $ItemIds.Count -eq 0) { return @() }
            $uri = "$(Get-AdoBaseUrl $AdoSession.Org)/$($AdoSession.Project)/_apis/wit/workitemsbatch?api-version=$($AdoSession.ApiV)"
            $asOfText = Format-MonitorUtc $AsOfUtc
            $all = New-Object System.Collections.Generic.List[object]
            for ($i = 0; $i -lt $ItemIds.Count; $i += 200) {
                $chunk = @($ItemIds[$i..([Math]::Min($i + 199, $ItemIds.Count - 1))])
                $body = @{ ids = $chunk; asOf = $asOfText; errorPolicy = 'omit' } | ConvertTo-Json -Depth 5
                $r = Invoke-AdoRequest -Method POST -Uri $uri -Body $body -ContentType 'application/json' -Headers $AdoSession.Headers
                foreach ($w in @($r.value)) {
                    if ($null -eq $w -or -not $w.PSObject.Properties['fields']) { continue }
                    if (Test-MonitorItemInScope -Fields $w.fields -AreaPath $AreaPath -ProjectName $AdoSession.Project `
                            -WorkItemTypes $WorkItemTypes -IncludeProjectRoot:$IncludeRoot) {
                        $all.Add($w)
                    }
                }
            }
            return $all.ToArray()
        }
        GetFamilyStatus = {
            param([int[]]$ItemIds)
            # errorPolicy omit: a deleted item comes back as null instead of failing the batch.
            $uri = "$(Get-AdoBaseUrl $AdoSession.Org)/_apis/wit/workitemsbatch?api-version=$($AdoSession.ApiV)"
            for ($i = 0; $i -lt $ItemIds.Count; $i += 200) {
                $chunk = @($ItemIds[$i..([Math]::Min($i + 199, $ItemIds.Count - 1))])
                $body = @{ ids = $chunk; errorPolicy = 'omit'; fields = @('System.State', 'System.WorkItemType', 'System.TeamProject') } | ConvertTo-Json -Depth 5
                $r = Invoke-AdoRequest -Method POST -Uri $uri -Body $body -ContentType 'application/json' -Headers $AdoSession.Headers
                foreach ($w in @($r.value)) {
                    if ($null -eq $w -or -not $w.PSObject.Properties['fields']) { continue }
                    $type = [string]$w.fields.'System.WorkItemType'; $team = [string]$w.fields.'System.TeamProject'; $st = [string]$w.fields.'System.State'
                    $key = "$team|$type"
                    if (-not $StateCategories.ContainsKey($key)) {
                        $sUri = "$(Get-AdoBaseUrl $AdoSession.Org)/$([uri]::EscapeDataString($team))/_apis/wit/workitemtypes/$([uri]::EscapeDataString($type))/states?api-version=7.1"
                        $map = @{}
                        foreach ($d in @((Invoke-AdoGet -Uri $sUri -Headers $AdoSession.Headers).value)) { $map[[string]$d.name] = [string]$d.category }
                        $StateCategories[$key] = $map
                    }
                    [pscustomobject]@{ Id = [int]$w.id; State = $st; Category = $StateCategories[$key][$st] }
                }
            }
            # Last ADO read before the reviews: a cycle killed during a long one must not keep the count.
            Reset-AccessAlert
        }
    }

    #endregion

    $ReviewOpts = @{
        RepoRoot = $RepoRoot; Project = $ProjectName; LogDir = (Join-Path $EffectiveStateDir 'logs')
        DryRun = [bool]$DryRun; DryRunReview = [bool]$DryRunReview
    }
    if ($ReviewTimeout -gt 0) { $ReviewOpts.TimeoutMinutes = $ReviewTimeout }
    $CardOpts = @{ Org = $AdoSession.Org; AdoProject = $AdoSession.Project; WebhookUrl = $WebhookUrl }
    if ($DryRun) { $CardOpts.DryRunDir = Join-Path $EffectiveStateDir 'dry-run-cards' }

    $mode = if ($DryRun) { 'DRY RUN (sin Teams)' } else { 'normal' }
    Write-Host "(info) Monitor '$ProjectName' modo $mode; estado en $EffectiveStateDir; quiet=$Quiet min; tope=$MaxFam familias/ciclo; raiz del proyecto incluida=$IncludeRoot$(if ($BudgetUsd -gt 0) { "; presupuesto mensual=USD $(Format-MonitorUsd $BudgetUsd)" })" -ForegroundColor Cyan

    $summary = Invoke-MonitorRun -StateDir $EffectiveStateDir -Now $NowUtc -QuietMinutes $Quiet -MaxFamilies $MaxFam `
        -LookbackDays $Lookback -Ado $AdoDeps -Review $ReviewOpts -Card $CardOpts -ExplicitIds $Ids -MonthlyBudgetUsd $BudgetUsd

    if (-not $summary.Skipped) { Reset-AccessAlert }

    $budgetText = ''
    if ($BudgetUsd -gt 0 -and $summary.Budget) {
        $budgetText = ' budget={0}/{1} month={2} waiting={3}' -f (Format-MonitorUsd $summary.Budget.SpentUsd), (Format-MonitorUsd $BudgetUsd), $summary.Budget.Month, $summary.Budget.Waiting
    }

    Write-Host (("(summary) skipped={0} baseline={1} detected=[{2}] families=[{3}] reviewed=[{4}] deferred={5} pending=[{6}] closed=[{7}]" -f `
            $summary.Skipped, $summary.Baseline, ($summary.Detected -join ','), ($summary.Families -join ','),
        ($summary.Reviewed -join ','), $summary.Deferred, ($summary.Pending -join ','), ($summary.Closed -join ',')) + $budgetText)
} catch {
    $cycleFailure = $_
    $cycleError = "(error) $(Get-CycleStamp) Ciclo abortado: $($cycleFailure.Exception.Message)"
    Write-Host $cycleError -ForegroundColor Red
    if (-not $TranscriptOn) {
        try { [System.IO.File]::AppendAllText($CycleLogPath, $cycleError + "`r`n", [System.Text.UTF8Encoding]::new($false)) } catch { }
    }
    # Best effort: nothing here may hide the original error.
    if ($AccessAlert) {
        try {
            $failureText = [string]$cycleFailure.Exception.Message
            if (Test-MonitorAccessFailure -Message $failureText) {
                Register-MonitorAccessFailure -StateDir $AccessAlert.StateDir -Now $AccessAlert.Now -Send {
                    param($Info)
                    $sp = @{ WebhookUrl = $AccessAlert.WebhookUrl }
                    if ($AccessAlert.ContainsKey('DryRunDir')) { $sp.DryRunDir = $AccessAlert.DryRunDir }
                    $sp.Card = New-AccessAlertCard -ProjectName $ProjectName -Machine ([Environment]::MachineName) -Org $env:ADO_ORG `
                        -Since $Info.Since -Failures $Info.Failures -Reason (Get-MonitorAccessFailureReason -Message $failureText)
                    Send-FamilyCard @sp | Out-Null
                    Write-Host "(info) Aviso de acceso a ADO generado ($($Info.Failures) ciclos fallidos seguidos)." -ForegroundColor Yellow
                }
            }
        } catch {
            Write-Warning "Aviso de acceso a ADO no enviado (se reintenta en el proximo ciclo): $($_.Exception.Message)" -WarningAction Continue
        }
    }
    throw $cycleFailure
} finally {
    if ($TranscriptOn) { try { Stop-Transcript | Out-Null } catch { } }
}
