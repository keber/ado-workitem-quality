<#
  Fake claude CLI for tests/monitor/family-review.Tests.ps1. Never calls the real claude.
  Driven by environment variables set by the test:
    FAKE_CLAUDE_MODE     success | fail | novalidation | badverdict | sleep
    FAKE_CLAUDE_RECORD   path of a JSON file where args, cwd, stdin, PID, env var NAMES and the
                         --settings file (path, content, BOM flag) are recorded
    FAKE_CLAUDE_FIXTURE  folder whose files are copied into the family folder (success mode)
    FAKE_CLAUDE_COST     optional raw JSON value of total_cost_usd in the result (success, fail, novalidation)
    FAKE_CLAUDE_PROJECT  project name;  FAKE_CLAUDE_FAMILY  family id
  Pure ASCII.
#>
$ErrorActionPreference = 'Stop'
$stdin = [Console]::In.ReadToEnd()
$record = [ordered]@{
    args  = @($args)
    cwd   = (Get-Location).Path
    stdin = $stdin
    pid   = $PID
    # Names only, never values: the test checks that secrets are not inherited.
    envNames = @(Get-ChildItem Env: | ForEach-Object { $_.Name })
    # --settings file as seen during the run (the runner deletes it afterwards).
    settingsPath    = $null
    settingsExists  = $false
    settingsHasBom  = $false
    settingsContent = $null
}
$si = [array]::IndexOf(@($args), '--settings')
if ($si -ge 0 -and ($si + 1) -lt @($args).Count) {
    $sp = [string]@($args)[$si + 1]
    $record.settingsPath = $sp
    if (Test-Path -LiteralPath $sp -PathType Leaf) {
        $record.settingsExists = $true
        $bytes = [System.IO.File]::ReadAllBytes($sp)
        $record.settingsHasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
        $record.settingsContent = [System.Text.Encoding]::UTF8.GetString($bytes)
    }
}
$json = $record | ConvertTo-Json -Depth 5
[System.IO.File]::WriteAllText($env:FAKE_CLAUDE_RECORD, $json, (New-Object System.Text.UTF8Encoding($false)))

$folder = Join-Path (Join-Path (Join-Path (Get-Location).Path 'reviews') $env:FAKE_CLAUDE_PROJECT) $env:FAKE_CLAUDE_FAMILY

$cost = if ($env:FAKE_CLAUDE_COST) { ',"total_cost_usd":' + $env:FAKE_CLAUDE_COST } else { '' }

switch ($env:FAKE_CLAUDE_MODE) {
    'success' {
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
        Copy-Item -Path (Join-Path $env:FAKE_CLAUDE_FIXTURE '*') -Destination $folder -Force
        Write-Output ('{"type":"result","subtype":"success","is_error":false,"result":"ok"' + $cost + '}')
        exit 0
    }
    'badverdict' {
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $folder 'validation.md'), "# Validacion`nSin veredicto`n")
        exit 0
    }
    'novalidation' {
        Write-Output ('{"type":"result","subtype":"success","is_error":true,"result":"blocking error: item not found"' + $cost + '}')
        exit 0
    }
    'fail' {
        if ($cost) { Write-Output ('{"type":"result","subtype":"error_during_execution","is_error":true' + $cost + '}') }
        [Console]::Error.WriteLine('fake failure')
        exit 3
    }
    'sleep' {
        Start-Sleep -Seconds 60
        exit 0
    }
    default { exit 9 }
}
