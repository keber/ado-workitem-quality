<#
  Pester 5 tests for src/monitor/lib/family-card.ps1. Offline: Invoke-RestMethod is mocked.
  Run: powershell -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -MinimumVersion 5.0; Invoke-Pester -Path tests/monitor -Output Detailed"
  Pure ASCII on purpose: accented expectations are built from \uXXXX escapes.
#>

BeforeAll {
    Set-StrictMode -Version Latest
    $script:Repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
    . (Join-Path $script:Repo 'src\monitor\lib\family-card.ps1')

    function U([string]$s) { return [regex]::Unescape($s) }

    function Get-CardJson($Card) { return ($Card | ConvertTo-Json -Depth 20) }

    function Get-BodyText($Card) {
        return (@($Card.attachments[0].content.body | ForEach-Object { $_.text }) -join "`n")
    }

    $script:OkResult = [pscustomobject]@{
        FamilyId      = 9001
        Status        = 'ok'
        Verdict       = 'APPROVED'
        FolderPath    = 'C:\repo\reviews\demo\9001'
        OpenQuestions = @(
            [pscustomobject]@{ ItemId = 9002; Count = 1 },
            [pscustomobject]@{ ItemId = 9001; Count = 3 },
            [pscustomobject]@{ ItemId = 9003; Count = 0 }
        )
        Error         = $null
        LogPath       = 'C:\repo\state\demo\logs\family-9001.log'
    }
}

Describe 'New-FamilyCard' {
    It 'builds an adaptive card 1.4 with id, title, verdict, questions per item, folder and ADO link' {
        $card = New-FamilyCard -Result $script:OkResult -FamilyTitle (U 'Registro de mantenci\u00f3n') -Org 'my-org' -AdoProject 'Demo Project'
        $card.type | Should -Be 'message'
        $att = $card.attachments[0]
        $att.contentType | Should -Be 'application/vnd.microsoft.card.adaptive'
        $att.content.version | Should -Be '1.4'
        $att.content.type | Should -Be 'AdaptiveCard'

        $text = Get-BodyText $card
        $text | Should -Match 'US #9001'
        $text | Should -Match ([regex]::Escape((U 'Registro de mantenci\u00f3n')))
        $text | Should -Match 'Veredicto: APPROVED'
        $text | Should -Match '#9001: 3 preguntas abiertas'
        $text | Should -Match '#9002: 1 pregunta abierta'
        $text | Should -Match '#9003: 0 preguntas abiertas'
        $text.IndexOf('#9001:') | Should -BeLessThan $text.IndexOf('#9002:')
        $text | Should -Match ([regex]::Escape('C:\repo\reviews\demo\9001'))

        $action = $att.content.actions[0]
        $action.type | Should -Be 'Action.OpenUrl'
        $action.url | Should -Be 'https://dev.azure.com/my-org/Demo%20Project/_workitems/edit/9001'
    }

    It 'keeps Spanish accents in the JSON' {
        $card = New-FamilyCard -Result $script:OkResult -FamilyTitle 'X' -Org 'o' -AdoProject 'p'
        $json = Get-CardJson $card
        $json | Should -Match ([regex]::Escape((U 'Revisi\u00f3n de familia')))
        $json | Should -Match ([regex]::Escape((U 'Carpeta de revisi\u00f3n')))
        $json | Should -Match ([regex]::Escape((U 'por \u00edtem')))
    }

    It 'shows Fallo with a truncated error for a failed run' {
        $failed = [pscustomobject]@{
            FamilyId = 9001; Status = 'failed'; Verdict = $null; FolderPath = 'C:\repo\reviews\demo\9001'
            OpenQuestions = @(); Error = ('Timeout: ' + ('x' * 1000)); LogPath = $null
        }
        $card = New-FamilyCard -Result $failed -FamilyTitle 'T' -Org 'o' -AdoProject 'p'
        $text = Get-BodyText $card
        $text | Should -Match 'Veredicto: Fallo: Timeout: x+\.\.\.'
        $verdictLine = @($card.attachments[0].content.body | Where-Object { $_.text -like 'Veredicto:*' })[0].text
        $verdictLine.Length | Should -BeLessThan 340
        $text | Should -Match ([regex]::Escape('C:\repo\reviews\demo\9001'))
    }

    It 'marks a dry-run card' {
        $dry = @{ FamilyId = 9001; Status = 'dry-run'; FolderPath = 'C:\repo\reviews\demo\9001' }
        $card = New-FamilyCard -Result $dry -FamilyTitle '' -Org 'o' -AdoProject 'p'
        $text = Get-BodyText $card
        $text | Should -Match ([regex]::Escape((U '[SIMULACI\u00d3N]')))
        $text | Should -Match 'dry-run'
        $text | Should -Match ([regex]::Escape((U '(sin t\u00edtulo)')))
    }
}

