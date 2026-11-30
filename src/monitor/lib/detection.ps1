<#
.SYNOPSIS
  Pure detection helpers for the monitor (roadmap v1 steps 1, 2 and 4): content hash per work
  item, family resolution, monitor state (load/save/update), quiet period, per-cycle cap and the
  run lock. No ADO calls in here: the poller fetches and passes raw work items in.

.NOTES
  Dot-source it. Keep this file pure ASCII (Windows PowerShell 5.1 parses BOM-less .ps1 files as
  Windows-1252). StrictMode Latest compatible: optional ADO fields are read through
  PSObject.Properties (ADO omits unset fields).
#>

#region -- Dates and fields --

function ConvertTo-MonitorUtc {
    # Accepts a [datetime] or an ISO string (ADO fields arrive as strings under PS 5.1).
    # Unspecified-kind values are taken as UTC, never as local time.
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) {
            return [datetime]::SpecifyKind($Value, [System.DateTimeKind]::Utc)
        }
        return $Value.ToUniversalTime()
    }
    $s = [string]$Value
    if ($s.Trim() -eq '') { return $null }
    $styles = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
    return [datetime]::Parse($s, [System.Globalization.CultureInfo]::InvariantCulture, $styles)
}

function Format-MonitorUtc {
    param($Value)
    $d = ConvertTo-MonitorUtc $Value
    if ($null -eq $d) { return $null }
    return $d.ToString('yyyy-MM-ddTHH:mm:ss.fffZ', [System.Globalization.CultureInfo]::InvariantCulture)
}

function Get-MonitorField {
    param($Fields, [string]$Name)
    if ($null -eq $Fields) { return $null }
    if ($Fields -is [System.Collections.IDictionary]) {
        if ($Fields.Contains($Name)) { return $Fields[$Name] }
        return $null
    }
    $prop = $Fields.PSObject.Properties[$Name]
    if ($prop) { return $prop.Value }
    return $null
}

#endregion

#region -- Content hash --

function ConvertTo-MonitorPlainText {
    # HTML -> normalized plain text. Block tags become a space, inline tags vanish, entities are
    # decoded and every run of whitespace (newlines and non-breaking spaces included) collapses to
    # one space, so pure formatting edits do not change the hash.
    param([string]$Html)
    if (-not $Html) { return '' }
    $t = $Html -replace '(?i)<\s*/?\s*(br|p|div|li|ul|ol|tr|td|th|table|h[1-6])\b[^>]*>', ' '
    $t = $t -replace '<[^>]+>', ''
    $t = [System.Net.WebUtility]::HtmlDecode($t)
    $t = $t -replace '\s+', ' '
    return $t.Trim()
}

function Get-MonitorContentHash {
    # SHA-256 (lowercase hex) of normalized title + description + acceptance criteria.
    # Acceptance criteria equal to the process default of the field count as empty: ADO renders
    # the default in the web UI while the API omits the field (docs/context.md, gotcha 5).
    param(
        [string]$Title,
        [string]$Description,
        [string]$AcceptanceCriteria,
        [string]$AcDefault
    )
    $titleN = ([string]$Title -replace '\s+', ' ').Trim()
    $descN  = ConvertTo-MonitorPlainText $Description
    $acN    = ConvertTo-MonitorPlainText $AcceptanceCriteria
    if ($AcDefault) {
        $defN = ConvertTo-MonitorPlainText $AcDefault
        if ($defN -and ($acN -ceq $defN)) { $acN = '' }
    }
    $payload = "title:$titleN`ndescription:$descN`nacceptance:$acN"
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($payload))
    } finally {
        $sha.Dispose()
    }
    return (-join ($bytes | ForEach-Object { $_.ToString('x2') }))
}

