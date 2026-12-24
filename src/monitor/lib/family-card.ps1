<#
  One Teams card per reviewed family (roadmap v1, step 5).

  Dot-source this file. Exported functions:
    New-FamilyCard   builds the Teams message (Adaptive Card 1.4) from an Invoke-FamilyReview result
    New-BudgetCard   builds the notice that the monthly budget of a project was reached
    New-AccessAlertCard  builds the alert that ADO rejects the access of the monitor
    Send-FamilyCard  posts a card (UTF-8 bytes) or, with -DryRunDir, writes the JSON and posts nothing

  Windows PowerShell 5.1, StrictMode Latest compatible. Pure ASCII on purpose: Spanish text is
  written with \uXXXX escapes and decoded by ConvertFrom-CardText.
#>

. (Join-Path $PSScriptRoot 'po-questions.ps1')

function ConvertFrom-CardText {
    # Decodes \uXXXX escapes so the .ps1 stays ASCII ('revisi\u00f3n' -> revision with accent).
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    return [regex]::Replace($Text, '\\u([0-9a-fA-F]{4})', { param($m) [string][char][Convert]::ToInt32($m.Groups[1].Value, 16) })
}

function Get-CardProp {
    param($Object, [Parameter(Mandatory)][string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $null
    }
    $p = $Object.PSObject.Properties[$Name]
    if ($p) { return $p.Value }
    return $null
}

function Limit-CardText {
    param([AllowEmptyString()][AllowNull()][string]$Text, [int]$Max = 300)
    if ($null -eq $Text) { return '' }
    $t = ($Text -replace '\s+', ' ').Trim()
    if ($t.Length -le $Max) { return $t }
    return $t.Substring(0, $Max - 3).TrimEnd() + '...'
}

function Get-CardMaxBytes {
    # Teams rejects messages over about 28 KB; the margin covers what the workflow adds.
    return 24576
}

function Get-CardJsonBytes {
    # Size as sent: PS 5.1 writes quotes, <, > and & as six-byte escapes.
    param([Parameter(Mandatory)]$Object)
    return [System.Text.Encoding]::UTF8.GetByteCount((ConvertTo-Json -InputObject $Object -Depth 20 -Compress))
}

function New-PoQuestionsPanel {
    # Items of the collapsible panel: whole questions in order while they fit in MaxBytes, then a
    # line with how many are missing.
    param([Parameter(Mandatory)][object[]]$Items, [Parameter(Mandatory)][int]$MaxBytes)
    $total = 0
    foreach ($it in $Items) { $total += @($it.Questions).Count }
    $missingLine = {
        param([int]$N)
        $what = if ($N -eq 1) { 'Falta 1 pregunta' } else { "Faltan $N preguntas" }
        @{ type = 'TextBlock'; text = "$what " + (ConvertFrom-CardText 'por el l\u00edmite de tama\u00f1o de Teams. La lista completa est\u00e1 en ') + (Get-PoQuestionsFileName) + (ConvertFrom-CardText ', en la carpeta de revisi\u00f3n.'); wrap = $true; weight = 'Bolder' }
    }
    $left = $MaxBytes - (Get-CardJsonBytes (& $missingLine $total)) - 1
    $out = New-Object System.Collections.Generic.List[object]
    $shown = 0
    :all foreach ($it in $Items) {
        $blocks = @(@{ type = 'TextBlock'; text = "$(Get-PoItemLabel $it): $(Limit-CardText $it.Title 200)"; weight = 'Bolder'; wrap = $true; separator = $true })
        foreach ($q in $it.Questions) {
            # Bold number: "3. text" would be read as a Markdown list and renumbered.
            $blocks += @{ type = 'TextBlock'; text = "**$($q.Number).** $($q.Text)"; wrap = $true; spacing = 'Small' }
            $size = 0
            foreach ($b in $blocks) { $size += (Get-CardJsonBytes $b) + 1 }
            if ($size -gt $left) { break all }
            foreach ($b in $blocks) { $out.Add($b) }
            $left -= $size
            $shown++
            $blocks = @()
        }
    }
    if ($shown -lt $total) { $out.Add((& $missingLine ($total - $shown))) }
    return [pscustomobject]@{ Total = $total; Blocks = $out.ToArray() }
}

function New-FamilyCard {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Result,
        [AllowEmptyString()][AllowNull()][string]$FamilyTitle,
        [Parameter(Mandatory)][string]$Org,
        [Parameter(Mandatory)][string]$AdoProject
    )

    $familyId = [int](Get-CardProp $Result 'FamilyId')
    $status = [string](Get-CardProp $Result 'Status')
    $verdict = [string](Get-CardProp $Result 'Verdict')
    $folder = [string](Get-CardProp $Result 'FolderPath')
    $err = [string](Get-CardProp $Result 'Error')
    $oq = @(Get-CardProp $Result 'OpenQuestions' | Where-Object { $null -ne $_ })

    $title = Limit-CardText $FamilyTitle 200
    if (-not $title) { $title = ConvertFrom-CardText '(sin t\u00edtulo)' }

    $isDryRun = ($status -eq 'dry-run')
    $header = (ConvertFrom-CardText 'Revisi\u00f3n de familia') + " US #$familyId"
    if ($isDryRun) { $header = (ConvertFrom-CardText '[SIMULACI\u00d3N] ') + $header }

    switch ($status) {
        'ok' {
            switch ($verdict) {
                'APPROVED' { $verdictText = 'APPROVED (aprobada por el validador)'; $color = 'Good' }
                'REJECTED' { $verdictText = ConvertFrom-CardText 'REJECTED (rechazada tras la ronda de correcci\u00f3n; ver validation.md)'; $color = 'Attention' }
                default    { $verdictText = 'Sin veredicto'; $color = 'Warning' }
            }
        }
        'dry-run' {
            $verdictText = ConvertFrom-CardText 'Simulaci\u00f3n (dry-run): no se ejecut\u00f3 la revisi\u00f3n'
            $color = 'Accent'
        }
        default {
            $summary = Limit-CardText $err 300
            if (-not $summary) { $summary = 'error no informado' }
            $verdictText = "Fallo: $summary"
            $color = 'Attention'
        }
    }

    $body = New-Object System.Collections.ArrayList
    [void]$body.Add(@{ type = 'TextBlock'; id = "family-$familyId"; text = $header; weight = 'Bolder'; size = 'Medium'; wrap = $true })
    [void]$body.Add(@{ type = 'TextBlock'; text = $title; wrap = $true; spacing = 'None' })
    [void]$body.Add(@{ type = 'TextBlock'; text = "Veredicto: $verdictText"; color = $color; weight = 'Bolder'; wrap = $true })

    $qLines = @()
    foreach ($q in @($oq | Sort-Object { [int](Get-CardProp $_ 'ItemId') })) {
        $n = [int](Get-CardProp $q 'Count')
        $word = if ($n -eq 1) { 'pregunta abierta' } else { 'preguntas abiertas' }
        $qLines += ('#{0}: {1} {2}' -f [int](Get-CardProp $q 'ItemId'), $n, $word)
    }
    if ($qLines.Count -gt 0) {
        [void]$body.Add(@{ type = 'TextBlock'; text = (ConvertFrom-CardText 'Preguntas abiertas por \u00edtem:'); weight = 'Bolder'; wrap = $true })
        [void]$body.Add(@{ type = 'TextBlock'; text = ($qLines -join "`n`n"); wrap = $true; spacing = 'Small' })
    } elseif ($status -eq 'ok') {
        [void]$body.Add(@{ type = 'TextBlock'; text = 'Preguntas abiertas: sin propuestas en la carpeta.'; wrap = $true })
    }

    $panelIndex = $body.Count
    if ($folder) {
        [void]$body.Add(@{ type = 'TextBlock'; text = ConvertFrom-CardText 'Carpeta de revisi\u00f3n (local):'; weight = 'Bolder'; wrap = $true })
        [void]$body.Add(@{ type = 'TextBlock'; text = $folder; fontType = 'Monospace'; wrap = $true; spacing = 'Small' })
    }
    [void]$body.Add(@{ type = 'TextBlock'; text = ConvertFrom-CardText 'Las propuestas son borradores para aprobaci\u00f3n de QA. No se modific\u00f3 nada en ADO.'; isSubtle = $true; size = 'Small'; wrap = $true })

    $url = 'https://dev.azure.com/{0}/{1}/_workitems/edit/{2}' -f [uri]::EscapeDataString($Org), [uri]::EscapeDataString($AdoProject), $familyId

    $card = @{
        type        = 'message'
        attachments = @(
            @{
                contentType = 'application/vnd.microsoft.card.adaptive'
                content     = @{
                    '$schema' = 'http://adaptivecards.io/schemas/adaptive-card.json'
                    type      = 'AdaptiveCard'
                    version   = '1.4'
                    body      = @($body.ToArray())
                    actions   = @(
                        @{ type = 'Action.OpenUrl'; title = 'Abrir US en ADO'; url = $url }
                    )
                }
            }
        )
    }

    # Only for a finished review: a failed run may have left half-written proposals.
    try {
        $poItems = @(if ($status -eq 'ok') { Get-PoQuestionItems -FamilyId $familyId -OpenQuestions $oq })
        if ($poItems.Count -gt 0) {
            $container = @{ type = 'Container'; id = 'po-questions'; isVisible = $false; items = @() }
            $toggle = @{ type = 'Action.ToggleVisibility'; title = 'Ver preguntas para el PO (99999)'; targetElements = @('po-questions') }
            $actionSet = @{ type = 'ActionSet'; actions = @($toggle) }
            # 2: the commas that join both elements to the body.
            $room = (Get-CardMaxBytes) - (Get-CardJsonBytes $card) - (Get-CardJsonBytes $container) - (Get-CardJsonBytes $actionSet) - 2
            $panel = New-PoQuestionsPanel -Items $poItems -MaxBytes $room
            $toggle.title = "Ver preguntas para el PO ($($panel.Total))"
            $container.items = $panel.Blocks
            $body.Insert($panelIndex, $actionSet)
            $body.Insert($panelIndex + 1, $container)
            $card.attachments[0].content.body = @($body.ToArray())
        }
    } catch {
        # The card without the panel is complete: never lose it for an extra.
        Write-Warning "Tarjeta de la familia ${familyId} sin el panel de preguntas: $($_.Exception.Message)" -WarningAction Continue
    }
    return $card
}

