<#
  Pester 5 tests for src/monitor/lib/detection.ps1 (pure functions: hash, family, state, quiet
  period, cap, lock). No network.
  Run: powershell -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -MinimumVersion 5.0; Invoke-Pester -Path tests/monitor -Output Detailed"
  Pure ASCII on purpose (Windows PowerShell 5.1 reads BOM-less .ps1 files as Windows-1252).
#>

BeforeAll {
    Set-StrictMode -Version Latest
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
    . (Join-Path $RepoRoot 'src\monitor\lib\detection.ps1')
    $script:T0 = [datetime]::SpecifyKind([datetime]'2026-11-30T12:00:00', [System.DateTimeKind]::Utc)

    function New-Rec([int]$Id, [int]$Fam, [string]$Hash, [datetime]$Changed) {
        return [pscustomobject]@{ Id = $Id; FamilyId = $Fam; FamilyTitle = "F$Fam"; Hash = $Hash; ChangedDate = $Changed }
    }
}

Describe 'content hash' {
    It 'is stable and ignores pure formatting (tags, entities, whitespace)' {
        $a = Get-MonitorContentHash -Title 'Exportar  guia' -Description '<div>Hola&nbsp;<b>mundo</b></div><div>linea 2</div>'
        $b = Get-MonitorContentHash -Title 'Exportar guia ' -Description 'Hola mundo<br/>linea 2'
        $a | Should -Be $b
        $a | Should -Match '^[0-9a-f]{64}$'
    }

    It 'changes when title, description or acceptance criteria change' {
        $base = Get-MonitorContentHash -Title 'T' -Description 'D' -AcceptanceCriteria 'A'
        Get-MonitorContentHash -Title 'T2' -Description 'D' -AcceptanceCriteria 'A' | Should -Not -Be $base
        Get-MonitorContentHash -Title 'T' -Description 'D2' -AcceptanceCriteria 'A' | Should -Not -Be $base
        Get-MonitorContentHash -Title 'T' -Description 'D' -AcceptanceCriteria 'A2' | Should -Not -Be $base
    }

    It 'does not confuse description text with acceptance text' {
        Get-MonitorContentHash -Title 'T' -Description 'X' | Should -Not -Be (Get-MonitorContentHash -Title 'T' -AcceptanceCriteria 'X')
    }

    It 'treats acceptance criteria equal to the process default as empty' {
        $default = '<ul><li>Given ... when ... then</li></ul>'
        $empty = Get-MonitorContentHash -Title 'T' -Description 'D' -AcDefault $default
        Get-MonitorContentHash -Title 'T' -Description 'D' -AcceptanceCriteria $default -AcDefault $default | Should -Be $empty
        Get-MonitorContentHash -Title 'T' -Description 'D' -AcceptanceCriteria '<div>Given ... when ... then</div>' -AcDefault $default | Should -Be $empty
        Get-MonitorContentHash -Title 'T' -Description 'D' -AcceptanceCriteria 'Criterio real' -AcDefault $default | Should -Not -Be $empty
    }
}

Describe 'family resolution' {
    It 'uses the parent only when the parent is a verified User Story' {
        $us = [pscustomobject]@{ Id = 10; Type = 'User Story'; ParentId = 5 }
        $task = [pscustomobject]@{ Id = 11; Type = 'Task'; ParentId = 10 }
        $orphan = [pscustomobject]@{ Id = 12; Type = 'Task'; ParentId = $null }
        $underFeature = [pscustomobject]@{ Id = 13; Type = 'Task'; ParentId = 5 }
        $unknownParent = [pscustomobject]@{ Id = 14; Type = 'Task'; ParentId = 77 }
        $types = @{ 10 = 'User Story'; 5 = 'Feature' }
        Resolve-MonitorFamilyId -Item $us -ParentTypes $types | Should -Be 10
        Resolve-MonitorFamilyId -Item $task -ParentTypes $types | Should -Be 10
        Resolve-MonitorFamilyId -Item $orphan -ParentTypes $types | Should -Be 12
        Resolve-MonitorFamilyId -Item $underFeature -ParentTypes $types | Should -Be 13
        Resolve-MonitorFamilyId -Item $unknownParent -ParentTypes $types | Should -Be 14
    }
}