function ConvertTo-MonitorItem {
    # Raw ADO work item ({id, fields}) -> the record the monitor works with.
    param(
        [Parameter(Mandatory)]$Raw,
        [string]$AcDefault
    )
    $f = $Raw.fields
    $parent = Get-MonitorField $f 'System.Parent'
    $type = [string](Get-MonitorField $f 'System.WorkItemType')
    $title = [string](Get-MonitorField $f 'System.Title')
    $hash = Get-MonitorContentHash -Title $title `
        -Description ([string](Get-MonitorField $f 'System.Description')) `
        -AcceptanceCriteria ([string](Get-MonitorField $f 'Microsoft.VSTS.Common.AcceptanceCriteria')) `
        -AcDefault $AcDefault
    return [pscustomobject]@{
        Id          = [int]$Raw.id
        Type        = $type
        Title       = $title
        ChangedDate = ConvertTo-MonitorUtc (Get-MonitorField $f 'System.ChangedDate')
        CreatedDate = ConvertTo-MonitorUtc (Get-MonitorField $f 'System.CreatedDate')
        ParentId    = $(if ($null -ne $parent -and "$parent" -ne '') { [int]$parent } else { $null })
        Hash        = $hash
    }
}

function Test-MonitorItemInScope {
    # True when the fields place the item in the monitored scope: type in WorkItemTypes, area
    # equal to or UNDER AreaPath (or exactly the project root with -IncludeProjectRoot), and the
    # same team project when the field is present. Used on as-of snapshots (baseline check).
    param(
        $Fields,
        [Parameter(Mandatory)][string]$AreaPath,
        [string]$ProjectName,
        [string[]]$WorkItemTypes = @(),
        [switch]$IncludeProjectRoot
    )
    $area = [string](Get-MonitorField $Fields 'System.AreaPath')
    $type = [string](Get-MonitorField $Fields 'System.WorkItemType')
    if (-not $area -or -not $type) { return $false }
    if ($WorkItemTypes.Count -gt 0 -and -not ($WorkItemTypes -contains $type)) { return $false }
    $tp = [string](Get-MonitorField $Fields 'System.TeamProject')
    if ($ProjectName -and $tp -and ($tp -ine $ProjectName)) { return $false }
    $scope = $AreaPath.TrimEnd('\')
    if ($area -ieq $scope -or $area.StartsWith($scope + '\', [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($IncludeProjectRoot -and $ProjectName -and ($area -ieq $ProjectName)) { return $true }
    return $false
}

#endregion

#region -- Family resolution --

function Resolve-MonitorFamilyId {
    # Family = parent User Story when the parent IS a User Story (type verified by the caller,
    # never assumed); the item itself when it is a User Story or has no User Story parent.
    param(
        [Parameter(Mandatory)]$Item,
        [hashtable]$ParentTypes = @{}
    )
    if ($Item.Type -eq 'User Story') { return [int]$Item.Id }
    if ($null -ne $Item.ParentId) {
        $key = [int]$Item.ParentId
        if ($ParentTypes.ContainsKey($key) -and $ParentTypes[$key] -eq 'User Story') { return $key }
    }
    return [int]$Item.Id
}

#endregion

#region -- State --

function Get-MonitorStateSchemaVersion { return 1 }

function New-MonitorState {
    param($Now)
    $created = Format-MonitorUtc $(if ($Now) { $Now } else { [datetime]::UtcNow })
    return @{
        schemaVersion = (Get-MonitorStateSchemaVersion)
        createdAt     = $created
        # Instant the monitor started watching: items created before it and unknown to the state
        # are compared with their as-of-baseline content, not taken as new (REL-002).
        baselineAt    = $created
        cursor        = @{ lastChangedDate = $null }
        items         = @{}
        pending       = @{}
        lastRuns      = @{}
        # Family review running right now (monitor-cycle.ps1); left set by a killed cycle.
        inProgress    = $null
        # Cards whose delivery failed, keyed by family id (delivery is retried, never the review).
        pendingCards  = @{}
    }
}

function ConvertTo-MonitorHashtable {
    # ConvertFrom-Json (PS 5.1) gives PSCustomObjects; the state is handled as hashtables.
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $h = @{}
        foreach ($p in $Value.PSObject.Properties) { $h[$p.Name] = ConvertTo-MonitorHashtable $p.Value }
        return $h
    }
    if ($Value -is [System.Collections.IList] -and -not ($Value -is [string])) {
        return @(foreach ($v in $Value) { ConvertTo-MonitorHashtable $v })
    }
    return $Value
}

function Read-MonitorState {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    $state = ConvertTo-MonitorHashtable ($raw | ConvertFrom-Json)
    if (-not ($state -is [hashtable]) -or -not $state.ContainsKey('schemaVersion')) {
        throw "Monitor state '$Path' has no schemaVersion; refusing to use it."
    }
    if ([int]$state.schemaVersion -ne (Get-MonitorStateSchemaVersion)) {
        throw "Monitor state '$Path' has schemaVersion $($state.schemaVersion); this monitor understands $(Get-MonitorStateSchemaVersion)."
    }
    foreach ($k in 'items', 'pending', 'lastRuns', 'pendingCards') {
        if (-not $state.ContainsKey($k) -or $null -eq $state[$k]) { $state[$k] = @{} }
    }
    if (-not $state.ContainsKey('cursor') -or $null -eq $state.cursor) { $state.cursor = @{ lastChangedDate = $null } }
    # States written before baselineAt was always recorded: the watch started at createdAt.
    if (-not $state.ContainsKey('baselineAt') -or -not $state.baselineAt) {
        $state.baselineAt = $(if ($state.ContainsKey('createdAt')) { $state.createdAt } else { $null })
    }
    if (-not $state.ContainsKey('inProgress')) { $state.inProgress = $null }
    return $state
}

function Save-MonitorState {
    # Write to a temp file, then swap it in, so a crash never leaves a half-written state file.
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$Path
    )
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $json = $State | ConvertTo-Json -Depth 10
    $tmp = "$Path.tmp"
    [System.IO.File]::WriteAllText($tmp, $json, [System.Text.UTF8Encoding]::new($false))
    if (Test-Path -LiteralPath $Path) {
        [System.IO.File]::Replace($tmp, $Path, [NullString]::Value)
    } else {
        [System.IO.File]::Move($tmp, $Path)
    }
}

function Update-MonitorStateItems {
    # Stores hash/changedDate/familyId for every item and queues the families of items whose hash
    # differs from the stored one (or that are new). Equal hash = non-content edit: only the stored
    # changedDate moves. In baseline mode hashes are recorded and nothing is queued.
    # Items must carry FamilyId and FamilyTitle. Returns the changed items.
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [object[]]$Items = @(),
        [Parameter(Mandatory)]$Now,
        [switch]$Baseline
    )
    $nowUtc = ConvertTo-MonitorUtc $Now
    $changed = New-Object System.Collections.Generic.List[object]
    foreach ($it in $Items) {
        $key = [string]$it.Id
        $isChanged = $true
        if ($State.items.ContainsKey($key)) {
            $isChanged = ($State.items[$key].hash -ne $it.Hash)
        }
        $State.items[$key] = @{
            hash        = $it.Hash
            changedDate = (Format-MonitorUtc $it.ChangedDate)
            familyId    = [int]$it.FamilyId
        }
        if ($isChanged -and -not $Baseline) { $changed.Add($it) }
    }
    foreach ($grp in @($changed | Group-Object -Property FamilyId)) {
        $famKey = [string]$grp.Name
        $last = ($grp.Group | ForEach-Object { if ($_.ChangedDate) { $_.ChangedDate } else { $nowUtc } } |
            Sort-Object -Descending | Select-Object -First 1)
        $title = ($grp.Group | Select-Object -First 1).FamilyTitle
        if ($State.pending.ContainsKey($famKey)) {
            $p = $State.pending[$famKey]
            $prev = ConvertTo-MonitorUtc $p.lastContentChange
            if ($null -eq $prev -or $last -gt $prev) { $p.lastContentChange = Format-MonitorUtc $last }
            if ($title) { $p.title = $title }
        } else {
            $State.pending[$famKey] = @{
                familyId          = [int]$famKey
                title             = $title
                lastContentChange = (Format-MonitorUtc $last)
                firstDetected     = (Format-MonitorUtc $nowUtc)
            }
        }
    }
    # Callers wrap in @(): an empty result reaches them as $null (gotcha 4).
    return $changed.ToArray()
}

function Get-MonitorDueFamilies {
    # Due = no content change for at least QuietMinutes. Oldest due first, capped at Max.
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)]$Now,
        [int]$QuietMinutes = 30,
        [int]$Max = 3
    )
    $nowUtc = ConvertTo-MonitorUtc $Now
    $due = @(foreach ($p in $State.pending.Values) {
            $lc = ConvertTo-MonitorUtc $p.lastContentChange
            if ($null -eq $lc -or ($nowUtc - $lc).TotalMinutes -ge $QuietMinutes) {
                [pscustomobject]@{ FamilyId = [int]$p.familyId; Title = [string]$p.title; LastContentChange = $lc }
            }
        })
    $sorted = @($due | Sort-Object -Property @{ Expression = 'LastContentChange' }, @{ Expression = 'FamilyId' })
    $selected = @($sorted | Select-Object -First ([Math]::Max(0, $Max)))
    return [pscustomobject]@{ Due = $selected; DueTotal = $sorted.Count; Deferred = ($sorted.Count - $selected.Count) }
}

function Set-MonitorFamilyOutcome {
    # Records the run and removes the family from pending, whatever the status: a failed run is
    # not retried until a new content change queues the family again.
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][int]$FamilyId,
        [Parameter(Mandatory)]$Result,
        [Parameter(Mandatory)]$Now,
        [bool]$CardSent = $false,
        [string]$CardError,
        # -WorkItemId runs: record the outcome but leave the pending queue as it was.
        [switch]$KeepPending,
        # JSON of the card built for this outcome. When it was not sent it is kept in
        # state.pendingCards so the next cycles retry the DELIVERY (attempt 1 = this one).
        [string]$CardJson
    )
    $key = [string]$FamilyId
    if (-not $KeepPending -and $State.pending.ContainsKey($key)) { $State.pending.Remove($key) }
    if (-not $State.ContainsKey('pendingCards') -or $null -eq $State.pendingCards) { $State.pendingCards = @{} }
    if ($CardSent) {
        # A newer delivered card supersedes an older undelivered one of the same family.
        if ($State.pendingCards.ContainsKey($key)) { $State.pendingCards.Remove($key) }
    } elseif ($CardJson) {
        $stamp = Format-MonitorUtc ([datetime]::UtcNow)
        $State.pendingCards[$key] = @{
            familyId      = $FamilyId
            cardJson      = $CardJson
            attempts      = 1
            firstFailedAt = $stamp
            lastAttemptAt = $stamp
            lastError     = $(if ($CardError) { $CardError } else { $null })
            cardError     = $false
        }
    }
    $State.lastRuns[$key] = @{
        status     = [string](Get-MonitorField $Result 'Status')
        verdict    = (Get-MonitorField $Result 'Verdict')
        at         = (Format-MonitorUtc $Now)
        error      = (Get-MonitorField $Result 'Error')
        folderPath = (Get-MonitorField $Result 'FolderPath')
        logPath    = (Get-MonitorField $Result 'LogPath')
        cardSent   = $CardSent
        cardError  = $(if ($CardError) { $CardError } else { $null })
    }
}

#endregion

#region -- Run lock --

function Test-MonitorLockOwnerAlive {
    param($LockInfo)
    $ownerPid = 0
    if ($null -eq $LockInfo -or -not [int]::TryParse([string](Get-MonitorField $LockInfo 'pid'), [ref]$ownerPid)) { return $false }
    $proc = Get-Process -Id $ownerPid -ErrorAction SilentlyContinue
    if (-not $proc) { return $false }
    # PID reuse: a process that started after the lock was written cannot be its owner.
    $startedAt = $null
    try { $startedAt = ConvertTo-MonitorUtc (Get-MonitorField $LockInfo 'startedAt') } catch { $startedAt = $null }
    if ($startedAt) {
        try {
            $procStart = $proc.StartTime.ToUniversalTime()
            if ($procStart -gt $startedAt.AddSeconds(5)) { return $false }
        } catch {
            return $true  # StartTime unreadable (other user): stay conservative.
        }
    }
    return $true
}

function Enter-MonitorLock {
    # Exclusive lock file. Held by a live process -> not acquired (the cycle does nothing).
    # Left by a dead process -> taken over with a warning.
    param([Parameter(Mandatory)][string]$Path)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $content = (@{ pid = $PID; host = [Environment]::MachineName; startedAt = (Format-MonitorUtc ([datetime]::UtcNow)) } | ConvertTo-Json -Compress)
    $tookOver = $false
    for ($attempt = 0; $attempt -lt 2; $attempt++) {
        try {
            $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
            try {
                $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($content)
                $fs.Write($bytes, 0, $bytes.Length)
            } finally {
                $fs.Dispose()
            }
            return [pscustomobject]@{ Acquired = $true; TookOverStale = $tookOver; OwnerPid = $PID }
        } catch [System.IO.IOException] {
            if ($attempt -gt 0) { break }
            $info = $null
            try { $info = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { $info = $null }
            if ($null -eq $info) {
                # Unreadable: maybe being written right now. Young file -> treat as held.
                $age = ([datetime]::UtcNow - (Get-Item -LiteralPath $Path).LastWriteTimeUtc).TotalMinutes
                if ($age -lt 1) { return [pscustomobject]@{ Acquired = $false; TookOverStale = $false; OwnerPid = $null } }
            } elseif (Test-MonitorLockOwnerAlive $info) {
                return [pscustomobject]@{ Acquired = $false; TookOverStale = $false; OwnerPid = (Get-MonitorField $info 'pid') }
            }
            Write-Warning "Lock huerfano en '$Path' (pid $(if ($info) { Get-MonitorField $info 'pid' } else { '?' }) ya no corre): se toma el lock."
            Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
            $tookOver = $true
        }
    }
    return [pscustomobject]@{ Acquired = $false; TookOverStale = $tookOver; OwnerPid = $null }
}

function Exit-MonitorLock {
    # Removes the lock only when this process owns it.
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    try {
        $info = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        if ([string](Get-MonitorField $info 'pid') -eq [string]$PID) {
            Remove-Item -LiteralPath $Path -Force
        }
    } catch {
        Write-Warning "No se pudo liberar el lock '$Path': $_"
    }
}

#endregion