function New-NoticeCard {
    # Warning card of the monitor itself (no family): a title and the given body blocks.
    param([Parameter(Mandatory)][string]$Title, [Parameter(Mandatory)][hashtable[]]$Blocks)
    return @{
        type        = 'message'
        attachments = @(
            @{
                contentType = 'application/vnd.microsoft.card.adaptive'
                content     = @{
                    '$schema' = 'http://adaptivecards.io/schemas/adaptive-card.json'
                    type      = 'AdaptiveCard'
                    version   = '1.4'
                    body      = @(@{ type = 'TextBlock'; text = $Title; weight = 'Bolder'; size = 'Medium'; color = 'Warning'; wrap = $true }) + $Blocks
                }
            }
        )
    }
}

function New-AccessAlertCard {
    param(
        [Parameter(Mandatory)][string]$ProjectName,
        [Parameter(Mandatory)][string]$Machine,
        [Parameter(Mandatory)][string]$Org,
        [Parameter(Mandatory)][datetime]$Since,
        [Parameter(Mandatory)][int]$Failures,
        [Parameter(Mandatory)][string]$Reason
    )
    $lines = @(
        "Equipo: $Machine",
        "Desde: $($Since.ToUniversalTime().ToString('yyyy-MM-dd HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)) UTC",
        "Ciclos fallidos seguidos: $Failures",
        "Motivo: $Reason"
    )
    $what = ConvertFrom-CardText 'Es posible que la sesi\u00f3n haya vencido o que el acceso haya sido rechazado. En ese equipo, con el usuario que ejecuta el monitor, abra PowerShell en la carpeta del repositorio e inicie sesi\u00f3n con este comando:'
    $command = ". ./src/lib/ado-powershell/scripts/ado-base.ps1; Get-AdoGcmToken -Org '$Org' -AllowInteractive -TimeoutSec 300 | Out-Null"
    $then = ConvertFrom-CardText 'Si el monitor usa un PAT, renueve ADO_PAT en config.ps1. No se pierde ning\u00fan cambio: el monitor se reanuda solo en el siguiente ciclo con acceso.'
    return New-NoticeCard -Title "Monitor sin acceso a Azure DevOps: $ProjectName" -Blocks @(
        @{ type = 'TextBlock'; text = ($lines -join "`n`n"); wrap = $true },
        @{ type = 'TextBlock'; text = $what; wrap = $true },
        @{ type = 'TextBlock'; text = $command; fontType = 'Monospace'; wrap = $true },
        @{ type = 'TextBlock'; text = $then; wrap = $true }
    )
}

