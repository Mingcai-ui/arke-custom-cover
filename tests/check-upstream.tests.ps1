#Requires -Version 7.0
<#
.SYNOPSIS
    Dependency-free mock-response test suite for scripts/check-upstream.ps1.

.DESCRIPTION
    Run from anywhere:

        pwsh -NoProfile -File tests/check-upstream.tests.ps1

    Every test starts a loopback HttpListener as a fake GitHub REST API, runs
    scripts/check-upstream.ps1 in a child PowerShell 7 process, and asserts on
    its exit code, its stdout (exactly one JSON line) and its stderr.
    No real network access is used. Exit code 0 = all passed.
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:CheckScript = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' 'scripts' 'check-upstream.ps1'))
$script:PwshExe = [Environment]::ProcessPath
if ([string]::IsNullOrEmpty($script:PwshExe)) {
    $script:PwshExe = (Get-Process -Id $PID).Path
}

$script:PassCount = 0
$script:FailCount = 0

function Test-Case {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Body
    )

    try {
        & $Body
        $script:PassCount++
        Write-Host "PASS  $Name"
    }
    catch {
        $script:FailCount++
        Write-Host "FAIL  $Name"
        Write-Host "      $($_.Exception.Message)"
    }
}

function Assert-True {
    param([Parameter(Mandatory)][bool]$Condition, [Parameter(Mandatory)][string]$Message)
    if (-not $Condition) { throw "Assertion failed: $Message" }
}

function Assert-Equal {
    param($Expected, $Actual, [Parameter(Mandatory)][string]$Message)
    if ($Expected -cne $Actual) {
        throw "Assertion failed: $Message (expected [$Expected], got [$Actual])"
    }
}

function ConvertTo-JsonText {
    param([Parameter(Mandatory)] $Value)
    return (ConvertTo-Json -InputObject $Value -Compress -Depth 20)
}

function New-ReleaseListBody {
    param([Parameter(Mandatory)][object[]]$Releases)
    return (ConvertTo-Json -InputObject $Releases -Compress -Depth 20)
}

function New-CommitRefBody {
    param([Parameter(Mandatory)][string]$Tag, [Parameter(Mandatory)][string]$Sha)
    return (ConvertTo-JsonText -Value @{ ref = "refs/tags/$Tag"; object = @{ sha = $Sha; type = 'commit' } })
}

function Start-MockGitHubServer {
    param([Parameter(Mandatory)][object[]]$Responses)

    $probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $probe.Start()
    $port = ([System.Net.IPEndPoint]$probe.LocalEndpoint).Port
    $probe.Stop()

    $listener = [System.Net.HttpListener]::new()
    $listener.Prefixes.Add("http://127.0.0.1:$port/")
    $listener.Start()

    $state = [hashtable]::Synchronized(@{
        Responses = $Responses
        Next      = 0
        Requests  = [System.Collections.ArrayList]::Synchronized([System.Collections.ArrayList]::new())
    })

    $job = Start-ThreadJob -ArgumentList $listener, $state -ScriptBlock {
        param($listener, $state)
        while ($listener.IsListening) {
            try { $context = $listener.GetContext() }
            catch { break }

            $request = $context.Request
            $entry = [pscustomobject]@{
                Method        = $request.HttpMethod
                Path          = $request.RawUrl
                Authorization = $request.Headers['Authorization']
            }
            [void]$state.Requests.Add($entry)

            $index = [int]$state.Next
            $state.Next = $index + 1
            if ($index -lt $state.Responses.Count) {
                $response = $state.Responses[$index]
                $status = [int]$response.Status
                $body = [string]$response.Body
            }
            else {
                $status = 500
                $body = '{"message":"mock response queue exhausted"}'
            }

            $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
            $context.Response.StatusCode = $status
            $context.Response.ContentType = 'application/json; charset=utf-8'
            $context.Response.ContentLength64 = $bytes.Length
            if ($response.ContainsKey('Headers')) {
                foreach ($key in $response.Headers.Keys) {
                    $context.Response.Headers[$key] = [string]$response.Headers[$key]
                }
            }
            $context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
            $context.Response.Close()
        }
    }

    return [pscustomobject]@{
        BaseUri  = "http://127.0.0.1:$port"
        Job      = $job
        Listener = $listener
        State    = $state
    }
}

