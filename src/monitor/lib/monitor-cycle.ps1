<#
.SYNOPSIS
  One monitor cycle: lock -> load state -> query changed items -> hash -> update pending ->
  pick due families (cap) -> review + card per family -> save state after each family -> unlock.

.NOTES
  Requires detection.ps1 and, at call time, Invoke-FamilyReview / New-FamilyCard /
  New-BudgetCard / Send-FamilyCard (src/monitor/lib/family-review.ps1 and family-card.ps1).
  ADO access is injected as scriptblocks in -Ado so the cycle is testable without network:
    QueryChanged : param([datetime]$SinceUtc) -> raw work items ({id, fields}) changed since then
    GetItems     : param([int[]]$Ids)         -> raw work items for those IDs (parents, -WorkItemId)
    GetAcDefault : param([string]$Type)       -> process default of the AC field for that type, or $null
    GetItemsAsOf : param([int[]]$Ids, [datetime]$AsOfUtc) -> raw work items as they were at that
                   instant, ONLY those that existed and were in the monitored scope then
    GetFamilyStatus : param([int[]]$Ids) -> {Id, State, Category} per family root that still
                   exists. Category is the ADO state category (Proposed, InProgress, Resolved,
                   Completed, Removed) or $null when unknown; a missing ID was deleted.
  Pure ASCII on purpose (Windows PowerShell 5.1).
#>

function Get-MonitorCursorOverlapMinutes { return 10 }

function Resolve-MonitorItems {
    # Raw items -> monitor records with FamilyId and FamilyTitle. Parents that were not fetched are
    # fetched in one batch so the parent TYPE is verified, never assumed.
    param(
        [object[]]$RawItems = @(),
        [Parameter(Mandatory)][hashtable]$Ado,
        [Parameter(Mandatory)][hashtable]$AcCache
    )
    $items = New-Object System.Collections.Generic.List[object]
    $known = @{}
    foreach ($raw in $RawItems) {
        $type = [string](Get-MonitorField $raw.fields 'System.WorkItemType')
        if (-not $AcCache.ContainsKey($type)) { $AcCache[$type] = & $Ado.GetAcDefault $type }
        $it = ConvertTo-MonitorItem -Raw $raw -AcDefault $AcCache[$type]
        $items.Add($it)
        $known[[int]$it.Id] = @{ Type = $it.Type; Title = $it.Title }
    }
    $missing = @($items | Where-Object { $null -ne $_.ParentId -and -not $known.ContainsKey([int]$_.ParentId) } |
        ForEach-Object { [int]$_.ParentId } | Sort-Object -Unique)
    if ($missing.Count -gt 0) {
        foreach ($p in @(& $Ado.GetItems $missing)) {
            $known[[int]$p.id] = @{
                Type  = [string](Get-MonitorField $p.fields 'System.WorkItemType')
                Title = [string](Get-MonitorField $p.fields 'System.Title')
            }
        }
    }
    $parentTypes = @{}
    foreach ($k in $known.Keys) { $parentTypes[$k] = $known[$k].Type }
    foreach ($it in $items) {
        $fam = Resolve-MonitorFamilyId -Item $it -ParentTypes $parentTypes
        $famTitle = if ($known.ContainsKey($fam)) { $known[$fam].Title } else { $it.Title }
        $it | Add-Member -NotePropertyName FamilyId -NotePropertyValue $fam -Force
        $it | Add-Member -NotePropertyName FamilyTitle -NotePropertyValue $famTitle -Force
    }
    return $items.ToArray()
}

