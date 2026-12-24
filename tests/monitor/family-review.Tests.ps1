<#
  Pester 5 tests for src/monitor/lib/family-review.ps1. Offline: the claude CLI is replaced by
  tests/fixtures/monitor-review/fake-claude.ps1 (.cmd wrapper for the cmd.exe path).
  Run: powershell -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -MinimumVersion 5.0; Invoke-Pester -Path tests/monitor -Output Detailed"
  Pure ASCII on purpose.
#>

BeforeAll {
    Set-StrictMode -Version Latest
    $script:Repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
    . (Join-Path $script:Repo 'src\monitor\lib\family-review.ps1')
    $script:FixDir = Join-Path $script:Repo 'tests\fixtures\monitor-review'
    $script:FakePs1 = Join-Path $script:FixDir 'fake-claude.ps1'
    $script:FakeCmd = Join-Path $script:FixDir 'fake-claude.cmd'
    $script:FamilyFixture = Join-Path $script:FixDir 'family-9001'

    function New-TestRepo {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $root 'reviews\demo') -Force | Out-Null
        return $root
    }

    function Set-Fake([string]$Mode, [string]$Root, [string]$Cost = '') {
        $env:FAKE_CLAUDE_MODE = $Mode
        $env:FAKE_CLAUDE_RECORD = Join-Path $Root 'fake-record.json'
        $env:FAKE_CLAUDE_FIXTURE = $script:FamilyFixture
        $env:FAKE_CLAUDE_PROJECT = 'demo'
        $env:FAKE_CLAUDE_FAMILY = '9001'
        $env:FAKE_CLAUDE_COST = $Cost
    }

    function Read-Record([string]$Root) {
        return ([System.IO.File]::ReadAllText((Join-Path $Root 'fake-record.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json)
    }

    # Per-test folder for the permissions settings file (Invoke-FamilyReview -SettingsDir).
    function New-SettingsDir([string]$Root) {
        $d = Join-Path $Root 'settings-tmp'
        New-Item -ItemType Directory -Path $d -Force | Out-Null
        return $d
    }

    function Get-SettingsFileCount([string]$Dir) {
        return @(Get-ChildItem -LiteralPath $Dir -Force -ErrorAction Stop).Count
    }

    # The cmd.exe / launcher command line as logged by Invoke-FamilyReview.
    function Get-LoggedCommand([string]$LogPath) {
        $line = @(Get-Content -LiteralPath $LogPath | Where-Object { $_ -like 'command=*' })
        $line.Count | Should -Be 1
        return $line[0]
    }

    $script:ForbiddenCmdSubstrings = @('EncodedCommand', 'ExecutionPolicy', 'Bypass', '-NoProfile')
}

AfterAll {
    foreach ($n in 'MODE', 'RECORD', 'FIXTURE', 'PROJECT', 'FAMILY', 'COST') {
        Remove-Item -Path ("Env:FAKE_CLAUDE_$n") -ErrorAction SilentlyContinue
    }
}

Describe 'Get-FamilyReviewSummary' {
    It 'parses the verdict and counts questions, not lines' {
        $s = Get-FamilyReviewSummary -FolderPath $script:FamilyFixture
        $s.Verdict | Should -Be 'REJECTED'
        $q = @($s.OpenQuestions)
        $q.Count | Should -Be 3
        ($q | Where-Object ItemId -eq 9001).Count | Should -Be 3
        ($q | Where-Object ItemId -eq 9002).Count | Should -Be 1
        ($q | Where-Object ItemId -eq 9003).Count | Should -Be 0
    }

    It 'reads type, title and the questions with their wrapped lines and sub-items' {
        $q = @((Get-FamilyReviewSummary -FolderPath $script:FamilyFixture).OpenQuestions)
        $us = $q | Where-Object ItemId -eq 9001
        $us.Type | Should -Be 'User Story'
        $us.Title | Should -Be 'Registro de mantenciones de equipos'
        $us.Url | Should -Be ''
        @($us.Questions | ForEach-Object { $_.Number }) -join ',' | Should -Be '1,2,3'
        $us.Questions[0].Text | Should -Match 'no lo indica y la Task #9002 asume que no\.$'
        $us.Questions[1].Text | Should -Match 'Opciones observadas: 1\. el jefe de planta; 2\. el supervisor de turno\.$'
        @(($q | Where-Object ItemId -eq 9003).Questions).Count | Should -Be 0
    }

    It 'takes only an Azure DevOps link, keeps quoted titles and drops text that belongs to no question' {
        $f = Join-Path $TestDrive 'links'
        New-Item -ItemType Directory -Path $f -Force | Out-Null
        $tail = "`n`n## Preguntas abiertas para producto`nIntro.`n3. Uno`n   sigue`n`nNota suelta.`n5) Dos`n### Sub`ntexto`n## Fin`n1. no"
        Set-Content -LiteralPath (Join-Path $f 'proposal-WI-7.md') -Encoding ASCII -Value ('# P - Task #7 "Ver "A" y B"' + "`n| Work item | [#7](https://dev.azure.com/contoso/p/_workitems/edit/7) |" + $tail)
        Set-Content -LiteralPath (Join-Path $f 'proposal-WI-8.md') -Encoding ASCII -Value ("# Otro`n| Work item | [#8](https://example.invalid/8) |" + $tail)
        $q = @((Get-FamilyReviewSummary -FolderPath $f).OpenQuestions)
        $q[0].Title | Should -Be 'Ver "A" y B'
        $q[0].Url | Should -Be 'https://dev.azure.com/contoso/p/_workitems/edit/7'
        $q[0].Count | Should -Be 2
        @($q[0].Questions | ForEach-Object { "$($_.Number)=$($_.Text)" }) -join '|' | Should -Be '3=Uno sigue|5=Dos'
        "$($q[1].Type)$($q[1].Title)$($q[1].Url)" | Should -Be ''
    }

    It 'ignores cache/ and _archive/ and accepts a bold verdict' {
        $root = New-TestRepo
        $f = Join-Path $root 'reviews\demo\77'
        New-Item -ItemType Directory -Path (Join-Path $f 'cache') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $f '_archive') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $f 'validation.md') -Value "# V`n**Veredicto:** APPROVED" -Encoding ASCII
        Set-Content -LiteralPath (Join-Path $f 'cache\proposal-WI-1.md') -Value "## Preguntas abiertas para producto`n1. x" -Encoding ASCII
        Set-Content -LiteralPath (Join-Path $f '_archive\proposal-WI-2.md') -Value "## Preguntas abiertas para producto`n1. x" -Encoding ASCII
        $s = Get-FamilyReviewSummary -FolderPath $f
        $s.Verdict | Should -Be 'APPROVED'
        @($s.OpenQuestions).Count | Should -Be 0
    }

    It 'returns a null verdict when validation.md is missing' {
        $root = New-TestRepo
        (Get-FamilyReviewSummary -FolderPath (Join-Path $root 'reviews\demo\404')).Verdict | Should -BeNullOrEmpty
    }
}

