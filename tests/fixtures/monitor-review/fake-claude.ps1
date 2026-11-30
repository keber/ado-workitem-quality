<#
  Fake claude CLI for tests/monitor/family-review.Tests.ps1. Never calls the real claude.
  Driven by environment variables set by the test:
    FAKE_CLAUDE_MODE     success | fail | novalidation | badverdict | sleep
    FAKE_CLAUDE_RECORD   path of a JSON file where args, cwd, stdin, PID and env var NAMES are recorded
    FAKE_CLAUDE_FIXTURE  folder whose files are copied into the family folder (success mode)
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
}
$json = $record | ConvertTo-Json -Depth 5
[System.IO.File]::WriteAllText($env:FAKE_CLAUDE_RECORD, $json, (New-Object System.Text.UTF8Encoding($false)))

$folder = Join-Path (Join-Path (Join-Path (Get-Location).Path 'reviews') $env:FAKE_CLAUDE_PROJECT) $env:FAKE_CLAUDE_FAMILY

switch ($env:FAKE_CLAUDE_MODE) {
    'success' {
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
        Copy-Item -Path (Join-Path $env:FAKE_CLAUDE_FIXTURE '*') -Destination $folder -Force
        Write-Output '{"type":"result","subtype":"success","is_error":false,"result":"ok"}'
        exit 0
    }
    'badverdict' {
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $folder 'validation.md'), "# Validacion`nSin veredicto`n")
        exit 0
    }
    'novalidation' {
        Write-Output '{"type":"result","subtype":"success","is_error":true,"result":"blocking error: item not found"}'
        exit 0
    }
    'fail' {
        [Console]::Error.WriteLine('fake failure')
        exit 3
    }
    'sleep' {
        Start-Sleep -Seconds 60
        exit 0
    }
    default { exit 9 }
}