function Initialize-MonitorBaselineHashes {
    # Items unknown to the state but created before state.baselineAt were outside the first
    # window, not new: seed their stored hash with the content they had at baselineAt, so only a
    # real content change since then counts (REL-002). Items that did not exist or were out of
    # scope at baselineAt (moved into the area) stay unknown and count as changed. Items without
    # CreatedDate or created after baselineAt keep counting as new. Returns the seeded IDs.
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [object[]]$Items = @(),
        [Parameter(Mandatory)][hashtable]$Ado,
        [Parameter(Mandatory)][hashtable]$AcCache
    )
    $baselineAt = $null
    if ($State.ContainsKey('baselineAt')) { $baselineAt = ConvertTo-MonitorUtc $State.baselineAt }
    if ($null -eq $baselineAt) { return @() }
    $cands = @($Items | Where-Object {
            -not $State.items.ContainsKey([string]$_.Id) -and $null -ne $_.CreatedDate -and $_.CreatedDate -lt $baselineAt
        })
    if ($cands.Count -eq 0) { return @() }
    if (-not $Ado.ContainsKey('GetItemsAsOf') -or -not $Ado.GetItemsAsOf) {
        Write-Warning "Sin GetItemsAsOf: $($cands.Count) item(s) anteriores a la linea base se tratan como nuevos."
        return @()
    }
    $byId = @{}
    foreach ($c in $cands) { $byId[[int]$c.Id] = $c }
    $seeded = New-Object System.Collections.Generic.List[int]
    foreach ($raw in @(& $Ado.GetItemsAsOf ([int[]]@($byId.Keys)) $baselineAt)) {
        if ($null -eq $raw) { continue }
        $id = [int]$raw.id
        if (-not $byId.ContainsKey($id)) { continue }
        $type = [string](Get-MonitorField $raw.fields 'System.WorkItemType')
        if (-not $AcCache.ContainsKey($type)) { $AcCache[$type] = & $Ado.GetAcDefault $type }
        $old = ConvertTo-MonitorItem -Raw $raw -AcDefault $AcCache[$type]
        $State.items[[string]$id] = @{
            hash        = $old.Hash
            changedDate = (Format-MonitorUtc $old.ChangedDate)
            familyId    = [int]$byId[$id].FamilyId
        }
        $seeded.Add($id)
    }
    return $seeded.ToArray()
}

function Send-MonitorFamilyCard {
    # Builds and sends the card of one family result. Never throws.
    param(
        [Parameter(Mandatory)]$Result,
        [string]$FamilyTitle,
        [Parameter(Mandatory)][hashtable]$Card
    )
    $familyId = [int](Get-MonitorField $Result 'FamilyId')
    $cardPath = $null; $cardError = $null; $cardSent = $false; $cardJson = $null
    try {
        $c = New-FamilyCard -Result $Result -FamilyTitle $FamilyTitle -Org $Card.Org -AdoProject $Card.AdoProject
        # Kept so an undelivered card can be resent as is by the next cycles.
        $cardJson = $c | ConvertTo-Json -Depth 20 -Compress
        $sp = @{ Card = $c; WebhookUrl = $Card.WebhookUrl }
        if ($Card.ContainsKey('DryRunDir') -and $Card.DryRunDir) { $sp.DryRunDir = $Card.DryRunDir }
        $cardPath = Send-FamilyCard @sp
        $cardSent = $true
    } catch {
        $cardError = $_.Exception.Message
        Write-Warning "Tarjeta de la familia $familyId no enviada: $cardError"
    }
    return [pscustomobject]@{ CardPath = $cardPath; CardSent = $cardSent; CardError = $cardError; CardJson = $cardJson }
}

function Get-MonitorCardMaxAttempts { return 3 }

function Send-MonitorPendingCards {
    # Retries the DELIVERY of cards that failed in earlier cycles (never the review). Up to
    # Get-MonitorCardMaxAttempts attempts in total per card; then a clear error line and the entry
    # stays in state flagged cardError = true. Saves the state after each attempt. Delivery errors
    # never throw.
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$StatePath,
        [Parameter(Mandatory)][hashtable]$Card
    )
    if (-not $State.ContainsKey('pendingCards') -or $null -eq $State.pendingCards) { return }
    $max = Get-MonitorCardMaxAttempts
    foreach ($key in @($State.pendingCards.Keys | Sort-Object)) {
        $e = $State.pendingCards[$key]
        if ([bool](Get-MonitorField $e 'cardError')) { continue }
        $attempts = [int](Get-MonitorField $e 'attempts')
        if ($attempts -ge $max) { $e.cardError = $true; continue }
        $sp = @{ CardJson = [string](Get-MonitorField $e 'cardJson'); WebhookUrl = $Card.WebhookUrl }
        if ($Card.ContainsKey('DryRunDir') -and $Card.DryRunDir) { $sp.DryRunDir = $Card.DryRunDir }
        $stamp = Format-MonitorUtc ([datetime]::UtcNow)
        try {
            Send-FamilyCard @sp | Out-Null
            $State.pendingCards.Remove($key)
            if ($State.lastRuns.ContainsKey($key)) {
                $State.lastRuns[$key].cardSent = $true
                $State.lastRuns[$key].cardError = $null
            }
            Write-Host "(ok) Tarjeta pendiente de la familia $key entregada (intento $($attempts + 1))." -ForegroundColor Green
        } catch {
            $msg = $_.Exception.Message
            $e.attempts = $attempts + 1
            $e.lastAttemptAt = $stamp
            $e.lastError = $msg
            if ($e.attempts -ge $max) {
                $e.cardError = $true
                Write-Host "(error) $stamp Tarjeta de la familia $key no entregada tras $max intentos; se deja de reintentar (queda en pendingCards con cardError): $msg" -ForegroundColor Red
            } else {
                Write-Warning "Tarjeta pendiente de la familia $key no entregada (intento $($e.attempts) de $max): $msg"
            }
        }
        Save-MonitorState -State $State -Path $StatePath
    }
}

