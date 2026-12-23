<#
  Pester 5 tests for src/monitor/lib/setup-config.ps1 (config.json merge of setup.ps1). setup.ps1
  itself is interactive and is only parsed, never run. Pure ASCII.
#>

BeforeAll {
    Set-StrictMode -Version Latest
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
    . (Join-Path $script:RepoRoot 'src\monitor\lib\setup-config.ps1')
    $script:Answers = [ordered]@{ areaPath = 'contoso-platform\Team B'; workItemTypes = @('Task'); initialLookbackDays = 3 }
}

Describe 'Merge-MonitorConfig' {
    It 'preserves every key setup does not ask about and updates the ones it does' {
        $old = '{ "adoOrg": "contoso", "adoProject": "contoso-platform", "areaPath": "contoso-platform\\Team A", "workItemTypes": ["User Story", "Task"],
            "initialLookbackDays": 7, "maxFamiliesPerCycle": 2, "rootWorkItemIds": [1001], "monthlyBudgetUsd": 99.5, "custom": { "a": { "b": { "c": [1] } } } }' | ConvertFrom-Json
        $new = ConvertTo-MonitorConfigJson (Merge-MonitorConfig -Existing $old -Answers $Answers) | ConvertFrom-Json
        $new.adoOrg | Should -Be 'contoso'
        $new.adoProject | Should -Be 'contoso-platform'
        $new.maxFamiliesPerCycle | Should -Be 2
        $new.monthlyBudgetUsd | Should -Be 99.5
        ($new.rootWorkItemIds -is [array]) | Should -BeTrue
        $new.rootWorkItemIds | Should -Be @(1001)
        $new.custom.a.b.c | Should -Be @(1)
        $new.areaPath | Should -Be 'contoso-platform\Team B'
        ($new.workItemTypes -is [array]) | Should -BeTrue
        $new.workItemTypes | Should -Be @('Task')
        $new.initialLookbackDays | Should -Be 3
    }

    It 'writes only the answers when there is no config yet' {
        $new = Merge-MonitorConfig -Existing $null -Answers $Answers
        @($new.Keys) | Should -Be @('areaPath', 'workItemTypes', 'initialLookbackDays')
    }
}

Describe 'ConvertTo-MonitorWebhookLine' {
    It 'assigns the URL literally under the given name, quotes included' {
        $line = ConvertTo-MonitorWebhookLine -VarName 'TEAMS_WEBHOOK_URL_TESTLINE' -Url "https://example.invalid/a?b=`$x&c='d'"
        try {
            . ([scriptblock]::Create($line))
            $env:TEAMS_WEBHOOK_URL_TESTLINE | Should -BeExactly "https://example.invalid/a?b=`$x&c='d'"
        } finally { Remove-Item Env:\TEAMS_WEBHOOK_URL_TESTLINE -ErrorAction SilentlyContinue }
    }
}

Describe 'setup.ps1' {
    It 'parses and writes config.json through the merge (not run)' {
        $path = Join-Path $script:RepoRoot 'src\monitor\setup.ps1'
        $errs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$errs)
        @($errs).Count | Should -Be 0
        @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Merge-MonitorConfig' }, $true)).Count | Should -Be 1
    }
}