Describe 'New-BudgetCard' {
    It 'states project, spent, limit, waiting families and how reviews resume, with decimal points' {
        $old = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = 'es-CL'
            $card = New-BudgetCard -ProjectName 'demo' -Month '2026-12' -SpentUsd 1101.25 -LimitUsd 1100 -Waiting 4
        } finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $old }
        $card.type | Should -Be 'message'
        $card.attachments[0].contentType | Should -Be 'application/vnd.microsoft.card.adaptive'
        $card.attachments[0].content.version | Should -Be '1.4'
        $text = Get-BodyText $card
        $text | Should -Match 'demo'
        $text | Should -Match '2026-12'
        $text | Should -Match ([regex]::Escape('USD 1101.25'))
        $text | Should -Match ([regex]::Escape('USD 1100.00'))
        $text | Should -Match 'Familias en espera: 4'
        $text | Should -Match ([regex]::Escape((U 'pr\u00f3ximo mes')))
        $text | Should -Match 'monthlyBudgetUsd'
        $text | Should -Not -Match ([regex]::Escape('\u00'))
    }

    It 'can be written by Send-FamilyCard in a dry run' {
        $card = New-BudgetCard -ProjectName 'demo' -Month '2026-12' -SpentUsd 10 -LimitUsd 10 -Waiting 1
        $path = Send-FamilyCard -Card $card -DryRunDir (Join-Path $TestDrive 'dry-budget')
        ([System.IO.File]::ReadAllText($path) | ConvertFrom-Json).type | Should -Be 'message'
    }
}

Describe 'New-AccessAlertCard' {
    It 'states project, machine, start, failed cycles, reason and how to sign in again' {
        $card = New-AccessAlertCard -ProjectName 'demo' -Machine 'PC-01' -Org 'contoso' -Since ([datetime]::new(2026, 12, 10, 11, 5, 0, [System.DateTimeKind]::Utc)) -Failures 4 -Reason 'HTTP 403 (VS403463)'
        $card.type | Should -Be 'message'
        $card.attachments[0].content.version | Should -Be '1.4'
        $text = Get-BodyText $card
        $text | Should -Match 'demo'
        $text | Should -Match 'PC-01'
        $text | Should -Match '2026-12-10 11:05 UTC'
        $text | Should -Match 'Ciclos fallidos seguidos: 4'
        $text | Should -Match ([regex]::Escape('HTTP 403 (VS403463)'))
        $text | Should -Match ([regex]::Escape((U 'Es posible que la sesi\u00f3n haya vencido o que el acceso haya sido rechazado')))
        $text | Should -Match ([regex]::Escape(". ./src/lib/ado-powershell/scripts/ado-base.ps1; Get-AdoGcmToken -Org 'contoso' -AllowInteractive -TimeoutSec 300 | Out-Null"))
        $text | Should -Match 'ADO_PAT'
        $text | Should -Not -Match ([regex]::Escape('\u00'))
        $text | Should -Not -Match 'https?://'
    }
}