Describe 'baseline scope and created date (REL-002 / RES-004)' {
    It 'decides whether an item was in the monitored scope from its fields' {
        $f = { param($Area, $Type, $Tp = 'Proj') [pscustomobject]@{ 'System.AreaPath' = $Area; 'System.WorkItemType' = $Type; 'System.TeamProject' = $Tp } }
        $types = @('User Story', 'Task')
        Test-MonitorItemInScope -Fields (& $f 'Proj\Equipo' 'Task') -AreaPath 'Proj\Equipo' -ProjectName 'Proj' -WorkItemTypes $types | Should -BeTrue
        Test-MonitorItemInScope -Fields (& $f 'proj\equipo\Sub' 'User Story') -AreaPath 'Proj\Equipo' -ProjectName 'Proj' -WorkItemTypes $types | Should -BeTrue
        Test-MonitorItemInScope -Fields (& $f 'Proj\EquipoB' 'Task') -AreaPath 'Proj\Equipo' -ProjectName 'Proj' -WorkItemTypes $types | Should -BeFalse
        Test-MonitorItemInScope -Fields (& $f 'Proj\Otro' 'Task') -AreaPath 'Proj\Equipo' -ProjectName 'Proj' -WorkItemTypes $types | Should -BeFalse
        Test-MonitorItemInScope -Fields (& $f 'Proj\Equipo' 'Bug') -AreaPath 'Proj\Equipo' -ProjectName 'Proj' -WorkItemTypes $types | Should -BeFalse
        Test-MonitorItemInScope -Fields (& $f 'Proj' 'Task') -AreaPath 'Proj\Equipo' -ProjectName 'Proj' -WorkItemTypes $types | Should -BeFalse
        Test-MonitorItemInScope -Fields (& $f 'Proj' 'Task') -AreaPath 'Proj\Equipo' -ProjectName 'Proj' -WorkItemTypes $types -IncludeProjectRoot | Should -BeTrue
        Test-MonitorItemInScope -Fields (& $f 'Proj\Equipo' 'Task' 'Otro') -AreaPath 'Proj\Equipo' -ProjectName 'Proj' -WorkItemTypes $types | Should -BeFalse
    }

    It 'carries System.CreatedDate as UTC and sets baselineAt when the state is created' {
        $raw = [pscustomobject]@{ id = 5; fields = [pscustomobject]@{ 'System.WorkItemType' = 'Task'; 'System.Title' = 'T'; 'System.CreatedDate' = '2026-10-01T08:00:00Z' } }
        (ConvertTo-MonitorItem -Raw $raw).CreatedDate | Should -Be ([datetime]::SpecifyKind([datetime]'2026-10-01T08:00:00', [System.DateTimeKind]::Utc))
        (New-MonitorState -Now $T0).baselineAt | Should -Be (Format-MonitorUtc $T0)
    }

    It 'falls back to createdAt for a state written before baselineAt existed' {
        $p = Join-Path $TestDrive 'old-state.json'
        [System.IO.File]::WriteAllText($p, '{"schemaVersion":1,"createdAt":"2026-11-20T10:00:00.000Z","cursor":{"lastChangedDate":null},"items":{},"pending":{},"lastRuns":{}}')
        (Read-MonitorState $p).baselineAt | Should -Be '2026-11-20T10:00:00.000Z'
    }
}

