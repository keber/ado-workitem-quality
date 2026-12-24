<#
  Open questions of a family review, written for the product owner: no source tags, finding IDs or
  verdicts. Input: the OpenQuestions entries of Get-FamilyReviewSummary.

  Dot-source this file (family-review.ps1 and family-card.ps1 already do). Exported functions:
    ConvertTo-PoQuestionText   removes the internal jargon of one question
    Get-PoQuestionItems        items that have questions: the family root first, then by ID
    New-PoQuestionsDocument    Markdown document of one family, or $null without questions
    Save-PoQuestionsDocument   writes it as UTF-8 without BOM

  Windows PowerShell 5.1, StrictMode Latest compatible. Pure ASCII on purpose.
#>

function Get-PoQuestionsFileName { return 'po-questions.md' }

# One status word, as the proposer writes it inside a parenthesis.
$script:PoStatusPattern = '(?:especificaci\w+\s+marcad\w+\s+)?`?(?:current-behavior|INFERRED|POR-REVALIDAR[\w-]*)`?'
$script:PoJargonPattern = & {
    # Only a parenthesis made of nothing but status words.
    $status = "\(\s*$script:PoStatusPattern(?:\s*[,;]\s*$script:PoStatusPattern)*\s*\)"
    $finding = '(?:EV|VAL)-(?:(?:FAM|\d+)-)?\d+\b'
    # One source tag with its optional status, a status alone, or finding IDs in their brackets.
    $unit = "(?:\[fuente:[^\]]*\](?:\s*$status)?|$status|[\[(]\s*$finding(?:\s*(?:,|;|y|a)\s*$finding)*\s*[\])]|(?<![\w-])$finding)"
    $list = "$unit(?:\s*(?:[,;]|\by\b)?\s*$unit)*"
    # Leading space goes with the jargon; a separator goes only when the jargon closed a parenthesis.
    "\s*\(\s*$list\s*\)|\s*[,;]?\s*$list(?=\s*\))|\s*$list"
}

function ConvertTo-PoQuestionText {
    # Only removes: every other word, quoted text and #ID stays as written.
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $t = [regex]::Replace($Text, $script:PoJargonPattern, '')
    # A status word next to own words: "(current-behavior, grid)" keeps "(grid)".
    $t = [regex]::Replace($t, "\s*[,;]\s*$script:PoStatusPattern(?=\s*[,;)])", '')
    $t = [regex]::Replace($t, "(?<=\(\s*)$script:PoStatusPattern\s*[,;]\s*", '')
    return (Remove-PoLinks -Text $t).Trim()
}

function Remove-PoLinks {
    # The text comes from ADO through a model: a link could show one thing and open another. Known
    # targets are dropped; any other link syntax left is broken with a space.
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $t = [regex]::Replace($Text, '(?i)!?\[([^\[\]]+)\]\(\s*(?:https?://|\.{0,2}/|[\w./-]+\.md)[^)]*\)', '$1')
    return $t.Replace('](', '] (')
}

function Get-PoItemLabel {
    param([Parameter(Mandatory)]$Item)
    $type = if ($Item.Type) { $Item.Type } else { "$([char]0xCD)tem" }
    return "$type #$($Item.ItemId)"
}

function Get-PoQuestionItems {
    param([Parameter(Mandatory)][int]$FamilyId, [AllowEmptyCollection()][AllowNull()][object[]]$OpenQuestions)
    foreach ($e in @($OpenQuestions | Where-Object { $null -ne $_ -and $_.PSObject.Properties['Questions'] -and @($_.Questions).Count -gt 0 } |
                Sort-Object @{ Expression = { [int]$_.ItemId -ne $FamilyId } }, @{ Expression = { [int]$_.ItemId } })) {
        [pscustomobject]@{
            ItemId = [int]$e.ItemId; Type = $e.Type; Title = Remove-PoLinks -Text ([string]$e.Title); Url = $e.Url
            Questions = @($e.Questions | ForEach-Object { [pscustomobject]@{ Number = $_.Number; Text = ConvertTo-PoQuestionText -Text $_.Text } })
        }
    }
}

function New-PoQuestionsDocument {
    param([Parameter(Mandatory)][int]$FamilyId, [AllowEmptyCollection()][AllowNull()][object[]]$OpenQuestions)
    $items = @(Get-PoQuestionItems -FamilyId $FamilyId -OpenQuestions $OpenQuestions)
    if ($items.Count -eq 0) { return $null }
    $root = @($OpenQuestions | Where-Object { [int]$_.ItemId -eq $FamilyId }) + $items | Select-Object -First 1

    $lines = New-Object System.Collections.Generic.List[string]
    # "<name>" would vanish as an HTML tag.
    $asText = { param([string]$Text) [regex]::Replace($Text, '<(?=[A-Za-z/!?])', '\<') }
    $addHeading = {
        param([string]$Prefix, $Item)
        $title = if ($Item.Title) { ' "{0}"' -f (& $asText (Remove-PoLinks -Text $Item.Title)) } else { '' }
        $lines.Add($Prefix + (Get-PoItemLabel $Item) + $title)
        $lines.Add('')
        if ($Item.Url) { $lines.Add("[Abrir en Azure DevOps]($($Item.Url))"); $lines.Add('') }
    }
    & $addHeading '# Preguntas para el PO: ' $root
    $lines.Add("Estos son los puntos abiertos que conviene definir antes de desarrollar. No se modific$([char]0xF3) nada en Azure DevOps.")
    $lines.Add('')
    foreach ($it in $items) {
        & $addHeading '## ' $it
        # Bold numbers, not a Markdown list: renderers renumber lists and questions cite each other.
        foreach ($q in $it.Questions) { $lines.Add("**$($q.Number).** $(& $asText $q.Text)"); $lines.Add('') }
    }
    return (($lines -join "`n").TrimEnd() + "`n")
}

function Save-PoQuestionsDocument {
    # Returns the path written, or $null when the family has no questions.
    param(
        [Parameter(Mandatory)][int]$FamilyId,
        [AllowEmptyCollection()][AllowNull()][object[]]$OpenQuestions,
        [Parameter(Mandatory)][string]$Path
    )
    $doc = New-PoQuestionsDocument -FamilyId $FamilyId -OpenQuestions $OpenQuestions
    if (-not $doc) { return $null }
    [System.IO.File]::WriteAllText($Path, $doc, (New-Object System.Text.UTF8Encoding($false)))
    return $Path
}