function Stop-MockGitHubServer {
    param([Parameter(Mandatory)][pscustomobject]$Server)

    try { $Server.Listener.Stop(); $Server.Listener.Close() } catch { }
    try { Wait-Job -Job $Server.Job -Timeout 5 | Out-Null } catch { }
    try { Remove-Job -Job $Server.Job -Force -ErrorAction SilentlyContinue } catch { }
}

function Invoke-CheckUpstream {
    param(
        [Parameter(Mandatory)][string]$BaseUri,
        [Parameter()][string]$PatchSha256,
        [Parameter()][string]$LastSuccessKey,
        [int]$MaxAttempts = 3,
        [int]$RetryDelayMilliseconds = 2,
        [AllowEmptyString()][string]$GitHubToken = ''
    )

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $script:PwshExe
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.WorkingDirectory = [System.IO.Path]::GetDirectoryName($script:CheckScript)

    $argList = @(
        '-NoLogo', '-NoProfile', '-NonInteractive', '-File', $script:CheckScript,
        '-ApiBaseUri', $BaseUri,
        '-MaxAttempts', [string]$MaxAttempts,
        '-RetryDelayMilliseconds', [string]$RetryDelayMilliseconds
    )
    if ($PSBoundParameters.ContainsKey('PatchSha256')) { $argList += @('-PatchSha256', $PatchSha256) }
    if ($PSBoundParameters.ContainsKey('LastSuccessKey')) { $argList += @('-LastSuccessKey', $LastSuccessKey) }
    foreach ($a in $argList) { [void]$psi.ArgumentList.Add($a) }

    if ($PSBoundParameters.ContainsKey('GitHubToken')) { $psi.Environment['GH_TOKEN'] = $GitHubToken }
    else { [void]$psi.Environment.Remove('GH_TOKEN') }

    $process = [System.Diagnostics.Process]::Start($psi)
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit(30000)) {
        $process.Kill($true)
        throw 'check-upstream.ps1 did not exit within 30 seconds'
    }
    $stdout = $stdoutTask.GetAwaiter().GetResult()
    $stderr = $stderrTask.GetAwaiter().GetResult()
    return [pscustomobject]@{
        ExitCode = $process.ExitCode
        Stdout   = $stdout
        Stderr   = $stderr
    }
}

function Get-DecisionFromResult {
    param([Parameter(Mandatory)][pscustomobject]$Result)

    if ($Result.ExitCode -ne 0) {
        throw "expected exit 0, got $($Result.ExitCode); stderr: $($Result.Stderr.Trim())"
    }
    $lines = @($Result.Stdout -split "\r?\n" | Where-Object { $_.Length -gt 0 })
    if ($lines.Count -ne 1) {
        throw "stdout must contain exactly one line; got $($lines.Count): [$($Result.Stdout)]"
    }
    $decision = $null
    try { $decision = ConvertFrom-Json -InputObject $lines[0] -AsHashtable -ErrorAction Stop }
    catch { throw "stdout was not JSON: $($_.Exception.Message)" }

    foreach ($name in @('tag', 'sha', 'key', 'shouldBuild')) {
        if (-not $decision.Contains($name)) { throw "decision JSON is missing field '$name'" }
    }
    if ($decision.Keys.Count -ne 4) { throw "decision JSON has unexpected fields: $($decision.Keys -join ',')" }
    if ($decision['shouldBuild'] -isnot [bool]) { throw "decision JSON field 'shouldBuild' must be a boolean" }
    return $decision
}

