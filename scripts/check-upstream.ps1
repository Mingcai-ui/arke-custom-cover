#Requires -Version 7.0
<#
.SYNOPSIS
    Read-only upstream gate for the Arke custom-video-cover auto build.

.DESCRIPTION
    Queries the latest official (non-draft, non-prerelease) release of the fixed
    upstream repository Koimsurai/Arke through the GitHub REST API, resolves the
    release tag to its full commit SHA (peeling annotated tag objects), and
    writes exactly one compact JSON line to stdout:

        {"tag":"...","sha":"...","key":"...","shouldBuild":true}

    Diagnostics go to stderr. Exit code 0 means a decision was printed; every
    failure exits non-zero and prints no decision on stdout.

    Skip rule: shouldBuild is false only when -LastSuccessKey is exactly equal
    to this run's key (<lowercase full sha>-<lowercase patch sha256>). With no
    -LastSuccessKey at all (first build) shouldBuild is true. -PatchSha256 is
    required for a normal build: when it is missing or malformed the script
    fails closed instead of claiming the run can be skipped.

    This script is read-only: it only issues GET requests, never writes to
    GitHub, never persists a success record, and never builds, publishes or
    pushes anything. It never falls back to main.

.PARAMETER LastSuccessKey
    The key recorded after the last successful build, "<lowercase sha>-<patch sha256>".

.PARAMETER PatchSha256
    SHA-256 of the local patch for this build (64 hex characters).

.PARAMETER ApiBaseUri
    Test seam. Production default: https://api.github.com.

.PARAMETER MaxAttempts
    Maximum attempts per GitHub API request (bounded retry).

.PARAMETER RetryDelayMilliseconds
    Base delay for exponential backoff between retries, in milliseconds.
#>
[CmdletBinding()]
param(
    [string]$LastSuccessKey = '',
    [string]$PatchSha256 = '',
    [string]$ApiBaseUri = 'https://api.github.com',
    [ValidateRange(1, 10)]
    [int]$MaxAttempts = 4,
    [ValidateRange(0, 30000)]
    [int]$RetryDelayMilliseconds = 500
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$script:Repository = 'Koimsurai/Arke'
$script:ApiVersion = '2022-11-28'
$script:UserAgent = 'arke-cover-build-check-upstream/1.0'
$script:GitHubToken = $null

function Write-Diagnostic {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Message = '')

    $text = $Message
    if (-not [string]::IsNullOrEmpty($script:GitHubToken)) {
        $text = $text.Replace($script:GitHubToken, '***')
    }
    $text = $text -replace '[\r\n]+', ' '
    [Console]::Error.WriteLine('check-upstream: ' + $text)
}

function Get-ResponseHeaderValue {
    param(
        [Parameter(Mandatory)] $Response,
        [Parameter(Mandatory)][string]$Name
    )

    if ($null -eq $Response.Headers) { return $null }
    $value = $null
    try { $value = $Response.Headers[$Name] } catch { $value = $null }
    if ($null -eq $value) { return $null }
    if ($value -is [string]) { return $value }
    $first = @($value) | Select-Object -First 1
    if ($null -eq $first) { return $null }
    return [string]$first
}

function Get-RetryDelayMilliseconds {
    param(
        [Parameter(Mandatory)][int]$Attempt,
        [AllowNull()][string]$RetryAfter = $null
    )

    $delay = [double]$script:RetryDelayMilliseconds * [Math]::Pow(2, [Math]::Min($Attempt - 1, 5))
    if (-not [string]::IsNullOrWhiteSpace($RetryAfter)) {
        $raw = $RetryAfter.Trim()
        if ($raw -match '^\d+$') {
            $fromServer = [double]$raw * 1000
            if ($fromServer -gt $delay) { $delay = $fromServer }
        }
    }
    if ($delay -gt 30000) { $delay = 30000 }
    if ($delay -lt 0) { $delay = 0 }
    return [int][Math]::Ceiling($delay)
}