function New-BudgetCard {
    param(
        [Parameter(Mandatory)][string]$ProjectName,
        [Parameter(Mandatory)][string]$Month,
        [Parameter(Mandatory)][decimal]$SpentUsd,
        [Parameter(Mandatory)][decimal]$LimitUsd,
        [Parameter(Mandatory)][int]$Waiting
    )
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $lines = @(
        "Gastado en $Month (UTC): USD $($SpentUsd.ToString('0.00', $inv))",
        ((ConvertFrom-CardText 'L\u00edmite mensual: USD ') + $LimitUsd.ToString('0.00', $inv)),
        "Familias en espera: $Waiting"
    )
    $resume = ConvertFrom-CardText 'Las revisiones se reanudan el pr\u00f3ximo mes o al aumentar monthlyBudgetUsd en el config.json del proyecto. Las familias en espera no se pierden.'
    return New-NoticeCard -Title "Presupuesto mensual alcanzado: $ProjectName" -Blocks @(
        @{ type = 'TextBlock'; text = ($lines -join "`n`n"); wrap = $true },
        @{ type = 'TextBlock'; text = $resume; wrap = $true }
    )
}

function Get-FamilyCardId {
    # Family id carried by the card (first body element id "family-<id>"), or 0.
    param([Parameter(Mandatory)][hashtable]$Card)
    try {
        foreach ($el in @($Card['attachments'][0]['content']['body'])) {
            $id = Get-CardProp $el 'id'
            if ($id -and ([string]$id) -match '^family-(\d+)$') { return [int]$Matches[1] }
        }
    } catch { }
    return 0
}