function Assert-FailureResult {
    param(
        [Parameter(Mandatory)][pscustomobject]$Result,
        [string]$Pattern = ''
    )

    if ($Result.ExitCode -eq 0) { throw 'expected a non-zero exit code, got 0' }
    if ($Result.Stdout.Trim().Length -ne 0) { throw "expected empty stdout on failure, got: [$($Result.Stdout)]" }
    if ($Pattern -and $Result.Stderr -notmatch $Pattern) {
        throw "stderr did not match /$Pattern/: $($Result.Stderr.Trim())"
    }
}

$commitA = 'a' * 40
$commitB = 'b' * 40
$commitC = 'c' * 40
$tagObjectSha = 'd' * 40
$patchA = '1' * 64
$patchB = '2' * 64
$keyA = "$commitA-$patchA"

Test-Case '首次构建：无 LastSuccessKey 时 shouldBuild=true' {
    $server = Start-MockGitHubServer -Responses @(
        @{ Status = 200; Body = (New-ReleaseListBody @(@{ tag_name = 'v1.0.0'; draft = $false; prerelease = $false })) },
        @{ Status = 200; Body = (New-CommitRefBody 'v1.0.0' $commitA) }
    )
    try {
        $result = Invoke-CheckUpstream -BaseUri $server.BaseUri -PatchSha256 $patchA
        $decision = Get-DecisionFromResult -Result $result
        Assert-Equal 'v1.0.0' $decision['tag'] 'tag'
        Assert-Equal $commitA $decision['sha'] 'sha'
        Assert-Equal $keyA $decision['key'] 'key'
        Assert-True ($decision['shouldBuild'] -eq $true) 'shouldBuild must be true on a first build'
        Assert-True ($server.State.Requests.Count -ge 2) 'expected at least two API requests'
        Assert-True (@($server.State.Requests | Where-Object { $_.Method -ne 'GET' }).Count -eq 0) 'only GET requests are allowed'
    }
    finally { Stop-MockGitHubServer $server }
}

Test-Case '无更新：key 等于 LastSuccessKey 时 shouldBuild=false' {
    $server = Start-MockGitHubServer -Responses @(
        @{ Status = 200; Body = (New-ReleaseListBody @(@{ tag_name = 'v1.0.0'; draft = $false; prerelease = $false })) },
        @{ Status = 200; Body = (New-CommitRefBody 'v1.0.0' $commitA) }
    )
    try {
        $result = Invoke-CheckUpstream -BaseUri $server.BaseUri -PatchSha256 $patchA -LastSuccessKey $keyA
        $decision = Get-DecisionFromResult -Result $result
        Assert-Equal $keyA $decision['key'] 'key'
        Assert-True ($decision['shouldBuild'] -eq $false) 'shouldBuild must be false when key matches LastSuccessKey'
    }
    finally { Stop-MockGitHubServer $server }
}

Test-Case '补丁变化：同一上游、不同 PatchSha256 时 shouldBuild=true' {
    $server = Start-MockGitHubServer -Responses @(
        @{ Status = 200; Body = (New-ReleaseListBody @(@{ tag_name = 'v1.0.0'; draft = $false; prerelease = $false })) },
        @{ Status = 200; Body = (New-CommitRefBody 'v1.0.0' $commitA) }
    )
    try {
        $result = Invoke-CheckUpstream -BaseUri $server.BaseUri -PatchSha256 $patchB -LastSuccessKey $keyA
        $decision = Get-DecisionFromResult -Result $result
        Assert-Equal "$commitA-$patchB" $decision['key'] 'key must use the new patch hash'
        Assert-True ($decision['shouldBuild'] -eq $true) 'a patch change must trigger a build'
    }
    finally { Stop-MockGitHubServer $server }
}

