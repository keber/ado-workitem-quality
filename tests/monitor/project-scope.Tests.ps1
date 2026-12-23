# Pester 5 tests for src/lib/project-scope.ps1 (ADO org/project per projects/<name>/config.json).
# Offline: no ADO, no Teams, no real config.ps1. Pure ASCII.

BeforeAll {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $script:RepoRoot = (Resolve-Path "$PSScriptRoot/../..").Path
    . (Join-Path $script:RepoRoot 'src/lib/project-scope.ps1')
    $script:SavedOrg = $env:ADO_ORG
    $script:SavedProject = $env:ADO_PROJECT

    function New-ScopeConfig([hashtable]$Data) {
        $p = Join-Path $TestDrive ('config-{0}.json' -f [guid]::NewGuid().ToString('N'))
        [System.IO.File]::WriteAllText($p, ($Data | ConvertTo-Json), [System.Text.UTF8Encoding]::new($false))
        return $p
    }
}

AfterAll {
    $env:ADO_ORG = $script:SavedOrg
    $env:ADO_PROJECT = $script:SavedProject
}

Describe 'Set-AdoProjectScope' {
    BeforeEach {
        # What config.ps1 leaves behind: the default scope.
        $env:ADO_ORG = 'default-org'
        $env:ADO_PROJECT = 'default-project'
    }

    It 'keeps the config.ps1 scope when config.json names no org or project' {
        Set-AdoProjectScope -ConfigPath (New-ScopeConfig @{ areaPath = 'default-project\Team' })
        $env:ADO_ORG | Should -BeExactly 'default-org'
        $env:ADO_PROJECT | Should -BeExactly 'default-project'
    }

    It 'applies adoProject alone, keeping the default org' {
        Set-AdoProjectScope -ConfigPath (New-ScopeConfig @{ adoProject = 'second'; areaPath = 'second' })
        $env:ADO_ORG | Should -BeExactly 'default-org'
        $env:ADO_PROJECT | Should -BeExactly 'second'
    }

    It 'applies adoOrg and adoProject together' {
        Set-AdoProjectScope -ConfigPath (New-ScopeConfig @{ adoOrg = 'org-2'; adoProject = 'My App'; areaPath = 'My App\Team' })
        $env:ADO_ORG | Should -BeExactly 'org-2'
        $env:ADO_PROJECT | Should -BeExactly 'My App'
    }

    It 'rejects adoOrg without adoProject' {
        { Set-AdoProjectScope -ConfigPath (New-ScopeConfig @{ adoOrg = 'org-2'; areaPath = 'default-project' }) } |
            Should -Throw '*adoProject*'
    }

    It 'rejects an area path outside the project: <Area>' -ForEach @(
        @{ Area = 'default-project\Team' }, @{ Area = 'second-other\Team' }, @{ Area = 'second-other' }
    ) {
        { Set-AdoProjectScope -ConfigPath (New-ScopeConfig @{ adoProject = 'second'; areaPath = $Area }) } |
            Should -Throw '*areaPath*second*'
        # A rejected config never leaves a half-applied scope.
        $env:ADO_PROJECT | Should -BeExactly 'default-project'
    }

    It 'compares the area path with the project ignoring case' {
        Set-AdoProjectScope -ConfigPath (New-ScopeConfig @{ adoProject = 'Second'; areaPath = 'second\Team' })
        $env:ADO_PROJECT | Should -BeExactly 'Second'
    }

    It 'rejects names that would change the request URL: <Org> / <Proj>' -ForEach @(
        @{ Org = 'org/../x'; Proj = 'p' }, @{ Org = 'org.evil'; Proj = 'p' }, @{ Org = 'o'; Proj = 'a/b' },
        @{ Org = 'o'; Proj = 'a?x=1' }, @{ Org = 'o'; Proj = 'a#b' }, @{ Org = 'o'; Proj = '..' }
    ) {
        { Set-AdoProjectScope -ConfigPath (New-ScopeConfig @{ adoOrg = $Org; adoProject = $Proj; areaPath = $Proj }) } |
            Should -Throw '*invalid*'
        $env:ADO_ORG | Should -BeExactly 'default-org'
    }

    It 'fails when the config file does not exist' {
        { Set-AdoProjectScope -ConfigPath (Join-Path $TestDrive 'nope.json') } | Should -Throw '*not found*'
    }

    It 'accepts the public template' {
        Set-AdoProjectScope -ConfigPath (Join-Path $script:RepoRoot 'projects/example/config.json')
        $env:ADO_PROJECT | Should -BeExactly 'contoso-platform'
    }
}

Describe 'poll-and-evaluate.ps1 project scope' {
    It 'uses the project of config.json, not the one of config.ps1, before any ADO call' {
        $root = Join-Path $TestDrive 'cfgroot'
        New-Item -ItemType Directory -Path (Join-Path $root 'projects/demo') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $root 'config.ps1') -Encoding ASCII -Value "`$env:ADO_ORG = 'default-org'; `$env:ADO_PROJECT = 'default-project'"
        # The area belongs to the config.ps1 project, so it only fails if config.json wins.
        [System.IO.File]::WriteAllText((Join-Path $root 'projects/demo/config.json'),
            '{ "adoProject": "second", "areaPath": "default-project", "workItemTypes": ["Task"] }', [System.Text.UTF8Encoding]::new($false))
        $state = Join-Path $TestDrive 'scope-state'
        $poller = Join-Path $script:RepoRoot 'src/monitor/poll-and-evaluate.ps1'
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "try { & '$poller' -Project demo -DryRun -StateDir '$state' -ConfigRoot '$root' } catch { exit 7 }" | Out-Null
        $LASTEXITCODE | Should -Be 7
        $log = Get-ChildItem -LiteralPath (Join-Path $state 'logs') -Filter 'cycle-*.log' | Get-Content -Raw
        $log | Should -Match "Ciclo abortado: .*areaPath.*'second'"
        $log | Should -Not -Match 'ADO session ready'
    }
}
