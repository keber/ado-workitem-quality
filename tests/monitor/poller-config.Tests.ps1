<#
  Pester 5 tests of the wiring of poll-and-evaluate.ps1 (rootWorkItemIds, monthlyBudgetUsd,
  teamsWebhookEnvVar): child processes against a fake ADO. Live runs post to the fake too, and
  their PATH has no claude, so a review can only end as a failure card. The test config.ps1 defines Invoke-RestMethod, so no
  request leaves the machine; ADO_AUTH_MODE=Pat keeps Git Credential Manager out. Pure ASCII.
#>

BeforeAll {
    Set-StrictMode -Version Latest
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
    $script:Poller = Join-Path $script:RepoRoot 'src\monitor\poll-and-evaluate.ps1'

    # 1001 Epic > 1010 Feature > 1100 User Story > 1101 Task; 5000 User Story elsewhere.
    $script:FakeConfigPs1 = @'
$env:ADO_ORG = 'contoso'; $env:ADO_PROJECT = 'contoso-platform'; $env:ADO_PAT = 'fake'; $env:ADO_AUTH_MODE = 'Pat'
Remove-Item Env:\TEAMS_WEBHOOK_URL* -ErrorAction SilentlyContinue
function Invoke-RestMethod {
    param($Method, $Uri, $Headers, $Body, $ContentType, $ErrorAction)
    $text = if ($Body) { [System.Text.Encoding]::UTF8.GetString($Body) } else { '' }
    [System.IO.File]::AppendAllText($env:FAKE_ADO_LOG, "$Uri $($text -replace '\s+', ' ')`n")
    [System.IO.File]::AppendAllText($env:FAKE_ADO_LOG, "hookVars=$(@(Get-ChildItem Env: | Where-Object { $_.Name -like 'TEAMS_WEBHOOK_URL*' }).Count)`n")
    $types = @{ 1001 = 'Epic'; 1010 = 'Feature'; 1100 = 'User Story'; 1101 = 'Task'; 5000 = 'User Story' }
    $parents = @{ 1010 = 1001; 1100 = 1010; 1101 = 1100 }
    if ($Uri -match '/wiql') {
        if ($text -match 'WorkItemLinks') {
            if ($env:FAKE_ADO_NO_LINKS) { return ('{"workItemRelations":[]}' | ConvertFrom-Json) }
            return ('{"workItemRelations":[{"rel":null,"source":null,"target":{"id":1001}},{"source":{"id":1001},"target":{"id":1010}},{"source":{"id":1010},"target":{"id":1100}},{"source":{"id":1100},"target":{"id":1101}}]}' | ConvertFrom-Json)
        }
        if ($env:FAKE_ADO_QUIET) { return ('{"workItems":[]}' | ConvertFrom-Json) }
        return ('{"workItems":[{"id":1101},{"id":5000}]}' | ConvertFrom-Json)
    }
    if ($Uri -match '/workitemsbatch') {
        $value = @(foreach ($id in ($text | ConvertFrom-Json).ids) {
                if (-not $types.ContainsKey([int]$id)) { $null; continue }
                $f = @{ 'System.WorkItemType' = $types[[int]$id]; 'System.Title' = "Item $id"; 'System.State' = 'New'; 'System.TeamProject' = 'contoso-platform'
                    'System.ChangedDate' = '2026-12-10T10:00:00Z'; 'System.CreatedDate' = '2026-12-10T10:00:00Z' }
                if ($parents.ContainsKey([int]$id)) { $f['System.Parent'] = $parents[[int]$id] }
                [pscustomobject]@{ id = [int]$id; fields = [pscustomobject]$f }
            })
        return [pscustomobject]@{ value = $value }
    }
    if ($Uri -match '/states') { return ('{"value":[{"name":"New","category":"Proposed"}]}' | ConvertFrom-Json) }
    return ('{"value":[]}' | ConvertFrom-Json)
}
'@

    function Invoke-Poller([string]$ExtraJson, [string[]]$More = @(), [string]$Hooks = '', [string]$StateJson = '', [switch]$Live) {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $root 'projects\demo') -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $root 'config.ps1'), $script:FakeConfigPs1 + "`n" + $Hooks)
        New-Item -ItemType Directory -Path (Join-Path $root 'st') -Force | Out-Null
        if ($StateJson) { [System.IO.File]::WriteAllText((Join-Path $root 'st\monitor-state.json'), $StateJson) }
        [System.IO.File]::WriteAllText((Join-Path $root 'projects\demo\config.json'),
            '{ "areaPath": "contoso-platform", "workItemTypes": ["User Story", "Task"]' + $ExtraJson + ' }')
        $env:FAKE_ADO_LOG = Join-Path $root 'ado.log'
        [System.IO.File]::WriteAllText($env:FAKE_ADO_LOG, '')
        $mode = @(if (-not $Live) { '-DryRun' })
        $path = $env:PATH
        try {
            if ($Live) { $env:PATH = "$env:SystemRoot\System32;$env:SystemRoot\System32\WindowsPowerShell\v1.0" }
            $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script:Poller -Project demo @mode -StateDir (Join-Path $root 'st') `
                -ConfigRoot $root -Now '2026-12-10T12:00:00Z' @More 2>&1 | Out-String -Width 400
        } finally { $env:PATH = $path }
        return [pscustomobject]@{ Exit = $LASTEXITCODE; Out = $out; Requests = @([System.IO.File]::ReadAllLines($env:FAKE_ADO_LOG)) }
    }
}

AfterAll { Remove-Item Env:\FAKE_ADO_LOG, Env:\FAKE_ADO_QUIET, Env:\FAKE_ADO_NO_LINKS -ErrorAction SilentlyContinue }

Describe 'poll-and-evaluate.ps1 with rootWorkItemIds' {
    BeforeEach { Remove-Item Env:\FAKE_ADO_QUIET, Env:\FAKE_ADO_NO_LINKS -ErrorAction SilentlyContinue }

    It 'without the key reviews every changed family and never asks for links' {
        $r = Invoke-Poller ''
        $r.Exit | Should -Be 0
        $r.Out | Should -Match 'reviewed=\[1100,5000\]'
        @($r.Requests -match 'WorkItemLinks').Count | Should -Be 0
        $r.Out | Should -Not -Match 'budget='
    }

    It 'reviews only descendants, drops the others before fetching them and sends the link query without $top' {
        $r = Invoke-Poller ', "rootWorkItemIds": [1001]'
        $r.Exit | Should -Be 0
        $r.Out | Should -Match 'reviewed=\[1100\]'
        $links = @($r.Requests -match 'WorkItemLinks')
        $links.Count | Should -Be 1
        $links[0] | Should -Not -Match '\$top'
        @($r.Requests -match 'workitemsbatch.*5000').Count | Should -Be 0
    }

    It 'aborts on a root that does not exist, even on a quiet cycle' {
        $env:FAKE_ADO_QUIET = '1'
        $r = Invoke-Poller ', "rootWorkItemIds": [1001, 7777]'
        $r.Exit | Should -Not -Be 0
        $r.Out | Should -Match 'Ciclo abortado: .*rootWorkItemIds.*7777'
    }

    It 'reviews nothing, never the whole area, when the roots have no descendants' {
        $env:FAKE_ADO_NO_LINKS = '1'
        $r = Invoke-Poller ', "rootWorkItemIds": [1001]'
        $r.Exit | Should -Be 0
        $r.Out | Should -Match 'reviewed=\[\]'
        $r.Out | Should -Match 'no tienen descendientes'
    }

    It 'does not apply to -WorkItemId' {
        $r = Invoke-Poller ', "rootWorkItemIds": [1001]' @('-WorkItemId', '5000')
        $r.Exit | Should -Be 0
        $r.Out | Should -Match 'reviewed=\[5000\]'
        @($r.Requests -match 'WorkItemLinks').Count | Should -Be 0
    }
}

Describe 'poll-and-evaluate.ps1 with malformed or valid limits' {
    It 'aborts before any ADO request: <Json>' -ForEach @(@{ Json = '"rootWorkItemIds": []'; Key = 'rootWorkItemIds' }, @{ Json = '"monthlyBudgetUsd": null'; Key = 'monthlyBudgetUsd' }) {
        $r = Invoke-Poller ", $Json"
        $r.Exit | Should -Not -Be 0
        $r.Out | Should -Match "Ciclo abortado: .*$Key"
        $r.Requests.Count | Should -Be 0
    }

    It 'shows the budget in the summary line' {
        $r = Invoke-Poller ', "monthlyBudgetUsd": 99.5'
        $r.Exit | Should -Be 0
        $r.Out | Should -Match '\(summary\).*budget=0\.00/99\.50'
    }
}

Describe 'poll-and-evaluate.ps1 with teamsWebhookEnvVar' {
    BeforeAll {
        $script:BothHooks = "`$env:TEAMS_WEBHOOK_URL = 'https://hooks.invalid/global'; `$env:TEAMS_WEBHOOK_URL_CONTOSO = 'https://hooks.invalid/contoso'"
        $script:Key = ', "teamsWebhookEnvVar": "TEAMS_WEBHOOK_URL_CONTOSO"'
        # One undelivered card, one interrupted review and one due family.
        $script:State = '{"schemaVersion":1,"createdAt":"2026-12-01T00:00:00Z","cursor":{"lastChangedDate":"2026-12-10T10:00:00Z"},"items":{},"lastRuns":{},
            "pending":{"1100":{"familyId":1100,"title":"x","lastContentChange":"2026-12-10T10:00:00Z"}},
            "pendingCards":{"300":{"familyId":300,"cardJson":"{\"retried\":1}","attempts":1,"cardError":false}},
            "inProgress":{"familyId":200,"title":"y","startedAt":"2026-12-10T09:00:00Z","childPid":null},"spend":{"2026-12":SPENT}}'
        function Get-Posts($Run) { return @($Run.Requests -match '^https://hooks\.invalid/' | ForEach-Object { ($_ -split ' ')[0] }) }
    }
    BeforeEach { $env:FAKE_ADO_QUIET = '1' }

    It 'sends retried, interrupted and failure cards to <Expected>' -ForEach @(@{ WithKey = $true; Expected = 'https://hooks.invalid/contoso' }, @{ WithKey = $false; Expected = 'https://hooks.invalid/global' }) {
        $r = Invoke-Poller $(if ($WithKey) { $Key } else { '' }) -Hooks $BothHooks -StateJson $State.Replace('SPENT', '0') -Live
        $r.Exit | Should -Be 0
        Get-Posts $r | Should -Be @($Expected, $Expected, $Expected)
        ($r.Requests -join "`n") | Should -Match 'claude executable not found'
        $r.Out | Should -Not -Match 'hooks\.invalid'
    }

    It 'sends the budget notice to the webhook of the project, with the global one unset' {
        $r = Invoke-Poller ($Key + ', "monthlyBudgetUsd": 10') -Hooks "`$env:TEAMS_WEBHOOK_URL_CONTOSO = 'https://hooks.invalid/contoso'" -StateJson $State.Replace('SPENT', '10') -Live
        $r.Exit | Should -Be 0
        @(Get-Posts $r | Select-Object -Unique) | Should -Be @('https://hooks.invalid/contoso')
        @($r.Requests -match 'Presupuesto mensual alcanzado').Count | Should -Be 1
    }

    It 'aborts before any request when the variable is missing, without falling back to the global one' {
        $r = Invoke-Poller $Key -Hooks "`$env:TEAMS_WEBHOOK_URL = 'https://hooks.invalid/global'" -StateJson $State.Replace('SPENT', '0') -Live
        $r.Exit | Should -Not -Be 0
        $r.Out | Should -Match 'Ciclo abortado: TEAMS_WEBHOOK_URL_CONTOSO is not set'
        $r.Out | Should -Not -Match 'hooks\.invalid'
        $r.Requests.Count | Should -Be 0
    }

    It 'aborts on a pasted URL without printing it, in <Mode> mode' -ForEach @(@{ Mode = 'live'; IsLive = $true }, @{ Mode = 'dry run'; IsLive = $false }) {
        $r = Invoke-Poller ', "teamsWebhookEnvVar": "https://hooks.invalid/pasted"' -Hooks $BothHooks -Live:$IsLive
        $r.Exit | Should -Not -Be 0
        $r.Out | Should -Match 'Ciclo abortado: .*teamsWebhookEnvVar'
        $r.Out | Should -Not -Match 'hooks\.invalid'
        $r.Requests.Count | Should -Be 0
    }

    It 'a dry run does not need the variable and removes every webhook variable' {
        (Invoke-Poller $Key).Exit | Should -Be 0
        $r = Invoke-Poller $Key -Hooks ($BothHooks + "; `$env:TEAMS_WEBHOOK_URL_OTHER = 'https://hooks.invalid/other'")
        $r.Exit | Should -Be 0
        @($r.Requests -match '^hookVars=').Count | Should -BeGreaterThan 0
        @($r.Requests -match '^hookVars=[1-9]').Count | Should -Be 0
    }
}