Test-Case '新版发布：新 tag 新 sha 时 shouldBuild=true' {
    $server = Start-MockGitHubServer -Responses @(
        @{ Status = 200; Body = (New-ReleaseListBody @(@{ tag_name = 'v1.1.0'; draft = $false; prerelease = $false })) },
        @{ Status = 200; Body = (New-CommitRefBody 'v1.1.0' $commitB) }
    )
    try {
        $result = Invoke-CheckUpstream -BaseUri $server.BaseUri -PatchSha256 $patchA -LastSuccessKey $keyA
        $decision = Get-DecisionFromResult -Result $result
        Assert-Equal 'v1.1.0' $decision['tag'] 'tag must be the new release tag'
        Assert-Equal $commitB $decision['sha'] 'sha must be the new release commit'
        Assert-True ($decision['shouldBuild'] -eq $true) 'a new release must trigger a build'
    }
    finally { Stop-MockGitHubServer $server }
}

Test-Case '附注标签：逐层解引用到完整 commit SHA' {
    $tag = 'release/2026-12-27'
    $server = Start-MockGitHubServer -Responses @(
        @{ Status = 200; Body = (New-ReleaseListBody @(@{ tag_name = $tag; draft = $false; prerelease = $false })) },
        @{ Status = 200; Body = (ConvertTo-JsonText @{ ref = "refs/tags/$tag"; object = @{ sha = $tagObjectSha; type = 'tag' } }) },
        @{ Status = 200; Body = (ConvertTo-JsonText @{ sha = $tagObjectSha; tag = $tag; object = @{ sha = $commitC; type = 'commit' } }) }
    )
    try {
        $result = Invoke-CheckUpstream -BaseUri $server.BaseUri -PatchSha256 $patchA
        $decision = Get-DecisionFromResult -Result $result
        Assert-Equal $commitC $decision['sha'] 'sha must be the commit the tag object points to'
        Assert-Equal $tag $decision['tag'] 'tag must be the original tag name'
        Assert-Equal 3 $server.State.Next 'expected releases + tag ref + tag object requests'
        Assert-True ($server.State.Requests[1].Path -match 'git/ref/tags/') 'expected a git ref lookup'
        Assert-True ($server.State.Requests[2].Path -match "git/tags/$tagObjectSha") 'expected a tag object lookup'
    }
    finally { Stop-MockGitHubServer $server }
}

Test-Case '官方筛选：草稿与预发布被跳过，取第一条正式版' {
    $server = Start-MockGitHubServer -Responses @(
        @{ Status = 200; Body = (New-ReleaseListBody @(
            @{ tag_name = 'v9.9.9'; draft = $true; prerelease = $false },
            @{ tag_name = 'v9.9.8'; draft = $false; prerelease = $true },
            @{ tag_name = 'v1.2.3'; draft = $false; prerelease = $false }
        )) },
        @{ Status = 200; Body = (New-CommitRefBody 'v1.2.3' $commitA) }
    )
    try {
        $result = Invoke-CheckUpstream -BaseUri $server.BaseUri -PatchSha256 $patchA
        $decision = Get-DecisionFromResult -Result $result
        Assert-Equal 'v1.2.3' $decision['tag'] 'must pick the first non-draft, non-prerelease release'
        Assert-Equal $commitA $decision['sha'] 'sha must belong to the chosen official release'
    }
    finally { Stop-MockGitHubServer $server }
}

Test-Case '限流 429：重试有上限后非零退出' {
    $limited = @{ Status = 429; Body = '{"message":"API rate limit exceeded"}'; Headers = @{ 'Retry-After' = '0' } }
    $server = Start-MockGitHubServer -Responses @($limited, $limited, $limited)
    try {
        $result = Invoke-CheckUpstream -BaseUri $server.BaseUri -PatchSha256 $patchA -MaxAttempts 3 -RetryDelayMilliseconds 1
        Assert-FailureResult -Result $result -Pattern '429'
        Assert-Equal 3 $server.State.Next 'retry must stop at MaxAttempts (3)'
    }
    finally { Stop-MockGitHubServer $server }
}