function Test-MonitorProcessIdentity {
    # True when ProcessId is alive AND started within 2 s of StartedAt (guards against PID reuse).
    # Without a recorded start time the identity cannot be proven: false (never kill blindly).
    param([int]$ProcessId, $StartedAt)
    if ($ProcessId -le 0 -or $null -eq $StartedAt) { return $false }
    $proc = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if (-not $proc) { return $false }
    try {
        $diff = [Math]::Abs(($proc.StartTime.ToUniversalTime() - (ConvertTo-MonitorUtc $StartedAt)).TotalSeconds)
        return ($diff -le 2)
    } catch {
        return $false
    }
}

function Stop-MonitorProcessTree {
    param([Parameter(Mandatory)][int]$ProcessId)
    try {
        & taskkill.exe /PID $ProcessId /T /F 2>&1 | Out-Null
    } catch {
        try { Stop-Process -Id $ProcessId -Force -ErrorAction SilentlyContinue } catch { }
    }
}

function Start-MonitorFamilyMarker {
    # Records state.inProgress for the family about to be reviewed, saves the state and returns the
    # -OnStarted callback that adds the child claude PID + start time once the process exists.
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$StatePath,
        [Parameter(Mandatory)][int]$FamilyId,
        [string]$Title,
        [Parameter(Mandatory)]$Now,
        [switch]$KeepPending
    )
    $pollerStart = $null
    try { $pollerStart = Format-MonitorUtc ((Get-Process -Id $PID).StartTime) } catch { $pollerStart = $null }
    $State.inProgress = @{
        familyId        = $FamilyId
        title           = $Title
        startedAt       = (Format-MonitorUtc ([datetime]::UtcNow))
        cycleNow        = (Format-MonitorUtc $Now)
        pollerPid       = $PID
        pollerStartedAt = $pollerStart
        childPid        = $null
        childStartedAt  = $null
        keepPending     = [bool]$KeepPending
    }
    Save-MonitorState -State $State -Path $StatePath
    # Closure: command objects instead of names, so it resolves from any caller scope.
    $ctxState = $State; $ctxPath = $StatePath
    $saveCmd = Get-Command -Name Save-MonitorState -CommandType Function
    return {
        param([int]$ChildPid, $ChildStartedAt)
        $ctxState.inProgress.childPid = $ChildPid
        if ($ChildStartedAt -is [datetime]) {
            $ctxState.inProgress.childStartedAt = $ChildStartedAt.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ', [System.Globalization.CultureInfo]::InvariantCulture)
        }
        & $saveCmd -State $ctxState -Path $ctxPath
    }.GetNewClosure()
}