function Send-FamilyCard {
    [CmdletBinding()]
    param(
        [hashtable]$Card,
        # Alternative to -Card: the already serialized card (retry of an undelivered card).
        [string]$CardJson,
        [AllowEmptyString()][AllowNull()][string]$WebhookUrl,
        [string]$DryRunDir
    )
    if ($Card) {
        $json = $Card | ConvertTo-Json -Depth 20 -Compress
        $cardId = Get-FamilyCardId -Card $Card
    } elseif ($CardJson) {
        $json = $CardJson
        $m = [regex]::Match($CardJson, '"id"\s*:\s*"family-(\d+)"')
        $cardId = if ($m.Success) { [int]$m.Groups[1].Value } else { 0 }
    } else {
        throw 'Send-FamilyCard: pass -Card or -CardJson'
    }

    if ($DryRunDir) {
        if (-not (Test-Path -LiteralPath $DryRunDir)) { New-Item -ItemType Directory -Path $DryRunDir -Force | Out-Null }
        $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssfffZ')
        $name = 'card-family-{0}-{1}.json' -f $cardId, $stamp
        $path = Join-Path $DryRunDir $name
        [System.IO.File]::WriteAllText($path, $json, (New-Object System.Text.UTF8Encoding($false)))
        return $path
    }

    if (-not $WebhookUrl) { throw 'Send-FamilyCard: WebhookUrl is empty and no -DryRunDir was given' }
    # PS 5.1 encodes a [string] body with the system codepage; send UTF-8 bytes (gotcha 7).
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    try {
        Invoke-RestMethod -Method POST -Uri $WebhookUrl -Body $bytes -ContentType 'application/json; charset=utf-8' -ErrorAction Stop | Out-Null
    } catch {
        # Never echo the webhook URL (it is a secret).
        throw "Send-FamilyCard: POST to the Teams webhook failed: $($_.Exception.Message.Replace($WebhookUrl, '(webhook URL)'))"
    }
    return $null
}