Test-Case '限流 403（x-ratelimit-remaining: 0）：重试有上限后非零退出' {
    $limited = @{ Status = 403; Body = '{"message":"API rate limit exceeded"}'; Headers = @{ 'X-RateLimit-Remaining' = '0' } }
    $server = Start-MockGitHubServer -Responses @($limited, $limited)
    try {
        $result = Invoke-CheckUpstream -BaseUri $server.BaseUri -PatchSha256 $patchA -MaxAttempts 2 -RetryDelayMilliseconds 1
        Assert-FailureResult -Result $result -Pattern '403'
        Assert-Equal 2 $server.State.Next 'retry must stop at MaxAttempts (2)'
    }
    finally { Stop-MockGitHubServer $server }
}

Test-Case '异常响应：非法 JSON 非零退出' {
    $server = Start-MockGitHubServer -Responses @(@{ Status = 200; Body = 'not json at all' })
    try {
        $result = Invoke-CheckUpstream -BaseUri $server.BaseUri -PatchSha256 $patchA
        Assert-FailureResult -Result $result -Pattern 'JSON'
    }
    finally { Stop-MockGitHubServer $server }
}

Test-Case '异常响应：响应不是 JSON 数组非零退出' {
    $server = Start-MockGitHubServer -Responses @(@{ Status = 200; Body = '{"message":"Not Found"}' })
    try {
        $result = Invoke-CheckUpstream -BaseUri $server.BaseUri -PatchSha256 $patchA
        Assert-FailureResult -Result $result -Pattern 'array'
    }
    finally { Stop-MockGitHubServer $server }
}

Test-Case '异常响应：缺 tag_name 字段非零退出' {
    $server = Start-MockGitHubServer -Responses @(
        @{ Status = 200; Body = (New-ReleaseListBody @(@{ draft = $false; prerelease = $false })) }
    )
    try {
        $result = Invoke-CheckUpstream -BaseUri $server.BaseUri -PatchSha256 $patchA
        Assert-FailureResult -Result $result -Pattern 'tag_name'
    }
    finally { Stop-MockGitHubServer $server }
}

Test-Case '异常响应：缺 draft 字段非零退出' {
    $server = Start-MockGitHubServer -Responses @(
        @{ Status = 200; Body = (New-ReleaseListBody @(@{ tag_name = 'v1.0.0'; prerelease = $false })) }
    )
    try {
        $result = Invoke-CheckUpstream -BaseUri $server.BaseUri -PatchSha256 $patchA
        Assert-FailureResult -Result $result -Pattern 'draft'
    }
    finally { Stop-MockGitHubServer $server }
}

Test-Case '异常响应：无法解析完整 SHA 非零退出' {
    $server = Start-MockGitHubServer -Responses @(
        @{ Status = 200; Body = (New-ReleaseListBody @(@{ tag_name = 'v1.0.0'; draft = $false; prerelease = $false })) },
        @{ Status = 200; Body = (ConvertTo-JsonText @{ ref = 'refs/tags/v1.0.0'; object = @{ sha = 'abc123'; type = 'commit' } }) }
    )
    try {
        $result = Invoke-CheckUpstream -BaseUri $server.BaseUri -PatchSha256 $patchA
        Assert-FailureResult -Result $result -Pattern 'SHA'
    }
    finally { Stop-MockGitHubServer $server }
}

Test-Case '无正式版：全是草稿或预发布时非零退出' {
    $server = Start-MockGitHubServer -Responses @(
        @{ Status = 200; Body = (New-ReleaseListBody @(
            @{ tag_name = 'v9.9.9'; draft = $true; prerelease = $false },
            @{ tag_name = 'v9.9.8'; draft = $false; prerelease = $true }
        )) }
    )
    try {
        $result = Invoke-CheckUpstream -BaseUri $server.BaseUri -PatchSha256 $patchA
        Assert-FailureResult -Result $result -Pattern 'No official release'
    }
    finally { Stop-MockGitHubServer $server }
}

