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

    function Set-Fake([string]$Mode, [string]$Root) {
        $env:FAKE_CLAUDE_MODE = $Mode
        $env:FAKE_CLAUDE_RECORD = Join-Path $Root 'fake-record.json'
        $env:FAKE_CLAUDE_FIXTURE = $script:FamilyFixture
        $env:FAKE_CLAUDE_PROJECT = 'demo'
        $env:FAKE_CLAUDE_FAMILY = '9001'
    }

    function Read-Record([string]$Root) {
        return ([System.IO.File]::ReadAllText((Join-Path $Root 'fake-record.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json)
    }
}

AfterAll {
    foreach ($n in 'MODE', 'RECORD', 'FIXTURE', 'PROJECT', 'FAMILY') {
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

        $r = Invoke-FamilyReview -RepoRoot $root -Project 'demo' -FamilyId 9001 -ClaudeExe $script:FakePs1 -LogDir $logDir

        $r.Status | Should -Be 'ok'
        $r.Error | Should -BeNullOrEmpty
        $r.Verdict | Should -Be 'REJECTED'
        $r.FolderPath | Should -Be $f
        $q = @($r.OpenQuestions)
        ($q | ForEach-Object { '{0}={1}' -f $_.ItemId, $_.Count }) -join ',' | Should -Be '9001=3,9002=1,9003=0'

        # Previous run archived before the new one.
        (Get-Content -LiteralPath (Join-Path $root 'reviews\demo\_archive\9001\run-1\validation.md')) | Should -Be 'Veredicto: APPROVED'
        Test-Path (Join-Path $f 'cache') | Should -BeTrue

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
        $allowed = $a[[array]::IndexOf($a, '--allowedTools') + 1]
        $allowed | Should -Match 'Agent'
        $allowed | Should -Match ([regex]::Escape('Bash(powershell -NoProfile -ExecutionPolicy Bypass -File *)'))
        # Headless claude on Windows exposes the shell as the PowerShell tool (smoke run 2026-12-03).
        @($allowed -split ',') | Should -Contain 'PowerShell'
        $allowed | Should -Match ([regex]::Escape('Write(reviews/**)'))
        $allowed | Should -Not -Match 'WebFetch'
        $denied = $a[[array]::IndexOf($a, '--disallowedTools') + 1]
        $denied | Should -Match 'WebFetch'
        $denied | Should -Match 'WebSearch'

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
        foreach ($n in 'ADO_PAT', 'AZURE_DEVOPS_EXT_PAT', 'TEAMS_WEBHOOK_URL', 'ADO_ORG') { $saved[$n] = [Environment]::GetEnvironmentVariable($n, 'Process') }
        try {
            $env:ADO_PAT = 'fake-pat-value'
            $env:AZURE_DEVOPS_EXT_PAT = 'fake-ext-pat'
            $env:TEAMS_WEBHOOK_URL = 'https://example.invalid/hook'
            $env:ADO_ORG = 'fake-org'
            foreach ($exe in $script:FakePs1, $script:FakeCmd) {
                $r = Invoke-FamilyReview -RepoRoot $root -Project 'demo' -FamilyId 9001 -ClaudeExe $exe -LogDir (Join-Path $root 'logs')
                $r.Status | Should -Be 'ok'
                $rec = Read-Record $root
                $names = @($rec.envNames)
                $names | Should -Not -Contain 'ADO_PAT'
                $names | Should -Not -Contain 'AZURE_DEVOPS_EXT_PAT'
                $names | Should -Not -Contain 'TEAMS_WEBHOOK_URL'
                $names | Should -Contain 'ADO_ORG'
                $a = @($rec.args)
                $a[[array]::IndexOf($a, '--setting-sources') + 1] | Should -Be 'project'
            }
            # The poller's own environment is untouched.
            $env:ADO_PAT | Should -Be 'fake-pat-value'
        } finally {
            foreach ($n in $saved.Keys) { [Environment]::SetEnvironmentVariable($n, $saved[$n], 'Process') }
        }
    }

    It 'denies rg preprocessors in the tool rules' {
        $a = @(Get-FamilyReviewClaudeArgs)
        $denied = $a[[array]::IndexOf($a, '--disallowedTools') + 1]
        $denied | Should -Match ([regex]::Escape('Bash(rg *--pre*)'))
    }

    It 'fails on a non-zero exit code' {
        $root = New-TestRepo
        Set-Fake 'fail' $root
        $r = Invoke-FamilyReview -RepoRoot $root -Project 'demo' -FamilyId 9001 -ClaudeExe $script:FakePs1 -LogDir (Join-Path $root 'logs')
        $r.Status | Should -Be 'failed'
        $r.Error | Should -Match 'exited with code 3'
        $r.Verdict | Should -BeNullOrEmpty
        (Get-Content -LiteralPath $r.LogPath -Raw) | Should -Match 'fake failure'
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
        $r = Invoke-FamilyReview -RepoRoot $root -Project 'demo' -FamilyId 9001 -ClaudeExe $script:FakeCmd -LogDir (Join-Path $root 'logs')
        $r.Status | Should -Be 'ok'
        $rec = Read-Record $root
        $rec.cwd | Should -Be $root
        $allowed = @($rec.args)[[array]::IndexOf(@($rec.args), '--allowedTools') + 1]
        $allowed | Should -Match ([regex]::Escape('Bash(rg *)'))
    }

    It 'kills the process tree and fails on timeout' {
        $root = New-TestRepo
        Set-Fake 'sleep' $root
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-FamilyReview -RepoRoot $root -Project 'demo' -FamilyId 9001 -ClaudeExe $script:FakeCmd -TimeoutSeconds 3 -LogDir (Join-Path $root 'logs')
        $sw.Stop()
        $r.Status | Should -Be 'failed'
        $r.Error | Should -Match 'Timeout'
        $sw.Elapsed.TotalSeconds | Should -BeLessThan 45
        $rec = Read-Record $root
        Get-Process -Id ([int]$rec.pid) -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
    }

    It 'fails cleanly when the claude executable does not exist' {
        $root = New-TestRepo
        $r = Invoke-FamilyReview -RepoRoot $root -Project 'demo' -FamilyId 9001 -ClaudeExe 'no-such-claude-xyz' -LogDir (Join-Path $root 'logs')
        $r.Status | Should -Be 'failed'
        $r.Error | Should -Match 'not found'
    }
}
