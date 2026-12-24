<#
.SYNOPSIS
  Writes the open questions of a reviewed family as a document for the product owner.

.DESCRIPTION
  Reads every proposal-WI-<id>.md of the folder and writes the questions of "Preguntas abiertas",
  grouped by item, without source tags or finding IDs. The monitor does this by itself after each
  review; use this script after a manual review. Reads and writes local files only.

.USAGE
  powershell -NoProfile -ExecutionPolicy Bypass -File src/review/write-po-questions.ps1 -Folder <family folder> [-Out <file>]

.OUTPUTS
  Markdown (default <Folder>/po-questions.md). Exit code: 0 written or no questions, 2 usage error.

.NOTES
  Pure ASCII on purpose: Windows PowerShell 5.1 parses BOM-less .ps1 files as Windows-1252.
#>

param(
    [Parameter(Mandatory)][string]$Folder,
    [string]$Out
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot '..\monitor\lib\family-review.ps1')

if (-not (Test-Path -LiteralPath $Folder -PathType Container)) {
    [Console]::Error.WriteLine("Folder not found: $Folder")
    exit 2
}
$Folder = (Resolve-Path -LiteralPath $Folder).Path
$entries = @((Get-FamilyReviewSummary -FolderPath $Folder).OpenQuestions)
if ($entries.Count -eq 0) {
    [Console]::Error.WriteLine("No proposal files (proposal-WI-<id>.md) in $Folder")
    exit 2
}
$Out = if ($Out) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Out) } else { Join-Path $Folder (Get-PoQuestionsFileName) }

# The folder is named after the family root; otherwise take the User Story, then the first item.
$leaf = Split-Path $Folder -Leaf
$root = @(@($entries | Where-Object { [string]$_.ItemId -eq $leaf }) + @($entries | Where-Object { $_.Type -eq 'User Story' }) + $entries)[0]
$path = Save-PoQuestionsDocument -FamilyId $root.ItemId -OpenQuestions $entries -Path $Out
if ($path) { Write-Host "(ok) Preguntas para el PO: $path" } else { Write-Host '(info) No hay preguntas abiertas: no se escribe ningun documento.' }
exit 0