Test-Case '无正式版：空 releases 数组非零退出' {
    $server = Start-MockGitHubServer -Responses @(@{ Status = 200; Body = '[]' })
    try {
        $result = Invoke-CheckUpstream -BaseUri $server.BaseUri -PatchSha256 $patchA
        Assert-FailureResult -Result $result -Pattern 'No official release'
    }
    finally { Stop-MockGitHubServer $server }
}

Test-Case '缺少 PatchSha256：禁止判定为可跳过（非零退出）' {
    $result = Invoke-CheckUpstream -BaseUri 'http://127.0.0.1:9' -LastSuccessKey $keyA
    Assert-FailureResult -Result $result -Pattern 'PatchSha256'
}

Test-Case 'PatchSha256 格式非法：非零退出' {
    $result = Invoke-CheckUpstream -BaseUri 'http://127.0.0.1:9' -PatchSha256 'not-a-sha256'
    Assert-FailureResult -Result $result -Pattern 'PatchSha256'
}

Test-Case '网络错误：连接失败重试有上限后非零退出' {
    $probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $probe.Start()
    $port = ([System.Net.IPEndPoint]$probe.LocalEndpoint).Port
    $probe.Stop()
    $result = Invoke-CheckUpstream -BaseUri "http://127.0.0.1:$port" -PatchSha256 $patchA -MaxAttempts 2 -RetryDelayMilliseconds 1
    Assert-FailureResult -Result $result
}

Test-Case '瞬时 503 后重试成功并输出决策' {
    $server = Start-MockGitHubServer -Responses @(
        @{ Status = 503; Body = '{"message":"Service Unavailable"}' },
        @{ Status = 200; Body = (New-ReleaseListBody @(@{ tag_name = 'v1.0.0'; draft = $false; prerelease = $false })) },
        @{ Status = 200; Body = (New-CommitRefBody 'v1.0.0' $commitA) }
    )
    try {
        $result = Invoke-CheckUpstream -BaseUri $server.BaseUri -PatchSha256 $patchA -MaxAttempts 2 -RetryDelayMilliseconds 1
        $decision = Get-DecisionFromResult -Result $result
        Assert-Equal $commitA $decision['sha'] 'retry after 503 should still yield the decision'
        Assert-Equal 3 $server.State.Next 'expected one retried request plus the normal calls'
    }
    finally { Stop-MockGitHubServer $server }
}

Test-Case 'GH_TOKEN 作为 Bearer 头发送且 stdout/stderr 不泄露' {
    $secret = 'ghp_test_secret_value_1234567890'
    $server = Start-MockGitHubServer -Responses @(
        @{ Status = 200; Body = (New-ReleaseListBody @(@{ tag_name = 'v1.0.0'; draft = $false; prerelease = $false })) },
        @{ Status = 200; Body = (New-CommitRefBody 'v1.0.0' $commitA) }
    )
    try {
        $result = Invoke-CheckUpstream -BaseUri $server.BaseUri -PatchSha256 $patchA -GitHubToken $secret
        $decision = Get-DecisionFromResult -Result $result
        Assert-Equal 'Bearer ' $server.State.Requests[0].Authorization.Substring(0, 7) 'Authorization must be a Bearer header'
        Assert-Equal "Bearer $secret" $server.State.Requests[0].Authorization 'Authorization must carry GH_TOKEN'
        Assert-True ($result.Stdout -notmatch [regex]::Escape($secret)) 'stdout must not leak GH_TOKEN'
        Assert-True ($result.Stderr -notmatch [regex]::Escape($secret)) 'stderr must not leak GH_TOKEN'
        Assert-Equal $commitA $decision['sha'] 'decision should still be produced'
    }
    finally { Stop-MockGitHubServer $server }
}

Write-Host ''
Write-Host ("{0} passed, {1} failed, {2} total" -f $script:PassCount, $script:FailCount, ($script:PassCount + $script:FailCount))
if ($script:FailCount -gt 0) { exit 1 }
exit 0