Describe 'state update, quiet period and cap' {
    It 'queues new items once per family and ignores an identical second pass' {
        $s = New-MonitorState -Now $T0
        $recs = @((New-Rec 1 1 'h1' $T0.AddHours(-2)), (New-Rec 2 1 'h2' $T0.AddHours(-2)), (New-Rec 3 3 'h3' $T0.AddHours(-2)))
        @(Update-MonitorStateItems -State $s -Items $recs -Now $T0).Count | Should -Be 3
        @($s.pending.Keys | Sort-Object) | Should -Be @('1', '3')
        @(Update-MonitorStateItems -State $s -Items $recs -Now $T0).Count | Should -Be 0
    }

    It 'updates changedDate without queueing when only non-content fields moved' {
        $s = New-MonitorState -Now $T0
        Update-MonitorStateItems -State $s -Items @(New-Rec 1 1 'h1' $T0.AddHours(-2)) -Now $T0 | Out-Null
        $s.pending.Clear()
        @(Update-MonitorStateItems -State $s -Items @(New-Rec 1 1 'h1' $T0.AddHours(-1)) -Now $T0).Count | Should -Be 0
        $s.pending.Count | Should -Be 0
        $s.items['1'].changedDate | Should -Be (Format-MonitorUtc $T0.AddHours(-1))
    }

    It 'records hashes without queueing in baseline mode' {
        $s = New-MonitorState -Now $T0
        @(Update-MonitorStateItems -State $s -Items @(New-Rec 1 1 'h1' $T0) -Now $T0 -Baseline).Count | Should -Be 0
        $s.items.ContainsKey('1') | Should -BeTrue
        $s.pending.Count | Should -Be 0
    }

    It 'resets lastContentChange on a new change and respects the quiet period' {
        $s = New-MonitorState -Now $T0
        Update-MonitorStateItems -State $s -Items @(New-Rec 1 1 'a' $T0) -Now $T0 | Out-Null
        Update-MonitorStateItems -State $s -Items @(New-Rec 1 1 'b' $T0.AddMinutes(20)) -Now $T0.AddMinutes(25) | Out-Null
        $s.pending['1'].lastContentChange | Should -Be (Format-MonitorUtc $T0.AddMinutes(20))
        (Get-MonitorDueFamilies -State $s -Now $T0.AddMinutes(49) -QuietMinutes 30).Due.Count | Should -Be 0
        (Get-MonitorDueFamilies -State $s -Now $T0.AddMinutes(50) -QuietMinutes 30).Due.Count | Should -Be 1
    }

    It 'returns the oldest due families first, capped' {
        $s = New-MonitorState -Now $T0
        $recs = @(foreach ($i in 1..5) { New-Rec $i $i "h$i" $T0.AddMinutes(-100 + $i) })
        Update-MonitorStateItems -State $s -Items $recs -Now $T0 | Out-Null
        $d = Get-MonitorDueFamilies -State $s -Now $T0 -QuietMinutes 30 -Max 3
        @($d.Due | ForEach-Object { $_.FamilyId }) | Should -Be @(1, 2, 3)
        $d.Deferred | Should -Be 2
    }

    It 'removes the family from pending on any outcome and records it' {
        $s = New-MonitorState -Now $T0
        Update-MonitorStateItems -State $s -Items @(New-Rec 1 1 'a' $T0) -Now $T0 | Out-Null
        Set-MonitorFamilyOutcome -State $s -FamilyId 1 -Result ([pscustomobject]@{ Status = 'failed'; Verdict = $null; Error = 'boom'; FolderPath = $null; LogPath = 'x.log' }) -Now $T0
        $s.pending.Count | Should -Be 0
        $s.lastRuns['1'].status | Should -Be 'failed'
        $s.lastRuns['1'].error | Should -Be 'boom'
    }

    It 'round-trips through JSON with schema version' {
        $s = New-MonitorState -Now $T0
        Update-MonitorStateItems -State $s -Items @(New-Rec 7 7 'a' $T0) -Now $T0 | Out-Null
        $p = Join-Path $TestDrive 'rt\monitor-state.json'
        Save-MonitorState -State $s -Path $p
        Save-MonitorState -State $s -Path $p
        $r = Read-MonitorState -Path $p
        $r.schemaVersion | Should -Be 1
        $r.items['7'].hash | Should -Be 'a'
        $r.pending['7'].familyId | Should -Be 7
        Test-Path "$p.tmp" | Should -BeFalse
    }

    It 'refuses an unknown schema version' {
        $p = Join-Path $TestDrive 'bad-state.json'
        [System.IO.File]::WriteAllText($p, '{"schemaVersion":99}')
        { Read-MonitorState -Path $p } | Should -Throw '*schemaVersion*'
    }
}