function Resolve-MonitorInterruptedFamily {
    # A marker left by a previous cycle means that cycle was killed mid-review: kill the orphan
    # claude tree (identity verified), record the family as failed, send ONE failure card and take
    # it out of pending (no retry until a new content change). Returns the family id or $null.
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$StatePath,
        [Parameter(Mandatory)]$Now,
        [Parameter(Mandatory)][hashtable]$Card
    )
    if (-not $State.ContainsKey('inProgress') -or $null -eq $State.inProgress) { return $null }
    $m = $State.inProgress
    $famId = [int](Get-MonitorField $m 'familyId')
    $childPid = 0
    [void][int]::TryParse([string](Get-MonitorField $m 'childPid'), [ref]$childPid)
    $childStart = $null
    try { $childStart = ConvertTo-MonitorUtc (Get-MonitorField $m 'childStartedAt') } catch { $childStart = $null }
    if ($childPid -gt 0) {
        if (Test-MonitorProcessIdentity -ProcessId $childPid -StartedAt $childStart) {
            Write-Warning "Proceso huerfano de la revision de la familia $famId (pid $childPid) sigue vivo: se mata su arbol."
            Stop-MonitorProcessTree -ProcessId $childPid
        }
    }
    Write-Host ("(error) La revision de la familia {0} (iniciada {1} por el poller pid {2}) quedo interrumpida: el ciclo fue terminado. Se registra como fallida." -f `
            $famId, (Get-MonitorField $m 'startedAt'), (Get-MonitorField $m 'pollerPid')) -ForegroundColor Red
    $result = [pscustomobject]@{
        FamilyId = $famId; Status = 'failed'; Verdict = $null; FolderPath = $null
        OpenQuestions = @(); Error = 'interrupted (cycle killed)'; LogPath = $null
    }
    $c = Send-MonitorFamilyCard -Result $result -FamilyTitle ([string](Get-MonitorField $m 'title')) -Card $Card
    # Charged to the month of the killed cycle.
    $ranAt = Get-MonitorField $m 'cycleNow'
    Add-MonitorSpend -State $State -Result $result -At $(if ($ranAt) { $ranAt } else { $Now }) -ChildPid $childPid
    Set-MonitorFamilyOutcome -State $State -FamilyId $famId -Result $result -Now $Now -CardSent $c.CardSent -CardError $c.CardError -CardJson $c.CardJson `
        -KeepPending:([bool](Get-MonitorField $m 'keepPending'))
    $State.inProgress = $null
    Save-MonitorState -State $State -Path $StatePath
    return $famId
}

function Invoke-MonitorFamily {
    # Review one family and publish exactly one card for it (result or failure card).
    # Never throws: review and card errors are captured in the returned object.
    param(
        [Parameter(Mandatory)][int]$FamilyId,
        [string]$FamilyTitle,
        [Parameter(Mandatory)][hashtable]$Review,
        [Parameter(Mandatory)][hashtable]$Card,
        [scriptblock]$OnStarted
    )
    $result = $null
    $dryRun = [bool]$Review['DryRun']
    if ($dryRun -and -not [bool]$Review['DryRunReview']) {
        $result = [pscustomobject]@{
            FamilyId = $FamilyId; Status = 'dry-run'; Verdict = $null; FolderPath = $null
            OpenQuestions = @(); Error = $null; LogPath = $null
        }
    } else {
        $p = @{ RepoRoot = $Review.RepoRoot; Project = $Review.Project; FamilyId = $FamilyId }
        foreach ($k in 'ClaudeExe', 'TimeoutMinutes', 'LogDir') {
            if ($Review.ContainsKey($k) -and $Review[$k]) { $p[$k] = $Review[$k] }
        }
        if ($OnStarted) { $p.OnStarted = $OnStarted }
        $err = 'Invoke-FamilyReview no devolvio resultado.'
        try {
            $result = Invoke-FamilyReview @p
        } catch {
            $result = $null
            $err = "Invoke-FamilyReview lanzo una excepcion: $($_.Exception.Message)"
        }
        if ($null -eq $result) {
            $result = [pscustomobject]@{
                FamilyId = $FamilyId; Status = 'failed'; Verdict = $null; FolderPath = $null
                OpenQuestions = @(); Error = $err; LogPath = $null
            }
        }
    }

    $c = Send-MonitorFamilyCard -Result $result -FamilyTitle $FamilyTitle -Card $Card
    return [pscustomobject]@{ FamilyId = $FamilyId; Result = $result; CardPath = $c.CardPath; CardSent = $c.CardSent; CardError = $c.CardError; CardJson = $c.CardJson }
}

