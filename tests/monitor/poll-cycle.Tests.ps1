<#
  Pester 5 tests for the monitor cycle (src/monitor/lib/monitor-cycle.ps1) against a fake ADO
  (in-memory work items) and mocked Invoke-FamilyReview / New-FamilyCard / Send-FamilyCard.
  Covers roadmap v1 "done when" of steps 1, 2, 4 and 5 (integration level). No network, no
  claude CLI, no Teams.
  Run: powershell -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -MinimumVersion 5.0; Invoke-Pester -Path tests/monitor -Output Detailed"
  Pure ASCII on purpose (Windows PowerShell 5.1 reads BOM-less .ps1 files as Windows-1252).
#>

BeforeAll {
    Set-StrictMode -Version Latest
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
    . (Join-Path $RepoRoot 'src\monitor\lib\detection.ps1')
    . (Join-Path $RepoRoot 'src\monitor\lib\monitor-cycle.ps1')

    # Stubs so the commands exist (the real ones live in family-review.ps1 / family-card.ps1,
    # written separately); every test replaces them with Pester mocks.
    function Invoke-FamilyReview { param([string]$RepoRoot, [string]$Project, [int]$FamilyId, [string]$ClaudeExe, [int]$TimeoutMinutes, [string]$LogDir, [scriptblock]$OnStarted) throw 'stub' }
    function New-FamilyCard { param($Result, [string]$FamilyTitle, [string]$Org, [string]$AdoProject) throw 'stub' }
    function New-BudgetCard { param([string]$ProjectName, [string]$Month, [decimal]$SpentUsd, [decimal]$LimitUsd, [int]$Waiting) throw 'stub' }
    function Send-FamilyCard { param([hashtable]$Card, [string]$CardJson, [string]$WebhookUrl, [string]$DryRunDir) throw 'stub' }

    $script:T0 = [datetime]::SpecifyKind([datetime]'2026-11-30T12:00:00', [System.DateTimeKind]::Utc)
    $script:AcDefault = '<div>Como [rol] quiero [accion] para [beneficio]</div>'

    function New-FakeAdo {
        # $db: id -> raw work item ({id, fields}). Calls are counted in $calls.
        $db = @{}
        $snap = @{}   # id -> raw work item as of the baseline (GetItemsAsOf); absent = not in scope then
        $calls = @{ QueryChanged = 0; GetItems = 0; GetItemsIds = New-Object System.Collections.Generic.List[int]; AsOfIds = New-Object System.Collections.Generic.List[int]; StatusIds = New-Object System.Collections.Generic.List[int]; AsOfAt = New-Object System.Collections.Generic.List[datetime] }
        $acDefault = $script:AcDefault
        $ado = @{
            QueryChanged = { param([datetime]$SinceUtc) $calls.QueryChanged++; @($db.Values) }.GetNewClosure()
            GetItems     = { param([int[]]$Ids) $calls.GetItems++; foreach ($i in $Ids) { $calls.GetItemsIds.Add($i); if ($db.ContainsKey($i)) { $db[$i] } } }.GetNewClosure()
            GetAcDefault = { param([string]$Type) if ($Type -eq 'User Story') { $acDefault } else { $null } }.GetNewClosure()
            GetItemsAsOf = { param([int[]]$Ids, [datetime]$AsOfUtc) $calls.AsOfAt.Add($AsOfUtc); foreach ($i in $Ids) { $calls.AsOfIds.Add($i); if ($snap.ContainsKey($i)) { $snap[$i] } } }.GetNewClosure()
            # State categories of the Agile process; an unlisted state has no category.
            GetFamilyStatus = {
                param([int[]]$Ids)
                $cat = @{ New = 'Proposed'; Active = 'InProgress'; Resolved = 'Resolved'; Closed = 'Completed'; Removed = 'Removed' }
                foreach ($i in $Ids) {
                    $calls.StatusIds.Add($i)
                    if ($db.ContainsKey($i)) { $st = $db[$i].fields.'System.State'; [pscustomobject]@{ Id = $i; State = $st; Category = $cat[$st] } }
                }
            }.GetNewClosure()
        }
        return [pscustomobject]@{ Db = $db; Snap = $snap; Calls = $calls; Ado = $ado }
    }

    function Set-FakeItem($Fake, [int]$Id, [string]$Type, [string]$Title, [datetime]$Changed,
        [string]$Description = '', $Parent = $null, $Ac = $null, [string]$State = 'New', $Created = $null) {
        if ($null -eq $Created) { $Created = $Changed }
        $f = [ordered]@{
            'System.Id'           = $Id
            'System.WorkItemType' = $Type
            'System.Title'        = $Title
            'System.State'        = $State
            'System.ChangedDate'  = $Changed.ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
            'System.CreatedDate'  = ([datetime]$Created).ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
        }
        if ($Description) { $f['System.Description'] = $Description }
        if ($null -ne $Parent) { $f['System.Parent'] = [int]$Parent }
        if ($null -ne $Ac) { $f['Microsoft.VSTS.Common.AcceptanceCriteria'] = $Ac }
        $Fake.Db[$Id] = [pscustomobject]@{ id = $Id; fields = [pscustomobject]$f }
    }

    function Edit-FakeItem($Fake, [int]$Id, [datetime]$Changed, [hashtable]$Set) {
        $f = $Fake.Db[$Id].fields
        foreach ($k in $Set.Keys) {
            if ($f.PSObject.Properties[$k]) { $f.$k = $Set[$k] } else { $f | Add-Member -NotePropertyName $k -NotePropertyValue $Set[$k] }
        }
        $f.'System.ChangedDate' = $Changed.ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    }

    # Bulk load: family 100 (US + 2 Tasks), family 200 (US + 1 Task), orphan Task 300,
    # Task 400 whose parent 900 is a Feature (outside the query, fetched to verify its type).
    function New-BulkLoad {
        $fake = New-FakeAdo
        $t = $script:T0.AddHours(-2)
        Set-FakeItem $fake 100 'User Story' 'Exportar guia de despacho' $t -Description 'US 100' -Ac $script:AcDefault
        Set-FakeItem $fake 101 'Task' 'Generar PDF' $t -Description 'Task 101' -Parent 100
        Set-FakeItem $fake 102 'Task' 'Enviar correo' $t -Description 'Task 102' -Parent 100
        Set-FakeItem $fake 200 'User Story' 'Consultar facturas' $t -Description 'US 200'
        Set-FakeItem $fake 201 'Task' 'Pantalla de busqueda' $t -Description 'Task 201' -Parent 200
        Set-FakeItem $fake 300 'Task' 'Tarea sin historia' $t -Description 'Task 300'
        $fake.Db[900] = [pscustomobject]@{ id = 900; fields = [pscustomobject]@{ 'System.Id' = 900; 'System.WorkItemType' = 'Feature'; 'System.Title' = 'Feature X'; 'System.ChangedDate' = '2026-01-01T00:00:00.000Z' } }
        Set-FakeItem $fake 400 'Task' 'Tarea bajo Feature' $t -Description 'Task 400' -Parent 900
        return $fake
    }

    function Save-FakeSnapshot($Fake, [int]$Id) {
        # Deep copy of the item as it is now = its fields as of the baseline.
        $Fake.Snap[$Id] = ($Fake.Db[$Id] | ConvertTo-Json -Depth 5 | ConvertFrom-Json)
    }

    function New-StateDir { $d = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Path $d | Out-Null; return $d }

    function Invoke-Cycle($Fake, [string]$StateDir, [datetime]$Now, [int]$Max = 10, [int]$Quiet = 30, [switch]$DryRun, [int[]]$Explicit = @(), $Budget = $null) {
        $review = @{ RepoRoot = 'C:\fake-repo'; Project = 'demo'; LogDir = (Join-Path $StateDir 'logs'); DryRun = [bool]$DryRun; DryRunReview = $false }
        $card = @{ Org = 'org'; AdoProject = 'proj'; WebhookUrl = 'unused' }
        if ($DryRun) { $card.DryRunDir = Join-Path $StateDir 'dry-run-cards' }
        $opt = @{}
        if ($null -ne $Budget) { $opt.MonthlyBudgetUsd = $Budget }
        return Invoke-MonitorRun -StateDir $StateDir -Now $Now -QuietMinutes $Quiet -MaxFamilies $Max -LookbackDays 7 `
            -Ado $Fake.Ado -Review $review -Card $card -ExplicitIds $Explicit @opt
    }
}

Describe 'monitor cycle' {
    BeforeEach {
        Mock Invoke-FamilyReview {
            [pscustomobject]@{ FamilyId = $FamilyId; Status = 'ok'; Verdict = 'APPROVED'; FolderPath = "reviews\demo\$FamilyId"; OpenQuestions = @(); Error = $null; LogPath = $null }
        }
        Mock New-FamilyCard { @{ family = $Result.FamilyId; title = $FamilyTitle; status = $Result.Status } }
        Mock Send-FamilyCard { "card-$($Card.family).json" }
    }

    Context 'step 1: detection by change, grouped by family' {
        It 'detects a replayed bulk load once per item, one entry per family, parent type verified' {
            $fake = New-BulkLoad; $dir = New-StateDir
            $s = Invoke-Cycle $fake $dir $T0
            @($s.Detected | Sort-Object) | Should -Be @(100, 101, 102, 200, 201, 300, 400)
            @($s.Families) | Should -Be @(100, 200, 300, 400)
            @($s.Reviewed | Sort-Object) | Should -Be @(100, 200, 300, 400)
            Should -Invoke Invoke-FamilyReview -Times 4 -Exactly
            Should -Invoke Invoke-FamilyReview -Times 1 -Exactly -ParameterFilter { $FamilyId -eq 100 }
            @($fake.Calls.GetItemsIds) | Should -Be @(900)
            $state = Read-MonitorState (Join-Path $dir 'monitor-state.json')
            $state.items['101'].familyId | Should -Be 100
            $state.items['400'].familyId | Should -Be 400
            $state.cursor.lastChangedDate | Should -Be (Format-MonitorUtc $T0.AddHours(-2))
        }

        It 'detects nothing on a second identical cycle' {
            $fake = New-BulkLoad; $dir = New-StateDir
            Invoke-Cycle $fake $dir $T0 | Out-Null
            $s = Invoke-Cycle $fake $dir $T0.AddMinutes(30)
            @($s.Detected).Count | Should -Be 0
            @($s.Reviewed).Count | Should -Be 0
            Should -Invoke Invoke-FamilyReview -Times 4 -Exactly
        }

        It 'detects a content edit to an existing item once, in its family (parent fetched in batch)' {
            $fake = New-BulkLoad; $dir = New-StateDir
            Invoke-Cycle $fake $dir $T0 | Out-Null
            # A non-content edit a day later moves the cursor past the bulk load, so the parent
            # User Story 200 is outside the next query window and must be fetched to verify it.
            Edit-FakeItem $fake 300 $T0.AddDays(1) @{ 'System.State' = 'Active' }
            Invoke-Cycle $fake $dir $T0.AddDays(1).AddMinutes(1) | Out-Null
            Edit-FakeItem $fake 201 $T0.AddDays(1).AddMinutes(5) @{ 'System.Description' = 'Task 201 con mas detalle' }
            $s = Invoke-Cycle $fake $dir $T0.AddDays(1).AddMinutes(40)
            @($s.Detected) | Should -Be @(201)
            @($s.Reviewed) | Should -Be @(200)
            $fake.Calls.GetItemsIds.Contains(200) | Should -BeTrue
            $s2 = Invoke-Cycle $fake $dir $T0.AddDays(1).AddMinutes(80)
            @($s2.Detected).Count | Should -Be 0
            # One review from the bulk load, one after the edit.
            Should -Invoke Invoke-FamilyReview -Times 2 -Exactly -ParameterFilter { $FamilyId -eq 200 } -Scope It
        }

        It 'does not detect an edit to a non-content field, but stores the new changedDate' {
            $fake = New-BulkLoad; $dir = New-StateDir
            Invoke-Cycle $fake $dir $T0 | Out-Null
            Edit-FakeItem $fake 102 $T0.AddMinutes(5) @{ 'System.State' = 'Active' }
            $s = Invoke-Cycle $fake $dir $T0.AddMinutes(40)
            @($s.Detected).Count | Should -Be 0
            @($s.Reviewed).Count | Should -Be 0
            (Read-MonitorState (Join-Path $dir 'monitor-state.json')).items['102'].changedDate | Should -Be (Format-MonitorUtc $T0.AddMinutes(5))
        }

        It 'treats acceptance criteria set to the process default as empty' {
            $fake = New-BulkLoad; $dir = New-StateDir
            Invoke-Cycle $fake $dir $T0 | Out-Null
            # US 200 had no AC; saving the template default is not a content change.
            Edit-FakeItem $fake 200 $T0.AddMinutes(5) @{ 'Microsoft.VSTS.Common.AcceptanceCriteria' = $AcDefault }
            @((Invoke-Cycle $fake $dir $T0.AddMinutes(40)).Detected).Count | Should -Be 0
            Edit-FakeItem $fake 200 $T0.AddMinutes(45) @{ 'Microsoft.VSTS.Common.AcceptanceCriteria' = '<div>Se listan las facturas del cliente</div>' }
            @((Invoke-Cycle $fake $dir $T0.AddMinutes(80)).Detected) | Should -Be @(200)
        }

        It 'with only a legacy cursor.json records a baseline and queues nothing' {
            $fake = New-BulkLoad; $dir = New-StateDir
            [System.IO.File]::WriteAllText((Join-Path $dir 'cursor.json'), '{"lastCreatedDate":"2026-11-20T00:00:00Z"}')
            $s = Invoke-Cycle $fake $dir $T0
            $s.Baseline | Should -BeTrue
            @($s.Detected).Count | Should -Be 0
            Should -Invoke Invoke-FamilyReview -Times 0 -Exactly
            $state = Read-MonitorState (Join-Path $dir 'monitor-state.json')
            $state.items.Count | Should -Be 7
            $state.pending.Count | Should -Be 0
            $state.baselineAt | Should -Not -BeNullOrEmpty
            # Legacy cursor is left untouched; the next edit is detected normally.
            [System.IO.File]::ReadAllText((Join-Path $dir 'cursor.json')) | Should -Match '2026-11-20'
            Edit-FakeItem $fake 101 $T0.AddMinutes(5) @{ 'System.Title' = 'Generar PDF firmado' }
            $s2 = Invoke-Cycle $fake $dir $T0.AddMinutes(40)
            $s2.Baseline | Should -BeFalse
            @($s2.Reviewed) | Should -Be @(100)
        }

        It 'reviews the families of -WorkItemId at once without touching cursor, hashes or pending' {
            $fake = New-BulkLoad; $dir = New-StateDir
            Invoke-Cycle $fake $dir $T0 | Out-Null
            $before = [System.IO.File]::ReadAllText((Join-Path $dir 'monitor-state.json'))
            Edit-FakeItem $fake 102 $T0.AddMinutes(5) @{ 'System.Description' = 'cambio' }
            $s = Invoke-Cycle $fake $dir $T0.AddMinutes(6) -Explicit @(102)
            @($s.Reviewed) | Should -Be @(100)
            $after = Read-MonitorState (Join-Path $dir 'monitor-state.json')
            $old = ConvertTo-MonitorHashtable ($before | ConvertFrom-Json)
            $after.cursor.lastChangedDate | Should -Be $old.cursor.lastChangedDate
            $after.items['102'].hash | Should -Be $old.items['102'].hash
            $after.lastRuns['100'].at | Should -Be (Format-MonitorUtc $T0.AddMinutes(6))
        }
    }

    Context 'items unknown to state but older than the baseline (REL-002 / RES-004)' {
        BeforeAll {
            function New-OldItemSetup {
                # Baseline cycle at T0 (state created); item 700 was created and last edited 30
                # days before, outside the lookback window, so it is not in state.
                $fake = New-BulkLoad
                Set-FakeItem $fake 700 'User Story' 'Historia antigua' $T0.AddDays(-30) -Description 'US 700'
                Save-FakeSnapshot $fake 700
                $dir = New-StateDir
                Invoke-Cycle $fake $dir $T0 | Out-Null
                (Read-MonitorState (Join-Path $dir 'monitor-state.json')).items.ContainsKey('700') | Should -BeFalse
                return [pscustomobject]@{ Fake = $fake; Dir = $dir }
            }
        }

        It 'does not detect an old item whose only edit is a non-content field' {
            $x = New-OldItemSetup
            Edit-FakeItem $x.Fake 700 $T0.AddDays(1) @{ 'System.State' = 'Active' }
            $s = Invoke-Cycle $x.Fake $x.Dir $T0.AddDays(1).AddMinutes(40)
            @($s.Detected).Count | Should -Be 0
            @($x.Fake.Calls.AsOfIds) | Should -Be @(700)
            @($x.Fake.Calls.AsOfAt)[0] | Should -Be $T0
            (Read-MonitorState (Join-Path $x.Dir 'monitor-state.json')).items.ContainsKey('700') | Should -BeTrue
            Should -Invoke Invoke-FamilyReview -Times 0 -Exactly -ParameterFilter { $FamilyId -eq 700 }
        }

        It 'detects an old item with a description edit once' {
            $x = New-OldItemSetup
            Edit-FakeItem $x.Fake 700 $T0.AddDays(1) @{ 'System.Description' = 'US 700 con alcance nuevo' }
            $s = Invoke-Cycle $x.Fake $x.Dir $T0.AddDays(1).AddMinutes(40)
            @($s.Detected) | Should -Be @(700)
            @($s.Reviewed) | Should -Be @(700)
            $s2 = Invoke-Cycle $x.Fake $x.Dir $T0.AddDays(1).AddMinutes(80)
            @($s2.Detected).Count | Should -Be 0
            Should -Invoke Invoke-FamilyReview -Times 1 -Exactly -ParameterFilter { $FamilyId -eq 700 }
        }

        It 'detects an old item that was moved into the area (not in scope at the baseline)' {
            $x = New-OldItemSetup
            $x.Fake.Snap.Remove(700)
            Edit-FakeItem $x.Fake 700 $T0.AddDays(1) @{ 'System.AreaPath' = 'Proj\Equipo' }
            $s = Invoke-Cycle $x.Fake $x.Dir $T0.AddDays(1).AddMinutes(40)
            @($s.Detected) | Should -Be @(700)
            @($s.Reviewed) | Should -Be @(700)
        }

        It 'detects an item created after the baseline as new, without an as-of lookup' {
            $x = New-OldItemSetup
            Set-FakeItem $x.Fake 800 'User Story' 'Historia nueva' $T0.AddHours(2) -Description 'US 800'
            $s = Invoke-Cycle $x.Fake $x.Dir $T0.AddHours(3)
            @($s.Detected) | Should -Be @(800)
            @($s.Reviewed) | Should -Be @(800)
            @($x.Fake.Calls.AsOfIds).Count | Should -Be 0
        }
    }

    Context 'step 2: quiet period' {
        It 'reviews a family edited twice within the quiet period once, after the last edit' {
            $fake = New-BulkLoad; $dir = New-StateDir
            Invoke-Cycle $fake $dir $T0 | Out-Null
            Edit-FakeItem $fake 101 $T0.AddMinutes(1) @{ 'System.Description' = 'edicion 1' }
            @((Invoke-Cycle $fake $dir $T0.AddMinutes(11)).Reviewed).Count | Should -Be 0
            Edit-FakeItem $fake 102 $T0.AddMinutes(21) @{ 'System.Description' = 'edicion 2' }
            @((Invoke-Cycle $fake $dir $T0.AddMinutes(41)).Reviewed).Count | Should -Be 0   # 31 min after edit 1, 20 after edit 2
            @((Invoke-Cycle $fake $dir $T0.AddMinutes(51)).Reviewed) | Should -Be @(100)    # 30 min after edit 2
            @((Invoke-Cycle $fake $dir $T0.AddMinutes(81)).Reviewed).Count | Should -Be 0
            # Family 100: one review from the bulk load, exactly one after the two edits.
            Should -Invoke Invoke-FamilyReview -Times 2 -Exactly -ParameterFilter { $FamilyId -eq 100 } -Scope It
            # 4 from the bulk load + 1
            Should -Invoke Invoke-FamilyReview -Times 5 -Exactly -Scope It
        }
    }

    Context 'step 4: run guards' {
        It 'does nothing while the lock is held by a live process' {
            $fake = New-BulkLoad; $dir = New-StateDir
            $lock = Join-Path $dir 'monitor.lock'
            [System.IO.File]::WriteAllText($lock, (@{ pid = $PID; host = 'x'; startedAt = (Format-MonitorUtc ([datetime]::UtcNow)) } | ConvertTo-Json -Compress))
            $s = Invoke-Cycle $fake $dir $T0
            $s.Skipped | Should -Be 'locked'
            $fake.Calls.QueryChanged | Should -Be 0
            Should -Invoke Invoke-FamilyReview -Times 0 -Exactly
            Should -Invoke Send-FamilyCard -Times 0 -Exactly
            Test-Path (Join-Path $dir 'monitor-state.json') | Should -BeFalse
            Test-Path $lock | Should -BeTrue
        }

        It 'takes over a stale lock and releases it at the end' {
            $fake = New-BulkLoad; $dir = New-StateDir
            $proc = Start-Process -FilePath cmd.exe -ArgumentList '/c', 'exit' -PassThru -WindowStyle Hidden
            $proc.WaitForExit()
            $lock = Join-Path $dir 'monitor.lock'
            [System.IO.File]::WriteAllText($lock, (@{ pid = $proc.Id; host = 'x'; startedAt = (Format-MonitorUtc $T0) } | ConvertTo-Json -Compress))
            $s = Invoke-Cycle $fake $dir $T0 -WarningAction SilentlyContinue
            $s.Skipped | Should -BeNullOrEmpty
            @($s.Reviewed).Count | Should -Be 4
            Test-Path $lock | Should -BeFalse
        }

        It 'releases the lock when the cycle fails' {
            $fake = New-BulkLoad; $dir = New-StateDir
            $fake.Ado.QueryChanged = { param([datetime]$SinceUtc) throw 'ADO 401' }
            { Invoke-Cycle $fake $dir $T0 } | Should -Throw '*ADO 401*'
            Test-Path (Join-Path $dir 'monitor.lock') | Should -BeFalse
        }

        It 'reviews five due families over two cycles with cap 3, oldest first' {
            $fake = New-FakeAdo; $dir = New-StateDir
            foreach ($i in 1..5) { Set-FakeItem $fake (500 + $i) 'User Story' "US $i" $T0.AddMinutes(-120 + $i) -Description "d$i" }
            $s1 = Invoke-Cycle $fake $dir $T0 -Max 3
            @($s1.Reviewed) | Should -Be @(501, 502, 503)
            $s1.Deferred | Should -Be 2
            @($s1.Pending) | Should -Be @(504, 505)
            $s2 = Invoke-Cycle $fake $dir $T0.AddMinutes(30) -Max 3
            @($s2.Reviewed) | Should -Be @(504, 505)
            @($s2.Pending).Count | Should -Be 0
            Should -Invoke Invoke-FamilyReview -Times 5 -Exactly
        }

        It 'sends a failure card once, does not retry, and re-queues only after a new content change' {
            Mock Invoke-FamilyReview {
                [pscustomobject]@{ FamilyId = $FamilyId; Status = 'failed'; Verdict = $null; FolderPath = $null; OpenQuestions = @(); Error = 'forced failure'; LogPath = 'x.log' }
            } -ParameterFilter { $FamilyId -eq 200 }
            $fake = New-BulkLoad; $dir = New-StateDir
            Invoke-Cycle $fake $dir $T0 | Out-Null
            Should -Invoke New-FamilyCard -Times 1 -Exactly -ParameterFilter { $Result.FamilyId -eq 200 -and $Result.Status -eq 'failed' }
            $state = Read-MonitorState (Join-Path $dir 'monitor-state.json')
            $state.lastRuns['200'].status | Should -Be 'failed'
            $state.pending.ContainsKey('200') | Should -BeFalse

            @((Invoke-Cycle $fake $dir $T0.AddMinutes(30)).Reviewed).Count | Should -Be 0
            @((Invoke-Cycle $fake $dir $T0.AddMinutes(60)).Reviewed).Count | Should -Be 0

            Edit-FakeItem $fake 201 $T0.AddMinutes(61) @{ 'System.Title' = 'Pantalla de busqueda por RUT' }
            @((Invoke-Cycle $fake $dir $T0.AddMinutes(95)).Reviewed) | Should -Be @(200)
            Should -Invoke Invoke-FamilyReview -Times 2 -Exactly -ParameterFilter { $FamilyId -eq 200 }
        }

        It 'records a review that throws as a failed run with a failure card' {
            Mock Invoke-FamilyReview { throw 'claude not found' } -ParameterFilter { $FamilyId -eq 300 }
            $fake = New-BulkLoad; $dir = New-StateDir
            $s = Invoke-Cycle $fake $dir $T0
            @($s.Reviewed | Sort-Object) | Should -Be @(100, 200, 300, 400)
            Should -Invoke New-FamilyCard -Times 1 -Exactly -ParameterFilter { $Result.FamilyId -eq 300 -and $Result.Status -eq 'failed' -and $Result.Error -like '*claude not found*' }
        }
    }

    Context 'closed families' {
        It 'does not review a family whose root is <State>, posts no card and forgets it' -ForEach @(@{ State = 'Closed' }, @{ State = 'Removed' }) {
            $fake = New-FakeAdo; $dir = New-StateDir
            Set-FakeItem $fake 510 'User Story' 'Terminada' $T0.AddHours(-2) -Description 'd' -State $State
            Set-FakeItem $fake 511 'Task' 'Tarea' $T0.AddHours(-2) -Description 'd' -Parent 510
            $s = Invoke-Cycle $fake $dir $T0
            @($s.Reviewed).Count | Should -Be 0
            @($s.Closed) | Should -Be @(510)
            @($s.Pending).Count | Should -Be 0
            $s2 = Invoke-Cycle $fake $dir $T0.AddMinutes(30)
            @($s2.Closed).Count | Should -Be 0
            Should -Invoke Invoke-FamilyReview -Times 0 -Exactly
            Should -Invoke Send-FamilyCard -Times 0 -Exactly
            (Read-MonitorState (Join-Path $dir 'monitor-state.json')).pending.Count | Should -Be 0
        }

        It 'reviews a family whose root is <State>, even with a closed Task' -ForEach @(@{ State = 'New' }, @{ State = 'Active' }, @{ State = 'Resolved' }, @{ State = 'Estado propio' }) {
            $fake = New-FakeAdo; $dir = New-StateDir
            Set-FakeItem $fake 510 'User Story' 'Abierta' $T0.AddHours(-2) -Description 'd' -State $State
            Set-FakeItem $fake 511 'Task' 'Tarea' $T0.AddHours(-2) -Description 'd' -Parent 510 -State 'Closed'
            @((Invoke-Cycle $fake $dir $T0).Reviewed) | Should -Be @(510)
        }

        It 'skips a family deleted from ADO while it waited in the queue' {
            $fake = New-FakeAdo; $dir = New-StateDir
            Set-FakeItem $fake 510 'User Story' 'Borrada' $T0.AddMinutes(-5) -Description 'd'
            @((Invoke-Cycle $fake $dir $T0).Pending) | Should -Be @(510)
            $fake.Db.Remove(510)
            $s = Invoke-Cycle $fake $dir $T0.AddMinutes(30)
            @($s.Closed) | Should -Be @(510)
            Should -Invoke Invoke-FamilyReview -Times 0 -Exactly
        }

        It 'does not spend the cap on closed families' {
            $fake = New-FakeAdo; $dir = New-StateDir
            foreach ($i in 1..3) { Set-FakeItem $fake (520 + $i) 'User Story' "Cerrada $i" $T0.AddMinutes(-120 + $i) -Description "d$i" -State 'Closed' }
            foreach ($i in 4..5) { Set-FakeItem $fake (520 + $i) 'User Story' "Abierta $i" $T0.AddMinutes(-120 + $i) -Description "d$i" }
            $s = Invoke-Cycle $fake $dir $T0 -Max 1
            @($s.Closed | Sort-Object) | Should -Be @(521, 522, 523)
            @($s.Reviewed) | Should -Be @(524)
            @($s.Pending) | Should -Be @(525)
        }

        It 'queues a closed family again when it is reopened and its content changes' {
            $fake = New-FakeAdo; $dir = New-StateDir
            Set-FakeItem $fake 510 'User Story' 'Reabierta' $T0.AddHours(-2) -Description 'd' -State 'Closed'
            Invoke-Cycle $fake $dir $T0 | Out-Null
            Edit-FakeItem $fake 510 $T0.AddMinutes(1) @{ 'System.State' = 'Active'; 'System.Description' = 'nuevo alcance' }
            @((Invoke-Cycle $fake $dir $T0.AddMinutes(40)).Reviewed) | Should -Be @(510)
        }

        It 'reviews a closed family when it is asked for explicitly' {
            $fake = New-FakeAdo; $dir = New-StateDir
            Set-FakeItem $fake 510 'User Story' 'Terminada' $T0.AddHours(-2) -Description 'd' -State 'Closed'
            @((Invoke-Cycle $fake $dir $T0 -Explicit @(510)).Reviewed) | Should -Be @(510)
        }

        It 'keeps the queue when the state lookup fails, and asks nothing when no family is due' {
            $fake = New-FakeAdo; $dir = New-StateDir
            Set-FakeItem $fake 510 'User Story' 'Abierta' $T0.AddMinutes(-5) -Description 'd'
            Invoke-Cycle $fake $dir $T0 | Out-Null
            $fake.Calls.StatusIds.Count | Should -Be 0
            $good = $fake.Ado.GetFamilyStatus
            $fake.Ado.GetFamilyStatus = { param([int[]]$Ids) throw 'ADO 503' }
            { Invoke-Cycle $fake $dir $T0.AddMinutes(30) } | Should -Throw '*ADO 503*'
            Should -Invoke Invoke-FamilyReview -Times 0 -Exactly
            $fake.Ado.GetFamilyStatus = $good
            @((Invoke-Cycle $fake $dir $T0.AddMinutes(60)).Reviewed) | Should -Be @(510)
        }
    }

    Context 'interrupted cycle (RES-001 / REL-001)' {
        BeforeAll {
            function Start-Sleeper {
                $p = Start-Process -FilePath powershell.exe -ArgumentList '-NoProfile', '-Command', 'Start-Sleep -Seconds 120' -PassThru -WindowStyle Hidden
                return $p
            }
            function Set-Marker([string]$Dir, [int]$FamilyId, $ChildPid, $ChildStart) {
                $path = Join-Path $Dir 'monitor-state.json'
                $st = Read-MonitorState $path
                $st.inProgress = @{
                    familyId = $FamilyId; title = "Fam $FamilyId"; startedAt = (Format-MonitorUtc $T0)
                    pollerPid = 999999; pollerStartedAt = (Format-MonitorUtc $T0)
                    childPid = $ChildPid; childStartedAt = $(if ($ChildStart) { Format-MonitorUtc $ChildStart } else { $null })
                    keepPending = $false
                }
                Save-MonitorState -State $st -Path $path
            }
        }

        It 'records an in-progress marker with the child PID while reviewing and clears it afterwards' {
            $dir = New-StateDir
            $script:MarkerDir = $dir
            $script:SeenMarkers = New-Object System.Collections.Generic.List[object]
            Mock Invoke-FamilyReview {
                $path = Join-Path $script:MarkerDir 'monitor-state.json'
                $script:SeenMarkers.Add((Read-MonitorState $path).inProgress)
                & $OnStarted 4242 ([datetime]::SpecifyKind([datetime]'2026-11-30T12:00:05', [System.DateTimeKind]::Utc))
                $script:SeenMarkers.Add((Read-MonitorState $path).inProgress)
                [pscustomobject]@{ FamilyId = $FamilyId; Status = 'ok'; Verdict = 'APPROVED'; FolderPath = "reviews\demo\$FamilyId"; OpenQuestions = @(); Error = $null; LogPath = $null }
            }
            $fake = New-FakeAdo
            Set-FakeItem $fake 501 'User Story' 'US 1' $T0.AddHours(-2) -Description 'd1'
            Invoke-Cycle $fake $dir $T0 | Out-Null
            $script:SeenMarkers[0].familyId | Should -Be 501
            $script:SeenMarkers[0].pollerPid | Should -Be $PID
            $script:SeenMarkers[0].childPid | Should -BeNullOrEmpty
            $script:SeenMarkers[1].childPid | Should -Be 4242
            $script:SeenMarkers[1].childStartedAt | Should -Be '2026-11-30T12:00:05.000Z'
            (Read-MonitorState (Join-Path $dir 'monitor-state.json')).inProgress | Should -BeNullOrEmpty
        }

        It 'a killed cycle yields exactly one failure card on the next cycle, kills the orphan and never re-reviews' {
            $fake = New-BulkLoad; $dir = New-StateDir
            Invoke-Cycle $fake $dir $T0 -Max 1 | Out-Null   # reviews 100; 200, 300, 400 stay pending
            $sleeper = Start-Sleeper
            try {
                Set-Marker $dir 200 $sleeper.Id $sleeper.StartTime.ToUniversalTime()
                $s = Invoke-Cycle $fake $dir $T0.AddMinutes(30) -Max 1
                Should -Invoke New-FamilyCard -Times 1 -Exactly -ParameterFilter { $Result.FamilyId -eq 200 -and $Result.Status -eq 'failed' -and $Result.Error -eq 'interrupted (cycle killed)' }
                Should -Invoke Invoke-FamilyReview -Times 0 -Exactly -ParameterFilter { $FamilyId -eq 200 }
                $sleeper.WaitForExit(15000) | Should -BeTrue
                $state = Read-MonitorState (Join-Path $dir 'monitor-state.json')
                $state.inProgress | Should -BeNullOrEmpty
                $state.pending.ContainsKey('200') | Should -BeFalse
                $state.lastRuns['200'].status | Should -Be 'failed'
                $state.lastRuns['200'].error | Should -Be 'interrupted (cycle killed)'
                @($s.Reviewed) | Should -Be @(300)

                Invoke-Cycle $fake $dir $T0.AddMinutes(60) -Max 3 | Out-Null
                Should -Invoke Invoke-FamilyReview -Times 0 -Exactly -ParameterFilter { $FamilyId -eq 200 }
                Should -Invoke New-FamilyCard -Times 1 -Exactly -ParameterFilter { $Result.FamilyId -eq 200 }
            } finally {
                if (-not $sleeper.HasExited) { Stop-Process -Id $sleeper.Id -Force -ErrorAction SilentlyContinue }
            }
        }

        It 'does not kill a live process whose start time does not match the marker (PID reuse)' {
            $fake = New-BulkLoad; $dir = New-StateDir
            Invoke-Cycle $fake $dir $T0 -Max 1 | Out-Null
            $sleeper = Start-Sleeper
            try {
                Set-Marker $dir 200 $sleeper.Id $sleeper.StartTime.ToUniversalTime().AddHours(-3)
                Invoke-Cycle $fake $dir $T0.AddMinutes(30) -Max 1 | Out-Null
                $sleeper.HasExited | Should -BeFalse
                Should -Invoke New-FamilyCard -Times 1 -Exactly -ParameterFilter { $Result.FamilyId -eq 200 -and $Result.Error -eq 'interrupted (cycle killed)' }
            } finally {
                if (-not $sleeper.HasExited) { Stop-Process -Id $sleeper.Id -Force -ErrorAction SilentlyContinue }
            }
        }

        It 'register-scheduled-task.ps1 takes the execution time limit as a parameter covering the cycle (not run)' {
            $path = Join-Path $RepoRoot 'src\monitor\register-scheduled-task.ps1'
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
            $p = @($ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'ExecutionTimeLimitHours' })
            $p.Count | Should -Be 1
            [int]$p[0].DefaultValue.Value | Should -BeGreaterOrEqual 7   # 3 families x 120 min + margin
            $text = [System.IO.File]::ReadAllText($path)
            $text | Should -Not -Match 'New-TimeSpan -Hours 1\)'
            $text | Should -Match 'MultipleInstances IgnoreNew'
        }
    }

    Context 'monthly budget' {
        BeforeEach {
            $script:Cost = 4; $script:Launched = $true
            Mock Invoke-FamilyReview {
                [pscustomobject]@{ FamilyId = $FamilyId; Status = 'ok'; Verdict = 'APPROVED'; FolderPath = 'x'; OpenQuestions = @(); Error = $null; LogPath = $null; CostUsd = $script:Cost; Launched = $script:Launched }
            }
            Mock New-BudgetCard { @{ family = 0; budget = $true; spent = $SpentUsd; limit = $LimitUsd; waiting = $Waiting; project = $ProjectName; month = $Month } }
            $script:Dir = New-StateDir
            $script:Fake = New-BulkLoad   # due: 100, 200, 300, 400
            function Get-State { Read-MonitorState (Join-Path $script:Dir 'monitor-state.json') }
        }

        It 'without a budget reviews everything, records the spend and sends no notice' {
            $s = Invoke-Cycle $Fake $Dir $T0
            @($s.Reviewed).Count | Should -Be 4
            (Get-State).spend['2026-11'] | Should -Be 16
            (Get-State).lastRuns['100'].costUsd | Should -Be 4
            $s.Budget.LimitUsd | Should -BeNullOrEmpty
            Should -Invoke New-BudgetCard -Times 0 -Exactly
        }

        It 'stops mid-cycle when the budget is reached and keeps the rest pending' {
            $s = Invoke-Cycle $Fake $Dir $T0 -Budget 7.5
            @($s.Reviewed) | Should -Be @(100, 200)   # 4 < 7.5, then 8 >= 7.5: overshoot by one review
            @($s.Pending) | Should -Be @(300, 400)
            $s.Budget.Reached | Should -BeTrue
            $s.Budget.SpentUsd | Should -Be 8
            $s.Budget.Waiting | Should -Be 2
            Should -Invoke New-BudgetCard -Times 1 -Exactly -ParameterFilter { $ProjectName -eq 'demo' -and $Month -eq '2026-11' -and $SpentUsd -eq 8 -and $LimitUsd -eq 7.5 -and $Waiting -eq 2 }
        }

        It 'counts as waiting the due families beyond the per-cycle cap too' {
            Invoke-Cycle $Fake $Dir $T0 -Max 1 -Budget 4 | Out-Null
            Should -Invoke New-BudgetCard -Times 0 -Exactly   # the cap stopped that cycle, not the budget
            $s = Invoke-Cycle $Fake $Dir $T0.AddMinutes(30) -Max 1 -Budget 4
            $s.Budget.Waiting | Should -Be 3
            @($s.Pending) | Should -Be @(200, 300, 400)
        }

        It 'sends the notice once per month and limit, and again after the limit is raised' {
            Invoke-Cycle $Fake $Dir $T0 -Budget 4 | Out-Null
            Invoke-Cycle $Fake $Dir $T0.AddMinutes(30) -Budget 4 | Out-Null
            Should -Invoke New-BudgetCard -Times 1 -Exactly
            $s = Invoke-Cycle $Fake $Dir $T0.AddMinutes(60) -Budget 8
            @($s.Reviewed) | Should -Be @(200)
            Should -Invoke New-BudgetCard -Times 2 -Exactly
            Invoke-Cycle $Fake $Dir $T0.AddMinutes(90) -Budget 8.0 | Out-Null
            Invoke-Cycle $Fake $Dir $T0.AddMinutes(120) -Budget 4 | Out-Null
            Should -Invoke New-BudgetCard -Times 2 -Exactly
        }

        It 'sends no notice when the budget is spent but no family is due' {
            Invoke-Cycle $Fake $Dir $T0 -Budget 16 | Out-Null
            $s = Invoke-Cycle $Fake $Dir $T0.AddMinutes(30) -Budget 16
            $s.Budget.Reached | Should -BeTrue
            Should -Invoke New-BudgetCard -Times 0 -Exactly
        }

        It 'retries a notice that was not delivered on the next cycle, without throwing' {
            $script:FailNotice = 1
            Mock Send-FamilyCard {
                if ($Card.ContainsKey('budget') -and $script:FailNotice -gt 0) { $script:FailNotice--; throw 'webhook 500' }
            }
            Invoke-Cycle $Fake $Dir $T0 -Budget 4 -WarningAction SilentlyContinue | Out-Null
            (Get-State).budgetNotices.Count | Should -Be 0
            Invoke-Cycle $Fake $Dir $T0.AddMinutes(30) -Budget 4 | Out-Null
            (Get-State).budgetNotices.Count | Should -Be 1
            Invoke-Cycle $Fake $Dir $T0.AddMinutes(60) -Budget 4 | Out-Null
            Should -Invoke Send-FamilyCard -Times 2 -Exactly -ParameterFilter { $Card.ContainsKey('budget') }
        }

        It 'resumes the waiting families when the UTC month changes' {
            Invoke-Cycle $Fake $Dir $T0 -Budget 4 | Out-Null
            @((Invoke-Cycle $Fake $Dir ([datetime]'2026-11-30T23:59:00Z').ToUniversalTime() -Budget 4).Reviewed).Count | Should -Be 0
            $s = Invoke-Cycle $Fake $Dir ([datetime]'2026-12-01T00:01:00Z').ToUniversalTime() -Budget 8
            @($s.Reviewed) | Should -Be @(200, 300)
            (Get-State).spend['2026-11'] | Should -Be 4
            (Get-State).spend['2026-12'] | Should -Be 8
        }

        It 'counts 15 for a launched review of unknown cost and 0 for one that never launched' {
            $script:Cost = $null
            Invoke-Cycle $Fake $Dir $T0 -Max 1 | Out-Null
            (Get-State).spend['2026-11'] | Should -Be 15
            (Get-State).lastRuns['100'].costUsd | Should -BeNullOrEmpty
            $script:Launched = $false
            Invoke-Cycle $Fake $Dir $T0.AddMinutes(30) -Max 1 | Out-Null
            (Get-State).spend['2026-11'] | Should -Be 15
        }

        It 'counts 15 when the review throws after claude started, 0 when it throws before' {
            Mock Invoke-FamilyReview { if ($FamilyId -eq 100) { & $OnStarted 4242 ([datetime]::UtcNow) }; throw 'boom' }
            Invoke-Cycle $Fake $Dir $T0 -Max 2 | Out-Null
            (Get-State).spend['2026-11'] | Should -Be 15
        }

        It 'counts an interrupted review as <Expected> with child PID <ChildPid>, in the month it ran' -ForEach @(@{ ChildPid = 999999; Expected = 15 }, @{ ChildPid = $null; Expected = 0 }) {
            Invoke-Cycle $Fake $Dir $T0 -Max 1 | Out-Null
            $st = Get-State
            $st.inProgress = @{ familyId = 200; title = 'x'; startedAt = (Format-MonitorUtc $T0); cycleNow = (Format-MonitorUtc $T0); pollerPid = 999999; childPid = $ChildPid; childStartedAt = $null; keepPending = $false }
            Save-MonitorState -State $st -Path (Join-Path $Dir 'monitor-state.json')
            Invoke-Cycle $Fake $Dir $T0.AddDays(2) -Max 1 | Out-Null
            (Get-State).spend['2026-11'] | Should -Be (4 + $Expected)
            (Get-State).spend['2026-12'] | Should -Be 4
        }

        It 'never blocks an explicit run, but warns and records its spend' {
            Invoke-Cycle $Fake $Dir $T0 -Budget 4 | Out-Null
            $out = @(Invoke-Cycle $Fake $Dir $T0.AddMinutes(5) -Explicit @(300, 400) -Budget 4 3>&1)
            $s = @($out | Where-Object { $_ -isnot [System.Management.Automation.WarningRecord] })[-1]
            @($s.Reviewed) | Should -Be @(300, 400)
            ($out | Where-Object { $_ -is [System.Management.Automation.WarningRecord] } | Out-String) | Should -Match 'USD 4\.00'
            (Get-State).spend['2026-11'] | Should -Be 12
            Should -Invoke New-BudgetCard -Times 1 -Exactly   # only the first, polling cycle
        }

        It 'a dry run costs nothing and writes the notice to the dry-run folder' {
            Invoke-Cycle $Fake $Dir $T0 -DryRun -Max 1 | Out-Null
            $st = Get-State
            $st.spend.Count | Should -Be 0
            $st.spend['2026-11'] = 5
            Save-MonitorState -State $st -Path (Join-Path $Dir 'monitor-state.json')
            Invoke-Cycle $Fake $Dir $T0.AddMinutes(30) -DryRun -Budget 5 | Out-Null
            Should -Invoke Send-FamilyCard -Times 1 -Exactly -ParameterFilter { $Card.ContainsKey('budget') -and $DryRunDir -eq (Join-Path $Dir 'dry-run-cards') }
        }
    }

    Context 'step 5: one card per reviewed family' {
        It 'sends exactly one card per reviewed family and none for families not reviewed' {
            $fake = New-BulkLoad; $dir = New-StateDir
            $s = Invoke-Cycle $fake $dir $T0 -Max 2
            @($s.Reviewed) | Should -Be @(100, 200)
            Should -Invoke Send-FamilyCard -Times 2 -Exactly
            Should -Invoke New-FamilyCard -Times 1 -Exactly -ParameterFilter { $Result.FamilyId -eq 100 -and $FamilyTitle -eq 'Exportar guia de despacho' }
            Should -Invoke New-FamilyCard -Times 1 -Exactly -ParameterFilter { $Result.FamilyId -eq 200 -and $FamilyTitle -eq 'Consultar facturas' }
            Should -Invoke New-FamilyCard -Times 0 -Exactly -ParameterFilter { $Result.FamilyId -in 300, 400 }
            @($s.Cards) | Should -Be @('card-100.json', 'card-200.json')
        }

        It 'a card failure is recorded and does not stop the cycle or requeue the family' {
            Mock Send-FamilyCard { throw 'webhook 500' } -ParameterFilter { $Card.family -eq 100 }
            $fake = New-BulkLoad; $dir = New-StateDir
            $s = Invoke-Cycle $fake $dir $T0 -WarningAction SilentlyContinue
            @($s.Reviewed).Count | Should -Be 4
            $state = Read-MonitorState (Join-Path $dir 'monitor-state.json')
            $state.lastRuns['100'].cardSent | Should -BeFalse
            $state.lastRuns['100'].cardError | Should -Match 'webhook 500'
            $state.pending.Count | Should -Be 0
        }

        It 'retries an undelivered card on the next cycle once, without re-running the review (RES-003)' {
            $script:Fail100 = 1
            Mock Send-FamilyCard {
                if ($Card -and $Card.family -eq 100 -and $script:Fail100 -gt 0) { $script:Fail100--; throw 'webhook 500' }
                if ($CardJson) { 'retried.json' } else { "card-$($Card.family).json" }
            }
            $fake = New-BulkLoad; $dir = New-StateDir
            Invoke-Cycle $fake $dir $T0 -WarningAction SilentlyContinue | Out-Null
            $state = Read-MonitorState (Join-Path $dir 'monitor-state.json')
            $state.pendingCards['100'].attempts | Should -Be 1
            $state.pendingCards['100'].cardJson | Should -Match '"family":\s*100'

            Invoke-Cycle $fake $dir $T0.AddMinutes(30) | Out-Null
            Should -Invoke Send-FamilyCard -Times 1 -Exactly -ParameterFilter { $CardJson -match '"family":\s*100' }
            Should -Invoke Invoke-FamilyReview -Times 4 -Exactly
            $state = Read-MonitorState (Join-Path $dir 'monitor-state.json')
            $state.pendingCards.Count | Should -Be 0
            $state.lastRuns['100'].cardSent | Should -BeTrue
            $state.lastRuns['100'].cardError | Should -BeNullOrEmpty

            Invoke-Cycle $fake $dir $T0.AddMinutes(60) | Out-Null
            Should -Invoke Send-FamilyCard -Times 1 -Exactly -ParameterFilter { $CardJson -match '"family":\s*100' }
        }

        It 'stops retrying an undelivered card after 3 attempts in total and flags it (RES-003)' {
            Mock Send-FamilyCard {
                if (($Card -and $Card.family -eq 100) -or ($CardJson -match '"family":\s*100')) { throw 'webhook 500' }
                "card-$($Card.family).json"
            }
            $fake = New-BulkLoad; $dir = New-StateDir
            Invoke-Cycle $fake $dir $T0 -WarningAction SilentlyContinue | Out-Null
            Invoke-Cycle $fake $dir $T0.AddMinutes(30) -WarningAction SilentlyContinue | Out-Null
            $out = @(Invoke-Cycle $fake $dir $T0.AddMinutes(60) -WarningAction SilentlyContinue 6>&1) | Out-String
            $out | Should -Match 'familia 100 no entregada tras 3 intentos'
            Invoke-Cycle $fake $dir $T0.AddMinutes(90) -WarningAction SilentlyContinue | Out-Null
            Should -Invoke Send-FamilyCard -Times 1 -Exactly -ParameterFilter { $Card -and $Card.family -eq 100 }
            Should -Invoke Send-FamilyCard -Times 2 -Exactly -ParameterFilter { $CardJson -match '"family":\s*100' }
            Should -Invoke Invoke-FamilyReview -Times 4 -Exactly
            $state = Read-MonitorState (Join-Path $dir 'monitor-state.json')
            $state.pendingCards['100'].attempts | Should -Be 3
            $state.pendingCards['100'].cardError | Should -BeTrue
            $state.pendingCards['100'].lastError | Should -Match 'webhook 500'
        }

        It 'dry run: no headless review, cards go to the dry-run folder' {
            $fake = New-BulkLoad; $dir = New-StateDir
            $s = Invoke-Cycle $fake $dir $T0 -DryRun
            @($s.Reviewed).Count | Should -Be 4
            Should -Invoke Invoke-FamilyReview -Times 0 -Exactly
            Should -Invoke Send-FamilyCard -Times 4 -Exactly -ParameterFilter { $DryRunDir -eq (Join-Path $dir 'dry-run-cards') }
            Should -Invoke New-FamilyCard -Times 4 -Exactly -ParameterFilter { $Result.Status -eq 'dry-run' }
        }
    }
}

Describe 'poll-and-evaluate.ps1 cycle log (RES-002)' {
    It 'writes a per-day cycle log and an aborting error lands in it with a timestamp' {
        $script = Join-Path $RepoRoot 'src\monitor\poll-and-evaluate.ps1'
        $stateDir = Join-Path $TestDrive 'state-log'
        $cfgRoot = Join-Path $TestDrive 'cfg-empty'
        New-Item -ItemType Directory -Path $cfgRoot -Force | Out-Null
        $out = & powershell -NoProfile -ExecutionPolicy Bypass -File $script -Project example -StateDir $stateDir -ConfigRoot $cfgRoot 2>&1 | Out-String
        $LASTEXITCODE | Should -Not -Be 0
        $out | Should -Match 'config.ps1 not found'
        $logs = @(Get-ChildItem -LiteralPath (Join-Path $stateDir 'logs') -Filter 'cycle-*.log')
        $logs.Count | Should -Be 1
        $logs[0].Name | Should -Match '^cycle-\d{4}-\d{2}-\d{2}\.log$'
        $text = [System.IO.File]::ReadAllText($logs[0].FullName)
        $text | Should -Match '\(error\) \d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z .*config\.ps1 not found'
        # A second run appends to the same day file (transcript stopped, file not locked).
        & powershell -NoProfile -ExecutionPolicy Bypass -File $script -Project example -StateDir $stateDir -ConfigRoot $cfgRoot 2>&1 | Out-Null
        $text2 = [System.IO.File]::ReadAllText($logs[0].FullName)
        ([regex]::Matches($text2, 'config\.ps1 not found')).Count | Should -BeGreaterOrEqual 2
    }
}

Describe 'poll-and-evaluate.ps1 dry-run guard' {
    It 'refuses -DryRun without -StateDir and with the default state folder, before loading config' {
        $script = Join-Path $RepoRoot 'src\monitor\poll-and-evaluate.ps1'
        $out1 = & powershell -NoProfile -ExecutionPolicy Bypass -File $script -Project example -DryRun 2>&1 | Out-String
        $LASTEXITCODE | Should -Not -Be 0
        $out1 | Should -Match 'requires -StateDir'
        $out2 = & powershell -NoProfile -ExecutionPolicy Bypass -File $script -Project example -DryRun -StateDir (Join-Path $RepoRoot 'state\example') 2>&1 | Out-String
        $LASTEXITCODE | Should -Not -Be 0
        $out2 | Should -Match 'refuses the default state folder'
    }
}