Describe 'config key rootWorkItemIds' {
    It 'is empty when the key is absent' {
        @(Get-MonitorRootWorkItemIds -Config ('{ "areaPath": "x" }' | ConvertFrom-Json)).Count | Should -Be 0
    }

    It 'returns the configured IDs once each' {
        @(Get-MonitorRootWorkItemIds -Config ('{ "rootWorkItemIds": [1001] }' | ConvertFrom-Json)) | Should -Be @(1001)
        @(Get-MonitorRootWorkItemIds -Config ('{ "rootWorkItemIds": [1001, 2001, 1001] }' | ConvertFrom-Json)) | Should -Be @(1001, 2001)
    }

    It 'rejects a malformed value: <Json>' -ForEach @(
        @{ Json = 'null' }, @{ Json = '[]' }, @{ Json = '1001' }, @{ Json = '"1001"' }, @{ Json = '["1001"]' }, @{ Json = '[1001, null]' },
        @{ Json = '[0]' }, @{ Json = '[-5]' }, @{ Json = '[1001.5]' }, @{ Json = '[true]' }, @{ Json = '[99999999999]' }, @{ Json = '{}' }, @{ Json = '[[1001]]' }
    ) {
        { Get-MonitorRootWorkItemIds -Config ("{ `"rootWorkItemIds`": $Json }" | ConvertFrom-Json) } | Should -Throw '*rootWorkItemIds*'
    }

    It 'rejects more IDs than one read can verify' {
        { Get-MonitorRootWorkItemIds -Config ([pscustomobject]@{ rootWorkItemIds = @(1..201) }) } | Should -Throw '*rootWorkItemIds*200*'
    }
}

Describe 'scope by root work items' {
    It 'builds a recursive parent-to-child link query' {
        $q = Get-MonitorDescendantsQuery -RootIds @(1001, 2001)
        $q | Should -Match 'FROM WorkItemLinks'
        $q | Should -Match ([regex]::Escape('[Source].[System.Id] IN (1001, 2001)'))
        $q | Should -Match ([regex]::Escape("[System.Links.LinkType] = 'System.LinkTypes.Hierarchy-Forward'"))
        $q | Should -Match ([regex]::Escape('MODE (Recursive)'))
    }

    It 'keeps descendants at any depth and drops the rest' {
        # 1001 Epic > 1010 Feature > 1100 User Story > 1101 Task. The root row has no source or rel.
        $r = '{ "workItemRelations": [ { "rel": null, "source": null, "target": { "id": 1001 } },
            { "rel": "System.LinkTypes.Hierarchy-Forward", "source": { "id": 1001 }, "target": { "id": 1010 } },
            { "rel": "System.LinkTypes.Hierarchy-Forward", "source": { "id": 1010 }, "target": { "id": 1100 } },
            { "source": { "id": 1100 }, "target": { "id": 1101 } } ] }' | ConvertFrom-Json
        $scope = @(Get-MonitorLinkTargetIds -Response $r)
        $scope | Should -Be @(1001, 1010, 1100, 1101)
        @(Select-MonitorIdsInScope -Ids @(5000, 1101, 1100, 5001) -ScopeIds $scope) | Should -Be @(1101, 1100)
        @(Select-MonitorIdsInScope -Ids @(5000) -ScopeIds $scope).Count | Should -Be 0
        @(Select-MonitorIdsInScope -Ids @() -ScopeIds $scope).Count | Should -Be 0
    }

    It 'reads a response without relations as no descendants' -ForEach @(@{ Json = '{}' }, @{ Json = '{ "workItemRelations": null }' }, @{ Json = '{ "workItemRelations": [] }' }) {
        @(Get-MonitorLinkTargetIds -Response ($Json | ConvertFrom-Json)).Count | Should -Be 0
    }

    It 'throws naming the roots that do not exist' {
        $found = @([pscustomobject]@{ id = 1001 }, $null)   # errorPolicy omit gives null for a missing item
        { Assert-MonitorRootsExist -RootIds @(1001) -RawItems $found } | Should -Not -Throw
        { Assert-MonitorRootsExist -RootIds @(1001, 2001, 3001) -RawItems $found } | Should -Throw '*rootWorkItemIds*2001, 3001*'
        { Assert-MonitorRootsExist -RootIds @(1001) -RawItems @() } | Should -Throw '*1001*'
    }
}

Describe 'config key monthlyBudgetUsd' {
    It 'is 0 (no limit) when the key is absent' {
        Get-MonitorMonthlyBudget -Config ('{ "areaPath": "x" }' | ConvertFrom-Json) | Should -Be 0
    }

    It 'accepts positive numbers: <Json>' -ForEach @(@{ Json = '100'; Value = 100 }, @{ Json = '99.5'; Value = 99.5 }, @{ Json = '1e2'; Value = 100 }) {
        Get-MonitorMonthlyBudget -Config ("{ `"monthlyBudgetUsd`": $Json }" | ConvertFrom-Json) | Should -Be $Value
    }

    It 'rejects a malformed value: <Json>' -ForEach @(
        @{ Json = 'null' }, @{ Json = '""' }, @{ Json = '"100"' }, @{ Json = '0' }, @{ Json = '-1' }, @{ Json = 'true' }, @{ Json = '[100]' }, @{ Json = '[]' }, @{ Json = '{}' }, @{ Json = '1e300' }
    ) {
        { Get-MonitorMonthlyBudget -Config ("{ `"monthlyBudgetUsd`": $Json }" | ConvertFrom-Json) } | Should -Throw '*monthlyBudgetUsd*'
    }
}

Describe 'monthly spend' {
    It 'accumulates per UTC month: known cost as is, unknown cost as 15, not launched as 0' {
        $s = New-MonitorState -Now $T0
        Add-MonitorSpend -State $s -Result ([pscustomobject]@{ Launched = $true; CostUsd = 2.25 }) -At $T0
        Add-MonitorSpend -State $s -Result ([pscustomobject]@{ Launched = $true; CostUsd = $null }) -At $T0
        Add-MonitorSpend -State $s -Result ([pscustomobject]@{ Launched = $false; CostUsd = $null }) -At $T0
        Add-MonitorSpend -State $s -Result ([pscustomobject]@{ Status = 'dry-run' }) -At $T0
        Add-MonitorSpend -State $s -Result ([pscustomobject]@{ Launched = $true; CostUsd = 1 }) -At '2026-12-01T00:00:00Z'
        $s.spend['2026-11'] | Should -Be 17.25
        $s.spend['2026-12'] | Should -Be 1
        (Get-MonitorBudgetStatus -State $s -Now $T0 -LimitUsd 17.25).Reached | Should -BeTrue
        (Get-MonitorBudgetStatus -State $s -Now $T0 -LimitUsd 17.26).Reached | Should -BeFalse
        (Get-MonitorBudgetStatus -State $s -Now $T0 -LimitUsd 0).Reached | Should -BeFalse
    }

    It 'loads a state written before the spend existed' {
        $p = Join-Path $TestDrive 'no-spend.json'
        [System.IO.File]::WriteAllText($p, '{"schemaVersion":1,"createdAt":"2026-11-20T10:00:00.000Z","cursor":{"lastChangedDate":null},"items":{},"pending":{},"lastRuns":{}}')
        $s = Read-MonitorState $p
        (Get-MonitorBudgetStatus -State $s -Now $T0 -LimitUsd 10).SpentUsd | Should -Be 0
        Add-MonitorSpend -State $s -Result ([pscustomobject]@{ Launched = $true; CostUsd = 3 }) -At $T0
        $s.spend['2026-11'] | Should -Be 3
        $s.schemaVersion | Should -Be 1
    }

    It 'formats and stores amounts with a decimal point whatever the machine locale' {
        $old = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = 'es-CL'
            Format-MonitorUsd 1234.5 | Should -BeExactly '1234.50'
            $s = New-MonitorState -Now $T0
            Add-MonitorSpend -State $s -Result ([pscustomobject]@{ Launched = $true; CostUsd = 7.125 }) -At $T0
            $p = Join-Path $TestDrive 'culture.json'
            Save-MonitorState -State $s -Path $p
            [System.IO.File]::ReadAllText($p) | Should -Match '"2026-11":\s*7\.125'
            (Read-MonitorState $p).spend['2026-11'] | Should -Be 7.125
        } finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $old }
    }
}

Describe 'run lock' {
    It 'is exclusive while the owner is alive and released by its owner' {
        $p = Join-Path $TestDrive 'lock1\monitor.lock'
        (Enter-MonitorLock -Path $p).Acquired | Should -BeTrue
        (Enter-MonitorLock -Path $p).Acquired | Should -BeFalse
        Exit-MonitorLock -Path $p
        Test-Path $p | Should -BeFalse
    }

    It 'takes over a lock left by a dead process' {
        $proc = Start-Process -FilePath cmd.exe -ArgumentList '/c', 'exit' -PassThru -WindowStyle Hidden
        $proc.WaitForExit()
        $p = Join-Path $TestDrive 'lock2\monitor.lock'
        New-Item -ItemType Directory -Path (Split-Path $p) -Force | Out-Null
        [System.IO.File]::WriteAllText($p, (@{ pid = $proc.Id; host = 'x'; startedAt = (Format-MonitorUtc $T0) } | ConvertTo-Json -Compress))
        $r = Enter-MonitorLock -Path $p -WarningAction SilentlyContinue
        $r.Acquired | Should -BeTrue
        $r.TookOverStale | Should -BeTrue
        Exit-MonitorLock -Path $p
    }
}