Describe 'Move-FamilyRunToArchive' {
    It 'moves family files to run-1 then run-2 and keeps cache/' {
        $root = New-TestRepo
        $proj = Join-Path $root 'reviews\demo'
        $f = Join-Path $proj '9001'
        New-Item -ItemType Directory -Path (Join-Path $f 'cache') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $f 'cache\raw.json') -Value '{}' -Encoding ASCII
        Set-Content -LiteralPath (Join-Path $f 'dossier.md') -Value 'run one' -Encoding ASCII
        Set-Content -LiteralPath (Join-Path $f 'validation.md') -Value 'Veredicto: APPROVED' -Encoding ASCII

        $a1 = Move-FamilyRunToArchive -ProjectReviewsRoot $proj -FamilyId 9001
        $a1 | Should -Be (Join-Path $proj '_archive\9001\run-1')
        Test-Path (Join-Path $a1 'dossier.md') | Should -BeTrue
        Test-Path (Join-Path $a1 'validation.md') | Should -BeTrue
        Test-Path (Join-Path $a1 'cache') | Should -BeFalse
        Test-Path (Join-Path $f 'cache\raw.json') | Should -BeTrue
        Test-Path (Join-Path $f 'dossier.md') | Should -BeFalse

        # Only cache/ left: nothing to archive.
        Move-FamilyRunToArchive -ProjectReviewsRoot $proj -FamilyId 9001 | Should -BeNullOrEmpty

        Set-Content -LiteralPath (Join-Path $f 'dossier.md') -Value 'run two' -Encoding ASCII
        $a2 = Move-FamilyRunToArchive -ProjectReviewsRoot $proj -FamilyId 9001
        $a2 | Should -Be (Join-Path $proj '_archive\9001\run-2')
        (Get-Content -LiteralPath (Join-Path $a2 'dossier.md')) | Should -Be 'run two'
        (Get-Content -LiteralPath (Join-Path $a1 'dossier.md')) | Should -Be 'run one'
    }
}

