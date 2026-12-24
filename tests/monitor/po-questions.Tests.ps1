<#
  Pester 5 tests for src/monitor/lib/po-questions.ps1 and src/review/write-po-questions.ps1.
  Offline and fictional. Pure ASCII on purpose: accents are built from \uXXXX escapes.
#>

BeforeAll {
    Set-StrictMode -Version Latest
    $script:Repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
    . (Join-Path $script:Repo 'src\monitor\lib\family-review.ps1')
    $script:Fixture = Join-Path $script:Repo 'tests\fixtures\monitor-review\family-9001'
    $script:Cli = Join-Path $script:Repo 'src\review\write-po-questions.ps1'
    function U([string]$s) { return [regex]::Unescape($s) }
    function New-Entry([int]$Id, [string]$Type, [string]$Title, [object[]]$Questions, [string]$Url = '') {
        $n = 0
        $q = @(foreach ($t in $Questions) { $n++; [pscustomobject]@{ Number = $n; Text = $t } })
        return [pscustomobject]@{ ItemId = $Id; Count = $q.Count; Type = $Type; Title = $Title; Url = $Url; Questions = $q }
    }
    function Invoke-Cli([string[]]$CliArgs) {
        $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script:Cli @CliArgs 2>&1 | Out-String
        return [pscustomobject]@{ Exit = $LASTEXITCODE; Out = $out }
    }
}

Describe 'ConvertTo-PoQuestionText' {
    It 'cleans <Name>' -ForEach @(
        @{ Name = 'a source tag'; In = 'Hoy se bloquea [fuente: contexto specs qa/a.md:1-2]. Sigue igual?'; Out = 'Hoy se bloquea. Sigue igual?' }
        @{ Name = 'consecutive tags'; In = 'A [fuente: x a.md:1] [fuente: x b.md:2], y B'; Out = 'A, y B' }
        @{ Name = 'tags joined by punctuation'; In = 'A [fuente: x a.md:1]; [fuente: x b.md:2] y [fuente: c]. B'; Out = 'A. B' }
        @{ Name = 'a tag with its status'; In = 'A [fuente: x a.md:1] (current-behavior, POR-REVALIDAR-DEV), por lo que B'; Out = 'A, por lo que B' }
        @{ Name = 'a status sentence'; In = 'A [fuente: x a.md:1] (especificaciones marcadas POR-REVALIDAR-DEV). B'; Out = 'A. B' }
        @{ Name = 'a status without tag'; In = 'A (current-behavior, INFERRED). B'; Out = 'A. B' }
        @{ Name = 'a tag alone in parentheses'; In = 'A ([fuente: x a.md:1]). B'; Out = 'A. B' }
        @{ Name = 'a tag closing a parenthesis'; In = 'A (como hoy; [fuente: x a.md:1]). B'; Out = 'A (como hoy). B' }
        @{ Name = 'finding IDs'; In = 'A [EV-1001-02] y B (EV-FAM-01, VAL-03).'; Out = 'A y B.' }
        @{ Name = 'a markdown link'; In = 'Ver [#1002](https://dev.azure.com/contoso/p/_workitems/edit/1002).'; Out = 'Ver #1002.' }
        @{ Name = 'a status mixed with own words'; In = 'Sigue el filtro (current-behavior, pantalla de asignacion)?'; Out = 'Sigue el filtro (pantalla de asignacion)?' }
        @{ Name = 'a status between own words'; In = 'A ("RN-1: Precio, por linea", current-behavior, no verificado). B'; Out = 'A ("RN-1: Precio, por linea", no verificado). B' }
        @{ Name = 'a status closing own words'; In = 'A (contexto, current-behavior, INFERRED). B'; Out = 'A (contexto). B' }
        @{ Name = 'an uppercase link'; In = 'Ver [Abrir](HTTPS://evil.example).'; Out = 'Ver Abrir.' }
        @{ Name = 'a link with a title'; In = 'Ver [Abrir](https://evil.example "t").'; Out = 'Ver Abrir.' }
        @{ Name = 'a link with spaces'; In = 'Ver [Abrir]( https://evil.example ).'; Out = 'Ver Abrir.' }
        @{ Name = 'a nested link'; In = 'Ver [[x](https://a.example)](https://evil.example).'; Out = 'Ver [x] (https://evil.example).' }
        @{ Name = 'an image'; In = 'Ver ![x](https://evil.example/a.png).'; Out = 'Ver x.' }
    ) { ConvertTo-PoQuestionText -Text $In | Should -BeExactly $Out }

    It 'does not touch <Name>' -ForEach @(
        @{ Name = 'an own parenthesis after a tag'; In = 'A [fuente: x a.md:1] (comportamiento no confirmado). B'; Out = 'A (comportamiento no confirmado). B' }
        @{ Name = 'brackets and quotes'; In = 'El asunto "Factura [CLIENTE] - [CODIGO]" (ver #1002, criterio 3) usa fn() ?'; Out = 'El asunto "Factura [CLIENTE] - [CODIGO]" (ver #1002, criterio 3) usa fn() ?' }
        @{ Name = 'a sentence that mentions a status'; In = 'A (solo aparece en un extracto current-behavior de BK). B'; Out = 'A (solo aparece en un extracto current-behavior de BK). B' }
        @{ Name = 'similar words'; In = 'El campo NEVA-10 y PREV-2 -> OK'; Out = 'El campo NEVA-10 y PREV-2 -> OK' }
    ) { ConvertTo-PoQuestionText -Text $In | Should -BeExactly $Out }
}