function Remove-MonitorClosedFamilies {
    # Drops from pending the due families that are finished or gone, so no review is spent on them.
    # Runs before the per-cycle cap. Returns the dropped IDs. An unknown category is reviewed.
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [object[]]$Due = @(),
        [Parameter(Mandatory)][hashtable]$Ado
    )
    if ($Due.Count -eq 0) { return @() }
    $status = @{}
    foreach ($s in @(& $Ado.GetFamilyStatus ([int[]]@($Due | ForEach-Object { $_.FamilyId })))) { $status[[int]$s.Id] = $s }
    foreach ($f in $Due) {
        $s = $status[[int]$f.FamilyId]
        if ($null -ne $s -and $s.Category -notin 'Completed', 'Removed') { continue }
        $reason = if ($null -eq $s) { 'ya no existe en ADO' } else { "estado $($s.State)" }
        Write-Host "(info) Familia $($f.FamilyId) '$($f.Title)' omitida: $reason." -ForegroundColor Yellow
        $State.pending.Remove([string]$f.FamilyId)
        $f.FamilyId
    }
}

function Send-MonitorBudgetNotice {
    # One Teams notice per month and limit. Recorded only once delivered, so a failed delivery is
    # retried by the next blocked cycle. A delivery error never throws.
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$StatePath,
        [Parameter(Mandatory)]$Budget,
        [Parameter(Mandatory)][string]$ProjectName,
        [Parameter(Mandatory)][hashtable]$Card
    )
    # G29 drops trailing zeros: 100 and 100.0 are the same limit.
    $key = '{0}|{1}' -f $Budget.Month, $Budget.LimitUsd.ToString('G29', [System.Globalization.CultureInfo]::InvariantCulture)
    if ($State.budgetNotices.ContainsKey($key)) { return }
    try {
        $sp = @{ WebhookUrl = $Card.WebhookUrl }
        $sp.Card = New-BudgetCard -ProjectName $ProjectName -Month $Budget.Month -SpentUsd $Budget.SpentUsd -LimitUsd $Budget.LimitUsd -Waiting $Budget.Waiting
        if ($Card.ContainsKey('DryRunDir') -and $Card.DryRunDir) { $sp.DryRunDir = $Card.DryRunDir }
        Send-FamilyCard @sp | Out-Null
    } catch {
        Write-Warning "Aviso de presupuesto no enviado (se reintenta en el proximo ciclo): $($_.Exception.Message)"
        return
    }
    $State.budgetNotices[$key] = Format-MonitorUtc ([datetime]::UtcNow)
    Save-MonitorState -State $State -Path $StatePath
}