Describe 'Invoke-FamilyReview' {
    It 'keeps the review result when po-questions.md cannot be written' {
        $root = New-TestRepo
        Set-Fake 'success' $root
        Mock Save-PoQuestionsDocument { throw 'disk full' }
        $r = Invoke-FamilyReview -RepoRoot $root -Project 'demo' -FamilyId 9001 -ClaudeExe $script:FakePs1 -LogDir (Join-Path $root 'logs') -SettingsDir (New-SettingsDir $root) -WarningVariable w -WarningAction SilentlyContinue
        $r.Status | Should -Be 'ok'
        $r.Error | Should -BeNullOrEmpty
        "$w" | Should -Match 'disk full'
        [System.IO.File]::ReadAllText($r.LogPath) | Should -Match 'poQuestionsFailed=disk full'
    }

    It 'rejects an invalid project name without running anything' {
        $root = New-TestRepo
        Set-Fake 'success' $root
        $r = Invoke-FamilyReview -RepoRoot $root -Project 'Bad Name' -FamilyId 9001 -ClaudeExe $script:FakePs1
        $r.Status | Should -Be 'failed'
        $r.Error | Should -Match 'Invalid project name'
        Test-Path (Join-Path $root 'fake-record.json') | Should -BeFalse
    }

    It 'succeeds with verdict and open questions, archives the previous run, runs at RepoRoot with the restricted flags' {
        $root = New-TestRepo
        $f = Join-Path $root 'reviews\demo\9001'
        New-Item -ItemType Directory -Path (Join-Path $f 'cache') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $f 'validation.md') -Value 'Veredicto: APPROVED' -Encoding ASCII
        Set-Fake 'success' $root
        $logDir = Join-Path $root 'logs'
        $settingsDir = New-SettingsDir $root

        $r = Invoke-FamilyReview -RepoRoot $root -Project 'demo' -FamilyId 9001 -ClaudeExe $script:FakePs1 -LogDir $logDir -SettingsDir $settingsDir

        $r.Status | Should -Be 'ok'
        $r.Error | Should -BeNullOrEmpty
        $r.Verdict | Should -Be 'REJECTED'
        $r.FolderPath | Should -Be $f
        $q = @($r.OpenQuestions)
        ($q | ForEach-Object { '{0}={1}' -f $_.ItemId, $_.Count }) -join ',' | Should -Be '9001=3,9002=1,9003=0'

        # Previous run archived before the new one.
        (Get-Content -LiteralPath (Join-Path $root 'reviews\demo\_archive\9001\run-1\validation.md')) | Should -Be 'Veredicto: APPROVED'
        Test-Path (Join-Path $f 'cache') | Should -BeTrue

        # Product owner questions written next to the proposals and archived by the next run.
        [System.IO.File]::ReadAllText((Join-Path $f 'po-questions.md')) | Should -Match '## User Story #9001'
        Move-FamilyRunToArchive -ProjectReviewsRoot (Join-Path $root 'reviews\demo') -FamilyId 9001 | Out-Null
        Test-Path (Join-Path $root 'reviews\demo\_archive\9001\run-2\po-questions.md') | Should -BeTrue

        # Log written in LogDir, named with family id and UTC timestamp.
        $r.LogPath | Should -Match ([regex]::Escape($logDir) + '\\family-9001-\d{8}T\d{6}Z\.log$')
        Test-Path $r.LogPath | Should -BeTrue

        $rec = Read-Record $root
        $rec.cwd | Should -Be $root
        $a = @($rec.args)
        $a | Should -Contain '-p'
        $a[[array]::IndexOf($a, '--permission-mode') + 1] | Should -Be 'dontAsk'
        $a[[array]::IndexOf($a, '--output-format') + 1] | Should -Be 'json'
        $a | Should -Contain '--strict-mcp-config'
        $a[[array]::IndexOf($a, '--setting-sources') + 1] | Should -Be 'project'
        # Permission rules travel in a --settings file, never on the command line (AV heuristics).
        $a | Should -Not -Contain '--allowedTools'
        $a | Should -Not -Contain '--disallowedTools'
        $a | Should -Contain '--settings'
        $settingsPath = $a[[array]::IndexOf($a, '--settings') + 1]
        $settingsPath | Should -Be $rec.settingsPath
        [System.IO.Path]::GetDirectoryName($settingsPath) | Should -Be $settingsDir
        [System.IO.Path]::GetFileName($settingsPath) | Should -Match '^ado-wiq-review-[0-9a-f]{32}\.json$'

        # The file existed during the run, UTF-8 without BOM, with the exact allow/deny lists.
        $rec.settingsExists | Should -BeTrue
        $rec.settingsHasBom | Should -BeFalse
        $perm = ($rec.settingsContent | ConvertFrom-Json).permissions
        (@($perm.allow) -join "`n") | Should -BeExactly ($script:FamilyReviewAllowedTools -join "`n")
        (@($perm.deny) -join "`n") | Should -BeExactly ($script:FamilyReviewDisallowedTools -join "`n")
        @($perm.allow) | Should -Contain 'Agent'
        # Headless claude on Windows exposes the shell as the PowerShell tool (smoke run 2026-12-03).
        @($perm.allow) | Should -Contain 'PowerShell'
        @($perm.allow) | Should -Contain 'Write(reviews/**)'
        @($perm.allow) | Should -Not -Contain 'WebFetch'
        @($perm.deny) | Should -Contain 'WebFetch'
        @($perm.deny) | Should -Contain 'WebSearch'

        # Removed after the run.
        Test-Path -LiteralPath $settingsPath | Should -BeFalse
        (Get-SettingsFileCount $settingsDir) | Should -Be 0

        # Prompt arrives on stdin and carries the non-interactive and no-side-effect rules.
        $rec.stdin | Should -Match "project 'demo' and work item 9001"
        $rec.stdin | Should -Match 'Never ask questions'
        $rec.stdin | Should -Match 'never post to Teams'
        $rec.stdin | Should -Match '_archive'
    }

    It 'exposes the child PID and start time through -OnStarted before waiting' {
        $root = New-TestRepo
        Set-Fake 'success' $root
        $seen = @{}
        $cb = { param([int]$ChildPid, $ChildStartedAt) $seen.Pid = $ChildPid; $seen.Start = $ChildStartedAt }.GetNewClosure()
        $r = Invoke-FamilyReview -RepoRoot $root -Project 'demo' -FamilyId 9001 -ClaudeExe $script:FakePs1 -LogDir (Join-Path $root 'logs') -OnStarted $cb
        $r.Status | Should -Be 'ok'
        $rec = Read-Record $root
        $seen.Pid | Should -Be ([int]$rec.pid)
        $seen.Start | Should -BeOfType [datetime]
        $seen.Start.Kind | Should -Be ([System.DateTimeKind]::Utc)
    }

    It 'keeps running when the -OnStarted callback throws' {
        $root = New-TestRepo
        Set-Fake 'success' $root
        $r = Invoke-FamilyReview -RepoRoot $root -Project 'demo' -FamilyId 9001 -ClaudeExe $script:FakePs1 -LogDir (Join-Path $root 'logs') -OnStarted { throw 'callback boom' }
        $r.Status | Should -Be 'ok'
        (Get-Content -LiteralPath $r.LogPath -Raw) | Should -Match 'onStartedFailed=callback boom'
    }

    It 'does not pass secret env vars to the child and loads only project settings (RISK-002/003)' {
        $root = New-TestRepo
        Set-Fake 'success' $root
        $saved = @{}
        foreach ($n in 'ADO_PAT', 'AZURE_DEVOPS_EXT_PAT', 'TEAMS_WEBHOOK_URL', 'TEAMS_WEBHOOK_URL_CONTOSO', 'teams_webhook_url_low', 'ADO_ORG') { $saved[$n] = [Environment]::GetEnvironmentVariable($n, 'Process') }
        try {
            $env:ADO_PAT = 'fake-pat-value'
            $env:AZURE_DEVOPS_EXT_PAT = 'fake-ext-pat'
            $env:TEAMS_WEBHOOK_URL = 'https://example.invalid/hook'
            $env:TEAMS_WEBHOOK_URL_CONTOSO = 'https://example.invalid/contoso'
            $env:teams_webhook_url_low = 'https://example.invalid/low'
            $env:ADO_ORG = 'fake-org'
            foreach ($exe in $script:FakePs1, $script:FakeCmd) {
                $r = Invoke-FamilyReview -RepoRoot $root -Project 'demo' -FamilyId 9001 -ClaudeExe $exe -LogDir (Join-Path $root 'logs')
                $r.Status | Should -Be 'ok'
                $rec = Read-Record $root
                $names = @($rec.envNames)
                $names | Should -Not -Contain 'ADO_PAT'
                $names | Should -Not -Contain 'AZURE_DEVOPS_EXT_PAT'
                @($names -like 'TEAMS_WEBHOOK_URL*').Count | Should -Be 0
                $names | Should -Contain 'ADO_ORG'
                $a = @($rec.args)
                $a[[array]::IndexOf($a, '--setting-sources') + 1] | Should -Be 'project'
            }
            # The poller's own environment is untouched.
            $env:ADO_PAT | Should -Be 'fake-pat-value'
            $env:TEAMS_WEBHOOK_URL_CONTOSO | Should -Be 'https://example.invalid/contoso'
        } finally {
            foreach ($n in $saved.Keys) { [Environment]::SetEnvironmentVariable($n, $saved[$n], 'Process') }
        }
    }

    It 'denies rg preprocessors in the tool rules' {
        $perm = (ConvertTo-FamilyReviewSettingsJson | ConvertFrom-Json).permissions
        @($perm.deny) | Should -Contain 'Bash(rg *--pre*)'
    }

    It 'builds the claude args with --settings and no tool lists on the command line' {
        $a = @(Get-FamilyReviewClaudeArgs -SettingsPath 'C:\tmp\s.json')
        $a | Should -Contain '-p'
        $a[[array]::IndexOf($a, '--output-format') + 1] | Should -Be 'json'
        $a[[array]::IndexOf($a, '--permission-mode') + 1] | Should -Be 'dontAsk'
        $a | Should -Contain '--strict-mcp-config'
        $a[[array]::IndexOf($a, '--setting-sources') + 1] | Should -Be 'project'
        $a[[array]::IndexOf($a, '--settings') + 1] | Should -Be 'C:\tmp\s.json'
        $a | Should -Not -Contain '--allowedTools'
        $a | Should -Not -Contain '--disallowedTools'
        $joined = $a -join ' '
        foreach ($s in $script:ForbiddenCmdSubstrings) { $joined | Should -Not -Match ([regex]::Escape($s)) }
    }

    It 'serializes the settings JSON with the exact allow and deny lists' {
        $j = ConvertTo-FamilyReviewSettingsJson
        $o = $j | ConvertFrom-Json
        @($o.PSObject.Properties.Name) | Should -Be @('permissions')
        (@($o.permissions.allow) -join "`n") | Should -BeExactly ($script:FamilyReviewAllowedTools -join "`n")
        (@($o.permissions.deny) -join "`n") | Should -BeExactly ($script:FamilyReviewDisallowedTools -join "`n")
    }

    It 'fails on a non-zero exit code and removes the settings file' {
        $root = New-TestRepo
        Set-Fake 'fail' $root
        $settingsDir = New-SettingsDir $root
        $r = Invoke-FamilyReview -RepoRoot $root -Project 'demo' -FamilyId 9001 -ClaudeExe $script:FakePs1 -LogDir (Join-Path $root 'logs') -SettingsDir $settingsDir
        $r.Status | Should -Be 'failed'
        $r.Error | Should -Match 'exited with code 3'
        $r.Verdict | Should -BeNullOrEmpty
        (Get-Content -LiteralPath $r.LogPath -Raw) | Should -Match 'fake failure'
        (Read-Record $root).settingsExists | Should -BeTrue
        (Get-SettingsFileCount $settingsDir) | Should -Be 0
    }

    It 'fails without launching claude when the settings file cannot be written' {
        $root = New-TestRepo
        Set-Fake 'success' $root
        $r = Invoke-FamilyReview -RepoRoot $root -Project 'demo' -FamilyId 9001 -ClaudeExe $script:FakePs1 -LogDir (Join-Path $root 'logs') -SettingsDir (Join-Path $root 'no-such-dir')
        $r.Status | Should -Be 'failed'
        $r.Error | Should -Match 'permissions settings'
        Test-Path (Join-Path $root 'fake-record.json') | Should -BeFalse
    }

    It 'fails when the run exits 0 without validation.md' {
        $root = New-TestRepo
        Set-Fake 'novalidation' $root
        $r = Invoke-FamilyReview -RepoRoot $root -Project 'demo' -FamilyId 9001 -ClaudeExe $script:FakePs1 -LogDir (Join-Path $root 'logs')
        $r.Status | Should -Be 'failed'
        $r.Error | Should -Match 'validation.md missing'
        $r.Error | Should -Match 'item not found'
    }

    It 'fails when validation.md has no parsable verdict' {
        $root = New-TestRepo
        Set-Fake 'badverdict' $root
        $r = Invoke-FamilyReview -RepoRoot $root -Project 'demo' -FamilyId 9001 -ClaudeExe $script:FakePs1 -LogDir (Join-Path $root 'logs')
        $r.Status | Should -Be 'failed'
        $r.Error | Should -Match 'no parsable verdict'
    }

    It 'works through a .cmd launcher (npm shim path) with cwd = RepoRoot' {
        $root = New-TestRepo
        Set-Fake 'success' $root
        $settingsDir = New-SettingsDir $root
        $r = Invoke-FamilyReview -RepoRoot $root -Project 'demo' -FamilyId 9001 -ClaudeExe $script:FakeCmd -LogDir (Join-Path $root 'logs') -SettingsDir $settingsDir
        $r.Status | Should -Be 'ok'
        $rec = Read-Record $root
        $rec.cwd | Should -Be $root
        $rec.settingsExists | Should -BeTrue
        @(($rec.settingsContent | ConvertFrom-Json).permissions.allow) | Should -Contain 'Bash(rg *)'
        (Get-SettingsFileCount $settingsDir) | Should -Be 0
    }

    It 'keeps AV-trigger strings off the cmd.exe command line' {
        $root = New-TestRepo
        Set-Fake 'success' $root
        $r = Invoke-FamilyReview -RepoRoot $root -Project 'demo' -FamilyId 9001 -ClaudeExe $script:FakeCmd -LogDir (Join-Path $root 'logs') -SettingsDir (New-SettingsDir $root)
        $r.Status | Should -Be 'ok'
        $cmd = Get-LoggedCommand $r.LogPath
        $cmd | Should -Match 'cmd\.exe /d /s /c '
        $cmd | Should -Match ' --settings '
        foreach ($s in $script:ForbiddenCmdSubstrings) { $cmd | Should -Not -Match ([regex]::Escape($s)) }
        foreach ($s in '--allowedTools', '--disallowedTools', 'Bash(', 'PowerShell') { $cmd | Should -Not -Match ([regex]::Escape($s)) }
    }

    It 'kills the process tree, fails on timeout and removes the settings file' {
        $root = New-TestRepo
        Set-Fake 'sleep' $root
        $settingsDir = New-SettingsDir $root
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-FamilyReview -RepoRoot $root -Project 'demo' -FamilyId 9001 -ClaudeExe $script:FakeCmd -TimeoutSeconds 3 -LogDir (Join-Path $root 'logs') -SettingsDir $settingsDir
        $sw.Stop()
        $r.Status | Should -Be 'failed'
        $r.Error | Should -Match 'Timeout'
        $sw.Elapsed.TotalSeconds | Should -BeLessThan 45
        $rec = Read-Record $root
        Get-Process -Id ([int]$rec.pid) -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
        $rec.settingsExists | Should -BeTrue
        (Get-SettingsFileCount $settingsDir) | Should -Be 0
    }

    It 'fails cleanly when the claude executable does not exist and removes the settings file' {
        $root = New-TestRepo
        $settingsDir = New-SettingsDir $root
        $r = Invoke-FamilyReview -RepoRoot $root -Project 'demo' -FamilyId 9001 -ClaudeExe 'no-such-claude-xyz' -LogDir (Join-Path $root 'logs') -SettingsDir $settingsDir
        $r.Status | Should -Be 'failed'
        $r.Error | Should -Match 'not found'
        # The file was written before the launch attempt, then removed.
        (Get-Content -LiteralPath $r.LogPath -Raw) | Should -Match ('settingsPath=' + [regex]::Escape($settingsDir))
        (Get-SettingsFileCount $settingsDir) | Should -Be 0
    }

    It 'reports the cost of a run in mode <Mode> with cost <Cost>' -ForEach @(
        @{ Mode = 'success'; Cost = '4.0625'; Expected = 4.0625; Status = 'ok' },
        @{ Mode = 'fail'; Cost = '1.5'; Expected = 1.5; Status = 'failed' },
        @{ Mode = 'novalidation'; Cost = '0'; Expected = 0; Status = 'failed' }
    ) {
        $root = New-TestRepo
        Set-Fake $Mode $root $Cost
        $r = Invoke-FamilyReview -RepoRoot $root -Project 'demo' -FamilyId 9001 -ClaudeExe $script:FakePs1 -LogDir (Join-Path $root 'logs')
        $r.Status | Should -Be $Status
        $r.Launched | Should -BeTrue
        $r.CostUsd | Should -Not -BeNullOrEmpty
        $r.CostUsd | Should -Be $Expected
    }

    It 'reports a launched run with unknown cost when the output has no usable cost: <Cost>' -ForEach @(@{ Cost = '' }, @{ Cost = 'null' }, @{ Cost = '"4"' }, @{ Cost = '-1' }) {
        $root = New-TestRepo
        Set-Fake 'success' $root $Cost
        $r = Invoke-FamilyReview -RepoRoot $root -Project 'demo' -FamilyId 9001 -ClaudeExe $script:FakePs1 -LogDir (Join-Path $root 'logs')
        $r.Launched | Should -BeTrue
        ($null -eq $r.CostUsd) | Should -BeTrue
    }

    It 'reports a timeout as launched with unknown cost, and a failed launch as not launched' {
        $root = New-TestRepo
        Set-Fake 'sleep' $root
        $r = Invoke-FamilyReview -RepoRoot $root -Project 'demo' -FamilyId 9001 -ClaudeExe $script:FakePs1 -TimeoutSeconds 3 -LogDir (Join-Path $root 'logs')
        $r.Error | Should -Match 'Timeout'
        $r.Launched | Should -BeTrue
        ($null -eq $r.CostUsd) | Should -BeTrue
        $r2 = Invoke-FamilyReview -RepoRoot $root -Project 'demo' -FamilyId 9001 -ClaudeExe 'no-such-claude-xyz' -LogDir (Join-Path $root 'logs')
        $r2.Launched | Should -BeFalse
        ($null -eq $r2.CostUsd) | Should -BeTrue
    }
}