function Invoke-GitHubGet {
    param([Parameter(Mandatory)][string]$Uri)

    $headers = @{
        'Accept'               = 'application/vnd.github+json'
        'X-GitHub-Api-Version' = $script:ApiVersion
        'User-Agent'           = $script:UserAgent
    }
    if (-not [string]::IsNullOrEmpty($script:GitHubToken)) {
        $headers['Authorization'] = 'Bearer ' + $script:GitHubToken
    }

    for ($attempt = 1; $attempt -le $script:MaxAttempts; $attempt++) {
        $response = $null
        try {
            $response = Invoke-WebRequest -Uri $Uri -Method Get -Headers $headers -TimeoutSec 30 `
                -MaximumRedirection 0 -SkipHttpErrorCheck -ErrorAction Stop
        }
        catch {
            $errText = $_.Exception.Message
            if ($attempt -lt $script:MaxAttempts) {
                Write-Diagnostic "GitHub API request failed (attempt $attempt/$($script:MaxAttempts)): $errText; retrying."
                Start-Sleep -Milliseconds (Get-RetryDelayMilliseconds -Attempt $attempt)
                continue
            }
            throw "GitHub API request failed after $($script:MaxAttempts) attempt(s): $errText"
        }

        $status = [int]$response.StatusCode
        if ($status -eq 200) { return [string]$response.Content }

        $retryAfter = Get-ResponseHeaderValue -Response $response -Name 'Retry-After'
        $remaining = Get-ResponseHeaderValue -Response $response -Name 'x-ratelimit-remaining'
        $rateLimited = ($status -eq 429) -or ($status -eq 403 -and ($remaining -eq '0' -or $null -ne $retryAfter))
        $transient = $rateLimited -or ($status -ge 500 -and $status -le 599)

        if (-not $transient) {
            throw "GitHub API returned HTTP $status."
        }
        if ($attempt -lt $script:MaxAttempts) {
            $kind = if ($rateLimited) { 'rate limit' } else { 'server error' }
            Write-Diagnostic "GitHub API returned HTTP $status ($kind) (attempt $attempt/$($script:MaxAttempts)); retrying."
            Start-Sleep -Milliseconds (Get-RetryDelayMilliseconds -Attempt $attempt -RetryAfter $retryAfter)
            continue
        }
        throw "GitHub API returned HTTP $status after $($script:MaxAttempts) attempt(s) (rate limit or server error)."
    }
}

function Read-JsonDocument {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Content,
        [Parameter(Mandatory)][string]$Context
    )

    $document = $null
    try {
        $document = ConvertFrom-Json -InputObject $Content -AsHashtable -Depth 64 -NoEnumerate -ErrorAction Stop
    }
    catch {
        throw "Malformed GitHub response ($Context): invalid JSON: $($_.Exception.Message)"
    }
    if ($null -eq $document) {
        throw "Malformed GitHub response ($Context): empty body."
    }
    return ,$document
}

function Get-RequiredField {
    param(
        [Parameter(Mandatory)] $Object,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Context
    )

    if ($Object -isnot [System.Collections.IDictionary]) {
        throw "Malformed GitHub response ($Context): expected a JSON object."
    }
    if (-not $Object.Contains($Name)) {
        throw "Malformed GitHub response ($Context): missing field '$Name'."
    }
    $value = $Object[$Name]
    if ($null -eq $value) {
        throw "Malformed GitHub response ($Context): field '$Name' is null."
    }
    return $value
}

function Test-FullCommitSha {
    param([Parameter(Mandatory)][string]$Value)
    return ($Value -match '^[0-9a-fA-F]{40}([0-9a-fA-F]{24})?$')
}

function Get-LatestOfficialReleaseTag {
    param([Parameter(Mandatory)][string]$ReleasesUri)

    $content = Invoke-GitHubGet -Uri $ReleasesUri
    $releases = Read-JsonDocument -Content $content -Context 'releases list'

    if ($releases -isnot [System.Collections.IList]) {
        throw 'Malformed GitHub response (releases list): expected a JSON array.'
    }

    # GitHub returns the list newest-first (created_at descending). The first
    # entry that is neither draft nor prerelease is the latest official release.
    foreach ($release in $releases) {
        $draft = Get-RequiredField -Object $release -Name 'draft' -Context 'releases list'
        $prerelease = Get-RequiredField -Object $release -Name 'prerelease' -Context 'releases list'
        if ($draft -isnot [bool] -or $prerelease -isnot [bool]) {
            throw "Malformed GitHub response (releases list): 'draft' and 'prerelease' must be booleans."
        }
        if ($draft -or $prerelease) { continue }

        $tag = Get-RequiredField -Object $release -Name 'tag_name' -Context 'releases list'
        if ($tag -isnot [string] -or [string]::IsNullOrWhiteSpace($tag)) {
            throw "Malformed GitHub response (releases list): 'tag_name' is missing or empty."
        }
        return $tag
    }

    throw 'No official release found: there is no non-draft, non-prerelease release.'
}

function Resolve-TagToCommitSha {
    param([Parameter(Mandatory)][string]$Tag)

    $escapedTag = [Uri]::EscapeDataString($Tag)
    $uri = "$($script:ApiBaseUri)/repos/$($script:Repository)/git/ref/tags/$escapedTag"
    $content = Invoke-GitHubGet -Uri $uri
    $current = Read-JsonDocument -Content $content -Context "tag ref '$Tag'"

    for ($depth = 0; $depth -lt 8; $depth++) {
        $object = Get-RequiredField -Object $current -Name 'object' -Context "tag ref '$Tag'"
        $objectType = Get-RequiredField -Object $object -Name 'type' -Context "tag ref '$Tag' object"
        $objectSha = Get-RequiredField -Object $object -Name 'sha' -Context "tag ref '$Tag' object"
        if ($objectType -isnot [string] -or $objectSha -isnot [string]) {
            throw "Malformed GitHub response (tag ref '$Tag'): object.type/object.sha must be strings."
        }
        if (-not (Test-FullCommitSha -Value $objectSha)) {
            throw "Cannot parse a full commit SHA for tag '$Tag': '$objectSha' is not a full SHA."
        }
        $objectSha = $objectSha.ToLowerInvariant()

        if ($objectType -eq 'commit') { return $objectSha }
        if ($objectType -ne 'tag') {
            throw "Tag '$Tag' points to unsupported object type '$objectType'."
        }

        # Annotated tag: object.sha is the tag object, not the commit.
        $uri = "$($script:ApiBaseUri)/repos/$($script:Repository)/git/tags/$objectSha"
        $content = Invoke-GitHubGet -Uri $uri
        $current = Read-JsonDocument -Content $content -Context "tag object $objectSha"
    }

    throw "Cannot resolve tag '$Tag' to a commit: tag object chain is too deep."
}

try {
    if ([string]::IsNullOrWhiteSpace($PatchSha256)) {
        throw 'PatchSha256 is required for a normal build; refusing to evaluate a skip without a patch hash.'
    }
    $patch = $PatchSha256.Trim().ToLowerInvariant()
    if ($patch -notmatch '^[0-9a-f]{64}$') {
        throw 'PatchSha256 must be a 64-character hexadecimal SHA-256 value.'
    }

    $script:ApiBaseUri = ([string]$ApiBaseUri).Trim().TrimEnd('/')
    $base = $null
    if (-not [Uri]::TryCreate($script:ApiBaseUri, [UriKind]::Absolute, [ref]$base) -or $base.Scheme -notin @('http', 'https')) {
        throw "ApiBaseUri is not an absolute http(s) URI: '$ApiBaseUri'."
    }

    $token = $env:GH_TOKEN
    if ($null -ne $token) { $token = $token.Trim() }
    if (-not [string]::IsNullOrEmpty($token)) {
        if ($token -match '[\r\n]') { throw 'GH_TOKEN contains invalid characters.' }
        $script:GitHubToken = $token
    }

    $releasesUri = "$($script:ApiBaseUri)/repos/$($script:Repository)/releases?per_page=100"
    $tag = Get-LatestOfficialReleaseTag -ReleasesUri $releasesUri
    Write-Diagnostic "latest official release tag: $tag"

    $sha = Resolve-TagToCommitSha -Tag $tag
    Write-Diagnostic "resolved tag '$tag' to commit $sha"

    $key = "$sha-$patch"
    $shouldBuild = $true
    if (-not [string]::IsNullOrWhiteSpace($LastSuccessKey)) {
        if ([string]::Equals($LastSuccessKey.Trim(), $key, [System.StringComparison]::Ordinal)) {
            $shouldBuild = $false
            Write-Diagnostic 'no build needed: key matches LastSuccessKey'
        }
        else {
            Write-Diagnostic 'build needed: key differs from LastSuccessKey'
        }
    }
    else {
        Write-Diagnostic 'build needed: no LastSuccessKey (first build)'
    }

    $payload = [ordered]@{
        tag         = $tag
        sha         = $sha
        key         = $key
        shouldBuild = $shouldBuild
    }
    $json = $payload | ConvertTo-Json -Compress -Depth 3
    [Console]::Out.WriteLine($json)
    exit 0
}
catch {
    Write-Diagnostic $_.Exception.Message
    exit 1
}
