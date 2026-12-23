<#
  Pester 5 tests for src/monitor/lib/teams-webhook.ps1 (Teams webhook per project). Offline.
  test-teams-webhook.ps1 and setup.ps1 have side effects: they are only parsed, never run.
  Pure ASCII.
#>

BeforeAll {
    Set-StrictMode -Version Latest
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
    . (Join-Path $script:RepoRoot 'src\monitor\lib\teams-webhook.ps1')
    $script:Saved = @{}
    foreach ($e in @(Get-ChildItem Env: | Where-Object { $_.Name -like 'TEAMS_WEBHOOK_URL*' })) { $script:Saved[$e.Name] = $e.Value }
    function Get-HookVars { return @(Get-ChildItem Env: | Where-Object { $_.Name -like 'TEAMS_WEBHOOK_URL*' }) }
    function Clear-HookVars { foreach ($e in @(Get-HookVars)) { Remove-Item -LiteralPath "Env:\$($e.Name)" } }
    function Get-ThrownMessage([scriptblock]$Block) { try { & $Block | Out-Null } catch { return $_.Exception.Message }; return $null }
}

AfterAll {
    Clear-HookVars
    foreach ($n in $script:Saved.Keys) { [Environment]::SetEnvironmentVariable($n, $script:Saved[$n], 'Process') }
}

Describe 'Get-MonitorWebhookVarName' {
    It 'is TEAMS_WEBHOOK_URL without the key or without a config' {
        Get-MonitorWebhookVarName -Config ('{ "areaPath": "x" }' | ConvertFrom-Json) | Should -BeExactly 'TEAMS_WEBHOOK_URL'
        Get-MonitorWebhookVarName -Config $null | Should -BeExactly 'TEAMS_WEBHOOK_URL'
    }

    It 'accepts <Name>' -ForEach @(@{ Name = 'TEAMS_WEBHOOK_URL' }, @{ Name = 'TEAMS_WEBHOOK_URL_CONTOSO' }, @{ Name = 'TEAMS_WEBHOOK_URL_TEAM_2' }) {
        Get-MonitorWebhookVarName -Config ([pscustomobject]@{ teamsWebhookEnvVar = $Name }) | Should -BeExactly $Name
    }

    It 'rejects <Json> without echoing it' -ForEach @(
        @{ Json = '"https://example.invalid/hook-token"'; Secret = 'example' }, @{ Json = '"TEAMS_WEBHOOK_URL_https://example.invalid"'; Secret = 'example' },
        @{ Json = '"ADO_PAT"'; Secret = 'ADO_PAT' }, @{ Json = '"teams_webhook_url_contoso"'; Secret = 'teams_webhook_url_contoso' },
        @{ Json = '"TEAMS_WEBHOOK_URL_contoso"'; Secret = '_contoso' }, @{ Json = '"TEAMS_WEBHOOK_URL_"'; Secret = '' }, @{ Json = '"TEAMS_WEBHOOK_URLX"'; Secret = 'URLX' },
        @{ Json = '"TEAMS_WEBHOOK_URL_A\n"'; Secret = '' }, @{ Json = '" TEAMS_WEBHOOK_URL"'; Secret = '' },
        @{ Json = 'null'; Secret = '' }, @{ Json = '12345'; Secret = '12345' }, @{ Json = '""'; Secret = '' }, @{ Json = '["TEAMS_WEBHOOK_URL_A"]'; Secret = '' }
    ) {
        $m = Get-ThrownMessage { Get-MonitorWebhookVarName -Config ("{ `"teamsWebhookEnvVar`": $Json }" | ConvertFrom-Json) }
        $m | Should -Match 'teamsWebhookEnvVar'
        if ($Secret) { $m.Contains($Secret) | Should -BeFalse }
    }
}

Describe 'Resolve-MonitorWebhookUrl' {
    BeforeEach { Clear-HookVars }

    It 'returns the value of the variable of the project, with the global one unset' {
        $env:TEAMS_WEBHOOK_URL_CONTOSO = 'https://example.invalid/contoso'
        Resolve-MonitorWebhookUrl -VarName 'TEAMS_WEBHOOK_URL_CONTOSO' | Should -BeExactly 'https://example.invalid/contoso'
    }

    It 'throws naming the variable when it is <Case>, never falling back to the global one' -ForEach @(@{ Case = 'unset'; Value = $null }, @{ Case = 'whitespace'; Value = '  ' }) {
        $env:TEAMS_WEBHOOK_URL = 'https://example.invalid/global'
        [Environment]::SetEnvironmentVariable('TEAMS_WEBHOOK_URL_CONTOSO', $Value, 'Process')
        $m = Get-ThrownMessage { Resolve-MonitorWebhookUrl -VarName 'TEAMS_WEBHOOK_URL_CONTOSO' }
        $m | Should -Match 'TEAMS_WEBHOOK_URL_CONTOSO is not set'
        $m | Should -Not -Match 'http|example'
    }
}

Describe 'Remove-MonitorWebhookVars' {
    It 'removes every variable with the prefix, whatever the case, and nothing else' {
        Clear-HookVars
        $env:TEAMS_WEBHOOK_URL = 'a'; $env:TEAMS_WEBHOOK_URL_CONTOSO = 'b'; $env:teams_webhook_url_low = 'c'; $env:TEAMS_WEBHOOK_OTHER = 'keep'
        try {
            Remove-MonitorWebhookVars
            @(Get-HookVars).Count | Should -Be 0
            $env:TEAMS_WEBHOOK_OTHER | Should -Be 'keep'
        } finally { Remove-Item Env:\TEAMS_WEBHOOK_OTHER -ErrorAction SilentlyContinue }
    }
}

Describe 'scripts with side effects (parsed, not run)' {
    It '<File> resolves the webhook through the shared functions and never names the global variable value' -ForEach @(
        @{ File = 'test-teams-webhook.ps1' }, @{ File = 'setup.ps1' }, @{ File = 'poll-and-evaluate.ps1' }
    ) {
        $errs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot "src\monitor\$File"), [ref]$null, [ref]$errs)
        @($errs).Count | Should -Be 0
        $cmds = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
        $cmds | Should -Contain 'Get-MonitorWebhookVarName'
        @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.VariableExpressionAst] -and $n.VariablePath.UserPath -eq 'env:TEAMS_WEBHOOK_URL' }, $true)).Count | Should -Be 0
    }

    It 'test-teams-webhook.ps1 has an optional -Project' {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'src\monitor\test-teams-webhook.ps1'), [ref]$null, [ref]$null)
        $p = @($ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'Project' })
        $p.Count | Should -Be 1
        $p[0].Extent.Text | Should -Not -Match 'Mandatory'
    }
}