Describe 'Send-FamilyCard' {
    BeforeEach {
        Mock Invoke-RestMethod { }
    }

    It 'with -DryRunDir writes UTF-8 JSON without BOM and never posts' {
        $card = New-FamilyCard -Result $script:OkResult -FamilyTitle (U 'Revisi\u00f3n') -Org 'o' -AdoProject 'p'
        $dir = Join-Path $TestDrive 'dry'
        $path = Send-FamilyCard -Card $card -WebhookUrl 'https://example.invalid/hook' -DryRunDir $dir
        Should -Invoke Invoke-RestMethod -Times 0 -Exactly
        Test-Path $path | Should -BeTrue
        (Split-Path $path -Leaf) | Should -Match '^card-family-9001-\d{8}T\d{9}Z\.json$'
        $bytes = [System.IO.File]::ReadAllBytes($path)
        ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB) | Should -BeFalse
        $parsed = [System.Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json
        $parsed.attachments[0].content.version | Should -Be '1.4'
        ([System.Text.Encoding]::UTF8.GetString($bytes)) | Should -Match ([regex]::Escape((U 'Revisi\u00f3n de familia')))
    }

    It 'posts UTF-8 bytes once without -DryRunDir and returns null' {
        $card = New-FamilyCard -Result $script:OkResult -FamilyTitle (U 'Revisi\u00f3n') -Org 'o' -AdoProject 'p'
        $r = Send-FamilyCard -Card $card -WebhookUrl 'https://example.invalid/hook'
        $r | Should -BeNullOrEmpty
        Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter {
            $Method -eq 'POST' -and $Body -is [byte[]] -and $ContentType -eq 'application/json; charset=utf-8' -and
            ([System.Text.Encoding]::UTF8.GetString($Body) -match [regex]::Escape((U 'Revisi\u00f3n de familia')))
        }
    }

    It 'throws on POST failure without echoing the webhook URL' {
        Mock Invoke-RestMethod { throw 'boom' }
        $card = New-FamilyCard -Result $script:OkResult -FamilyTitle 'T' -Org 'o' -AdoProject 'p'
        $err = $null
        try { Send-FamilyCard -Card $card -WebhookUrl 'https://secret.invalid/hook-token' } catch { $err = $_.Exception.Message }
        $err | Should -Match 'POST to the Teams webhook failed'
        $err | Should -Not -Match 'hook-token'
    }

    It 'removes the webhook URL from an error that quotes it' {
        Mock Invoke-RestMethod { throw "Invalid URI: $Uri" }
        $err = $null
        try { Send-FamilyCard -CardJson '{}' -WebhookUrl 'https://secret.invalid/hook-token' } catch { $err = $_.Exception.Message }
        $err | Should -Match 'Invalid URI'
        $err | Should -Not -Match 'secret|hook-token'
    }

    It 'resends an already serialized card with -CardJson unchanged (retry path)' {
        $card = New-FamilyCard -Result $script:OkResult -FamilyTitle (U 'Revisi\u00f3n') -Org 'o' -AdoProject 'p'
        $json = $card | ConvertTo-Json -Depth 20
        Send-FamilyCard -CardJson $json -WebhookUrl 'https://example.invalid/hook' | Should -BeNullOrEmpty
        Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter { [System.Text.Encoding]::UTF8.GetString($Body) -eq $json }
        $path = Send-FamilyCard -CardJson $json -DryRunDir (Join-Path $TestDrive 'dry-json')
        (Split-Path $path -Leaf) | Should -Match '^card-family-9001-'
    }

    It 'throws when there is no webhook and no dry-run dir' {
        $card = New-FamilyCard -Result $script:OkResult -FamilyTitle 'T' -Org 'o' -AdoProject 'p'
        { Send-FamilyCard -Card $card -WebhookUrl '' } | Should -Throw '*WebhookUrl is empty*'
        Should -Invoke Invoke-RestMethod -Times 0 -Exactly
    }
}