Describe 'Get-FamilyReviewSummary questions' {
    It 'joins wrapped lines that start with a work item reference or a long number' {
        $d = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Path $d | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $d 'proposal-WI-7.md'), "# P - Task #7 `"T`"`n`n## Preguntas abiertas para producto`n`n1. Coincide con`n#9002 para la grilla?`n2. Que documento es`n7800012345. Confirmar?`n`n### Notas`ntexto`n")
        $e = @((Get-FamilyReviewSummary -FolderPath $d).OpenQuestions)[0]
        $e.Count | Should -Be 2
        $e.Questions[0].Text | Should -BeExactly 'Coincide con #9002 para la grilla?'
        $e.Questions[1].Text | Should -BeExactly 'Que documento es 7800012345. Confirmar?'
    }
}

Describe 'New-PoQuestionsDocument' {
    It 'lists the User Story first, then Tasks by ID, with links, original numbers and no jargon' {
        $us = New-Entry 1005 'User Story' 'Registro' @('Uno [fuente: x a.md:1]?', 'Dos?') 'https://dev.azure.com/contoso/p/_workitems/edit/1005'
        $us.Questions[1].Number = 4
        $doc = New-PoQuestionsDocument -FamilyId 1005 -OpenQuestions @((New-Entry 1002 'Task' 'Grilla' @('Tres?')), (New-Entry 1003 'Task' 'Vacia' @()), $us)
        $doc | Should -Match '^# .*User Story #1005 "Registro"'
        $doc | Should -Match 'https://dev\.azure\.com/contoso/p/_workitems/edit/1005'
        $doc | Should -Match '\*\*1\.\*\* Uno\?'
        $doc | Should -Match '\*\*4\.\*\* Dos\?'
        $doc | Should -Match 'Azure DevOps'
        $doc | Should -Not -Match 'fuente|#1003|\\u00'
        $doc.IndexOf('## User Story #1005') | Should -BeGreaterThan 0
        $doc.IndexOf('## User Story #1005') | Should -BeLessThan $doc.IndexOf('## Task #1002')
    }
    It 'disarms links in titles and shows angle brackets as text' {
        $doc = New-PoQuestionsDocument -FamilyId 1 -OpenQuestions @((New-Entry 1 'User Story' 'T [Abrir](https://evil.example)' @('Usa <nombre> o <img src=x>, y 3 < 4?')))
        $doc | Should -Not -Match 'evil'
        $doc | Should -Match ([regex]::Escape('Usa \<nombre> o \<img src=x>, y 3 < 4?'))
    }
    It 'returns null without questions' {
        New-PoQuestionsDocument -FamilyId 1 -OpenQuestions @((New-Entry 1 'User Story' 'x' @())) | Should -BeNullOrEmpty
        New-PoQuestionsDocument -FamilyId 1 -OpenQuestions @() | Should -BeNullOrEmpty
    }
}

Describe 'write-po-questions.ps1' {
    BeforeEach {
        $script:Dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '\9001')
        New-Item -ItemType Directory -Path $script:Dir -Force | Out-Null
    }
    It 'writes po-questions.md as UTF-8 without BOM' {
        Copy-Item (Join-Path $script:Fixture '*') $script:Dir
        $r = Invoke-Cli @('-Folder', $script:Dir)
        $r.Exit | Should -Be 0
        $bytes = [System.IO.File]::ReadAllBytes((Join-Path $script:Dir 'po-questions.md'))
        $bytes[0] | Should -Be 0x23
        $t = [System.Text.Encoding]::UTF8.GetString($bytes)
        $t | Should -Match ([regex]::Escape((U '\u00bfQu\u00e9 rol aprueba la mantenci\u00f3n registrada?')))
        $t | Should -Match '## Task #9002 "Grilla de mantenciones"'
    }
    It 'honors -Out' {
        Copy-Item (Join-Path $script:Fixture '*') $script:Dir
        $o = Join-Path $TestDrive 'other.md'
        (Invoke-Cli @('-Folder', $script:Dir, '-Out', $o)).Exit | Should -Be 0
        Test-Path $o | Should -BeTrue
        Test-Path (Join-Path $script:Dir 'po-questions.md') | Should -BeFalse
    }
    It 'says so and writes nothing without questions' {
        Copy-Item (Join-Path $script:Fixture 'proposal-WI-9003.md') $script:Dir
        $r = Invoke-Cli @('-Folder', $script:Dir)
        $r.Exit | Should -Be 0
        $r.Out | Should -Match 'No hay preguntas'
        Test-Path (Join-Path $script:Dir 'po-questions.md') | Should -BeFalse
    }
    It 'exits 2 on a missing folder or one without proposals' {
        (Invoke-Cli @('-Folder', (Join-Path $TestDrive 'nope'))).Exit | Should -Be 2
        (Invoke-Cli @('-Folder', $script:Dir)).Exit | Should -Be 2
    }
}