function Invoke-MonitorRun {
    param(
        [Parameter(Mandatory)][string]$StateDir,
        [Parameter(Mandatory)]$Now,
        [int]$QuietMinutes = 30,
        [int]$MaxFamilies = 3,
        [int]$LookbackDays = 7,
        [Parameter(Mandatory)][hashtable]$Ado,
        [Parameter(Mandatory)][hashtable]$Review,
        [Parameter(Mandatory)][hashtable]$Card,
        [int[]]$ExplicitIds = @(),
        # USD per UTC month; 0 = no limit. Checked before each review, so one review may overshoot it.
        [decimal]$MonthlyBudgetUsd = 0
    )
    $nowUtc = ConvertTo-MonitorUtc $Now
    $statePath  = Join-Path $StateDir 'monitor-state.json'
    $lockPath   = Join-Path $StateDir 'monitor.lock'
    $legacyPath = Join-Path $StateDir 'cursor.json'
    $summary = [pscustomobject]@{
        Skipped = $null; Baseline = $false; Since = $null; Detected = @(); Families = @()
        Reviewed = @(); Cards = @(); Deferred = 0; Pending = @(); Interrupted = @(); Closed = @(); Budget = $null
    }

    $lock = Enter-MonitorLock -Path $lockPath
    if (-not $lock.Acquired) {
        Write-Host "(info) Hay un ciclo en curso (lock '$lockPath', pid $($lock.OwnerPid)). No se hace nada." -ForegroundColor Yellow
        $summary.Skipped = 'locked'
        return $summary
    }
    try {
        $state = Read-MonitorState -Path $statePath
        $stateExisted = ($null -ne $state)
        if (-not $stateExisted) {
            $state = New-MonitorState -Now $nowUtc
            if ((Test-Path -LiteralPath $legacyPath) -and $ExplicitIds.Count -eq 0) {
                $summary.Baseline = $true
                Write-Host "(info) Sin monitor-state.json y con cursor.json legado: este ciclo solo registra hashes base (linea base), no encola revisiones." -ForegroundColor Cyan
            }
        }
        if ($stateExisted) {
            # Retry undelivered cards first, so a card that fails during the recovery below does
            # not spend a second attempt in the same cycle.
            Send-MonitorPendingCards -State $state -StatePath $statePath -Card $Card
            $interrupted = Resolve-MonitorInterruptedFamily -State $state -StatePath $statePath -Now $nowUtc -Card $Card
            if ($null -ne $interrupted) { $summary.Interrupted = @($interrupted) }
        }
        $acCache = @{}
        $summary.Budget = Get-MonitorBudgetStatus -State $state -Now $nowUtc -LimitUsd $MonthlyBudgetUsd

        if ($ExplicitIds.Count -gt 0) {
            # Explicit IDs: families due immediately; cursor, items and pending untouched.
            $raw = @(& $Ado.GetItems $ExplicitIds)
            if ($raw.Count -eq 0) { Write-Warning "No se encontro ninguno de los work items pedidos: $($ExplicitIds -join ', ')"; return $summary }
            $items = @(Resolve-MonitorItems -RawItems $raw -Ado $Ado -AcCache $acCache)
            $fams = @($items | Group-Object -Property FamilyId | ForEach-Object {
                    [pscustomobject]@{ FamilyId = [int]$_.Name; Title = ($_.Group | Select-Object -First 1).FamilyTitle }
                })
            $summary.Families = @($fams | ForEach-Object { $_.FamilyId })
            if ($summary.Budget.Reached) {
                Write-Warning "Presupuesto de $($summary.Budget.Month) alcanzado (USD $(Format-MonitorUsd $summary.Budget.SpentUsd) de $(Format-MonitorUsd $MonthlyBudgetUsd)): la revision pedida explicitamente se ejecuta igual."
            }
            foreach ($f in $fams) {
                Write-Host "(info) Revisando familia $($f.FamilyId) (pedida explicitamente)" -ForegroundColor Cyan
                # Record marker/outcome only in an existing state: creating the file here would
                # skip the legacy baseline on the next regular cycle.
                $onStarted = $null
                if ($stateExisted) {
                    $onStarted = Start-MonitorFamilyMarker -State $state -StatePath $statePath -FamilyId $f.FamilyId -Title $f.Title -Now $nowUtc -KeepPending
                }
                $r = Invoke-MonitorFamily -FamilyId $f.FamilyId -FamilyTitle $f.Title -Review $Review -Card $Card -OnStarted $onStarted
                $summary.Reviewed += $r.FamilyId
                if ($r.CardPath) { $summary.Cards += $r.CardPath }
                if ($stateExisted) {
                    Add-MonitorSpend -State $state -Result $r.Result -At $nowUtc -ChildPid $state.inProgress.childPid
                    Set-MonitorFamilyOutcome -State $state -FamilyId $f.FamilyId -Result $r.Result -Now $nowUtc -CardSent $r.CardSent -CardError $r.CardError -CardJson $r.CardJson -KeepPending
                    $state.inProgress = $null
                    Save-MonitorState -State $state -Path $statePath
                    $summary.Budget = Get-MonitorBudgetStatus -State $state -Now $nowUtc -LimitUsd $MonthlyBudgetUsd
                }
            }
            return $summary
        }

        $cursor = ConvertTo-MonitorUtc $state.cursor.lastChangedDate
        $since = if ($cursor) { $cursor.AddMinutes(-(Get-MonitorCursorOverlapMinutes)) } else { $nowUtc.AddDays(-$LookbackDays) }
        $summary.Since = $since
        $raw = @(& $Ado.QueryChanged $since | Where-Object {
                $cd = ConvertTo-MonitorUtc (Get-MonitorField $_.fields 'System.ChangedDate')
                $null -eq $cd -or $cd -ge $since
            })
        $items = @(Resolve-MonitorItems -RawItems $raw -Ado $Ado -AcCache $acCache)
        if ($stateExisted -and -not $summary.Baseline) {
            [void](Initialize-MonitorBaselineHashes -State $state -Items $items -Ado $Ado -AcCache $acCache)
        }
        $changed = @(Update-MonitorStateItems -State $state -Items $items -Now $nowUtc -Baseline:$summary.Baseline)
        $summary.Detected = @($changed | ForEach-Object { $_.Id })
        $summary.Families = @($changed | ForEach-Object { $_.FamilyId } | Sort-Object -Unique)

        $maxChanged = $items | Where-Object { $_.ChangedDate } | ForEach-Object { $_.ChangedDate } | Sort-Object -Descending | Select-Object -First 1
        if ($maxChanged -and ($null -eq $cursor -or $maxChanged -gt $cursor)) {
            $state.cursor.lastChangedDate = Format-MonitorUtc $maxChanged
        } elseif ($null -eq $cursor) {
            $state.cursor.lastChangedDate = Format-MonitorUtc $since
        }
        Save-MonitorState -State $state -Path $statePath

        if ($summary.Baseline) {
            Write-Host "(ok) Linea base: $($items.Count) work item(s) registrados, ninguna familia encolada." -ForegroundColor Green
            return $summary
        }
        Write-Host "(info) $($items.Count) work item(s) con cambios desde $(Format-MonitorUtc $since); $($changed.Count) con cambio de contenido en $($summary.Families.Count) familia(s)." -ForegroundColor Cyan

        $allDue = Get-MonitorDueFamilies -State $state -Now $nowUtc -QuietMinutes $QuietMinutes -Max ([int]::MaxValue)
        $summary.Closed = @(Remove-MonitorClosedFamilies -State $state -Due $allDue.Due -Ado $Ado)
        if ($summary.Closed.Count -gt 0) { Save-MonitorState -State $state -Path $statePath }

        $due = Get-MonitorDueFamilies -State $state -Now $nowUtc -QuietMinutes $QuietMinutes -Max $MaxFamilies
        $summary.Deferred = $due.Deferred
        if ($due.Deferred -gt 0) {
            Write-Host "(info) $($due.DueTotal) familia(s) listas; tope $MaxFamilies por ciclo, $($due.Deferred) quedan para el proximo ciclo." -ForegroundColor Cyan
        }
        foreach ($f in $due.Due) {
            if ($summary.Budget.Reached) {
                # Not started: this family and the rest stay in pending.
                $summary.Budget.Waiting = $due.DueTotal - $summary.Reviewed.Count
                Write-Host "(info) Presupuesto de $($summary.Budget.Month) alcanzado: USD $(Format-MonitorUsd $summary.Budget.SpentUsd) de $(Format-MonitorUsd $MonthlyBudgetUsd); $($summary.Budget.Waiting) familia(s) en espera." -ForegroundColor Yellow
                Send-MonitorBudgetNotice -State $state -StatePath $statePath -Budget $summary.Budget -ProjectName $Review.Project -Card $Card
                break
            }
            Write-Host "(info) Revisando familia $($f.FamilyId) '$($f.Title)'" -ForegroundColor Cyan
            $onStarted = Start-MonitorFamilyMarker -State $state -StatePath $statePath -FamilyId $f.FamilyId -Title $f.Title -Now $nowUtc
            $r = Invoke-MonitorFamily -FamilyId $f.FamilyId -FamilyTitle $f.Title -Review $Review -Card $Card -OnStarted $onStarted
            $summary.Reviewed += $r.FamilyId
            if ($r.CardPath) { $summary.Cards += $r.CardPath }
            Add-MonitorSpend -State $state -Result $r.Result -At $nowUtc -ChildPid $state.inProgress.childPid
            Set-MonitorFamilyOutcome -State $state -FamilyId $f.FamilyId -Result $r.Result -Now $nowUtc -CardSent $r.CardSent -CardError $r.CardError -CardJson $r.CardJson
            $state.inProgress = $null
            Save-MonitorState -State $state -Path $statePath
            $summary.Budget = Get-MonitorBudgetStatus -State $state -Now $nowUtc -LimitUsd $MonthlyBudgetUsd
            Write-Host "(ok) Familia $($f.FamilyId): $($r.Result.Status)$(if ($r.Result.Verdict) { ' / ' + $r.Result.Verdict })" -ForegroundColor Green
        }
        $summary.Pending = @($state.pending.Keys | ForEach-Object { [int]$_ } | Sort-Object)
        return $summary
    } finally {
        Exit-MonitorLock -Path $lockPath
    }
}
