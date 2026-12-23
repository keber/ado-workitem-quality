<#
  Pester 5 tests for src/monitor/lib/access-alert.ps1 (ADO sign-in alert). Offline: the sender is
  injected. The wiring of the poller is covered in poller-config.Tests.ps1. Pure ASCII.
#>

BeforeAll {
    Set-StrictMode -Version Latest
    $script:Repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
    . (Join-Path $script:Repo 'src\monitor\lib\detection.ps1')
    . (Join-Path $script:Repo 'src\monitor\lib\access-alert.ps1')
    $script:Url = 'https://dev.azure.com/contoso/p/_apis/wit/wiql?api-version=7.1'
}

Describe 'Test-MonitorAccessFailure' {
    It 'is true for <Name>' -ForEach @(
        @{ Name = '401'; Message = "401 Unauthorized - https://x.invalid`nCheck ADO_PAT" }
        @{ Name = '403'; Message = "403 Forbidden - https://x.invalid`nADO service error: VS403463: policy" }
        @{ Name = 'login page'; Message = 'Server returned HTML. Check ADO_PAT and the URL: https://x.invalid' }
        @{ Name = 'login page after retries'; Message = 'Failed after 3 attempts. Last error: Server returned HTML. Check ADO_PAT and the URL: https://x.invalid' }
    ) { Test-MonitorAccessFailure -Message $Message | Should -BeTrue }

    It 'is true for the message of a session that could not start' {
        Test-MonitorAccessFailure -Message (Get-MonitorSessionErrorMessage) | Should -BeTrue
    }

    It 'is false for <Name>' -ForEach @(
        @{ Name = 'DNS'; Message = "Failed after 3 attempts. Last error: The remote name could not be resolved: 'dev.azure.com'" }
        @{ Name = 'timeout'; Message = 'Failed after 3 attempts. Last error: The operation has timed out' }
        @{ Name = '400'; Message = "400 Bad Request - https://x.invalid`n401 Unauthorized - inside the body" }
        @{ Name = '404'; Message = '404 Not Found - resource not found: https://x.invalid' }
        @{ Name = 'rate limit'; Message = 'Failed after 3 attempts. Last error: (429) Too Many Requests' }
        @{ Name = '500'; Message = 'Failed after 3 attempts. Last error: (500) Internal Server Error' }
        @{ Name = 'Teams webhook'; Message = 'Send-FamilyCard: POST to the Teams webhook failed: 401 Unauthorized - x' }
        @{ Name = 'config'; Message = 'ADO_ORG or ADO_PROJECT is not set.' }
        @{ Name = 'empty'; Message = '' }
    ) { Test-MonitorAccessFailure -Message $Message | Should -BeFalse }
}

Describe 'Get-MonitorAccessFailureReason' {
    It 'gives the status and the service code, never the URL or the message' {
        Get-MonitorAccessFailureReason -Message "403 Forbidden - https://dev.azure.com/VS99999/x`nADO service error: VS403463: The policy failed" | Should -BeExactly 'HTTP 403 (VS403463)'
        Get-MonitorAccessFailureReason -Message "401 Unauthorized - $Url`nADO service error: TF400813: user" | Should -BeExactly 'HTTP 401 (TF400813)'
    }
    It 'gives only the status without a service code, even if the URL looks like one' {
        Get-MonitorAccessFailureReason -Message "403 Forbidden - https://dev.azure.com/VS99999/x`nhint" | Should -BeExactly 'HTTP 403'
    }
    It 'describes the login page and the missing session without details' {
        foreach ($m in "Failed after 3 attempts. Last error: Server returned HTML. Check: $Url", (Get-MonitorSessionErrorMessage)) {
            $r = Get-MonitorAccessFailureReason -Message $m
            $r | Should -Not -BeNullOrEmpty
            $r | Should -Not -Match 'http|dev\.azure'
        }
    }
}

Describe 'Register-MonitorAccessFailure' {
    BeforeEach {
        $script:Dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:Sent = New-Object System.Collections.Generic.List[object]
        $script:T0 = [datetime]::new(2026, 12, 10, 12, 0, 0, [System.DateTimeKind]::Utc)
        $script:Ok = { param($Info) $script:Sent.Add($Info) }
        function Step([double]$Hours, $Send = $script:Ok) { Register-MonitorAccessFailure -StateDir $Dir -Now $T0.AddHours($Hours) -Send $Send }
        function Get-Saved { [System.IO.File]::ReadAllText((Join-Path $Dir 'access-alert.json')) | ConvertFrom-Json }
    }

    It 'is silent on the first failure, alerts on the second, then at most every 24 h' {
        Step 0; $Sent.Count | Should -Be 0
        Step 0.5; $Sent.Count | Should -Be 1
        $Sent[0].Failures | Should -Be 2
        $Sent[0].Since | Should -Be $T0
        Step 1; Step 24.4; $Sent.Count | Should -Be 1
        Step 24.5; $Sent.Count | Should -Be 2
        $Sent[1].Failures | Should -Be 5
        $Sent[1].Since | Should -Be $T0
    }

    It 'keeps the count but not the alert time when the send fails, and retries on the next failure' {
        Step 0
        { Step 0.5 { throw 'teams down' } } | Should -Throw '*teams down*'
        (Get-Saved).failures | Should -Be 2
        (Get-Saved).lastAlertAt | Should -BeNullOrEmpty
        Step 1
        $Sent.Count | Should -Be 1
        $Sent[0].Failures | Should -Be 3
    }

    It 'starts from zero with a <Name> file' -ForEach @(
        @{ Name = 'corrupt'; Text = '{"failures":' }, @{ Name = 'null'; Text = 'null' }, @{ Name = 'empty'; Text = '' }
        @{ Name = 'mistyped'; Text = '{"failures":"many","firstFailureAt":"never","lastAlertAt":null}' }
    ) {
        New-Item -ItemType Directory -Path $Dir | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $Dir 'access-alert.json'), $Text)
        Step 0
        $Sent.Count | Should -Be 0
        (Get-Saved).failures | Should -Be 1
    }

    It 'writes UTF-8 without BOM and leaves no temporary file' {
        Step 0; Step 0.5
        $b = [System.IO.File]::ReadAllBytes((Join-Path $Dir 'access-alert.json'))
        $b[0] | Should -Be ([byte][char]'{')
        @(Get-ChildItem $Dir).Count | Should -Be 1
    }

    It 'Clear-MonitorAccessFailure restarts the count, and does nothing without a file' {
        Clear-MonitorAccessFailure -StateDir $Dir
        Step 0
        Clear-MonitorAccessFailure -StateDir $Dir
        Test-Path (Join-Path $Dir 'access-alert.json') | Should -BeFalse
        Step 1
        $Sent.Count | Should -Be 0
    }
}
