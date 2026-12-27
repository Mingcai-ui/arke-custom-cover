#requires -Version 5.1
$ErrorActionPreference = 'Stop'

$script:RepoRoot = Split-Path -Parent $PSScriptRoot
$script:ApplyScript = Join-Path $script:RepoRoot 'scripts\apply-cover.ps1'
$script:PatchPath = Join-Path $script:RepoRoot 'patches\custom-cover.patch'
$script:SourceRepo = if ([string]::IsNullOrWhiteSpace($env:ARKE_SOURCE_REPO)) {
    (Join-Path $HOME 'arke-src\Arke-main')
} else {
    $env:ARKE_SOURCE_REPO
}
$script:BaselineCommit = '27d0d362d1ba4395716fec5a33491c52f0c6a433'
$script:FeatureCommit = 'eab7c646df0ce4eee83a654ddbd2edd2e8918883'
$script:ExpectedBaselineTree = '5ae0fb46694c29ce185c77db133a086eef1d6179'
$script:ExpectedFeatureTree = 'bd906197d775b7113a45b272561d004a0ccc7921'
$script:ExpectedPatchSha256 = '8CFF291044ECBBC587A6CA60D39793A8C239F20CE08010114F18225736FB4C20'
$script:HostExe = (Get-Process -Id $PID).Path
$script:TempRoot = $null
$script:BoundaryFile = 'crates/app/src/properties.rs'
$script:BoundaryLine = '        subscriptions.extend(crate::redraw::follow(crate::redraw::Stores::SETTINGS, cx));'

function Assert-Equal {
    param($Actual, $Expected, [string]$Message = '')
    if ($Actual -ne $Expected) {
        throw "Expected [$Expected] but got [$Actual]. $Message"
    }
}

function Assert-True {
    param([bool]$Condition, [string]$Message = '')
    if (-not $Condition) {
        throw "Assertion failed. $Message"
    }
}

function Assert-Match {
    param([string]$Text, [string]$Pattern, [string]$Message = '')
    if ($Text -notmatch $Pattern) {
        throw "Expected text to match [$Pattern]. $Message`nActual output:`n$Text"
    }
}

function Invoke-GitRaw {
    param(
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [switch]$AllowFailure
    )
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $raw = & git @Arguments 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }
    $lines = @($raw | ForEach-Object { $_.ToString() })
    $result = [pscustomobject]@{
        ExitCode = $code
        Output   = ($lines -join "`n")
        Lines    = $lines
    }
    if (-not $AllowFailure -and $code -ne 0) {
        throw "git $($Arguments -join ' ') failed with exit code $code`n$($result.Output)"
    }
    return $result
}

function Invoke-Git {
    param(
        [Parameter(Mandatory = $true)][string]$Repository,
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [switch]$AllowFailure
    )
    return Invoke-GitRaw -Arguments (@('-C', $Repository) + $Arguments) -AllowFailure:$AllowFailure
}

function Invoke-ApplyScript {
    param(
        [Parameter(Mandatory = $true)][string]$Repository,
        [Parameter(Mandatory = $true)][string]$Patch
    )
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $raw = & $script:HostExe -NoLogo -NoProfile -NonInteractive -File $script:ApplyScript -SourceDir $Repository -PatchPath $Patch 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }
    return [pscustomobject]@{
        ExitCode = $code
        Output   = (@($raw | ForEach-Object { $_.ToString() }) -join "`n")
    }
}

function New-TestClone {
    param([Parameter(Mandatory = $true)][string]$Name)
    $target = Join-Path $script:TempRoot $Name
    [void](Invoke-GitRaw -Arguments @('clone', '--no-hardlinks', '--no-checkout', $script:SourceRepo, $target))
    [void](Invoke-Git -Repository $target -Arguments @('checkout', '--detach', $script:BaselineCommit))
    return $target
}

Describe 'custom cover patch automation' {
    BeforeAll {
        if (-not (Test-Path -LiteralPath $script:ApplyScript -PathType Leaf)) {
            throw "Apply script not found: $($script:ApplyScript)"
        }
        if (-not (Test-Path -LiteralPath $script:PatchPath -PathType Leaf)) {
            throw "Patch not found: $($script:PatchPath)"
        }
        if (-not (Test-Path -LiteralPath $script:SourceRepo -PathType Container)) {
            throw "Source repository not found: $($script:SourceRepo)"
        }
        $testBase = 'H:\ArkeBuild'
        New-Item -ItemType Directory -Force -Path $testBase | Out-Null
        $script:TempRoot = Join-Path $testBase ("cover-automation-test-" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Force -Path $script:TempRoot | Out-Null
    }

    AfterAll {
        if ($null -ne $script:TempRoot -and (Test-Path -LiteralPath $script:TempRoot)) {
            $full = [System.IO.Path]::GetFullPath($script:TempRoot)
            if (-not $full.StartsWith('H:\ArkeBuild\cover-automation-test-', [System.StringComparison]::OrdinalIgnoreCase)) {
                throw "Refusing to clean unexpected path: $full"
            }
            Remove-Item -LiteralPath $full -Recurse -Force
        }
    }

    It 'has the expected parent relation, tree hashes, and patch SHA256' {
        $parentLine = (Invoke-Git -Repository $script:SourceRepo -Arguments @('rev-list', '--parents', '-n', '1', $script:FeatureCommit)).Output.Trim()
        $parts = @($parentLine -split '\s+')
        Assert-Equal $parts.Count 2 'Feature commit should have exactly one parent'
        Assert-Equal $parts[1] $script:BaselineCommit 'Feature commit parent mismatch'

        $baselineTree = (Invoke-Git -Repository $script:SourceRepo -Arguments @('rev-parse', "${script:BaselineCommit}^{tree}")).Output.Trim()
        $featureTree = (Invoke-Git -Repository $script:SourceRepo -Arguments @('rev-parse', "${script:FeatureCommit}^{tree}")).Output.Trim()
        Assert-Equal $baselineTree $script:ExpectedBaselineTree
        Assert-Equal $featureTree $script:ExpectedFeatureTree

        $actualHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $script:PatchPath).Hash.ToUpperInvariant()
        Assert-Equal $actualHash $script:ExpectedPatchSha256
    }

    It 'applies the patch to a clean baseline clone and matches the feature tree hash' {
        $clone = New-TestClone -Name 'baseline-apply'
        $beforeTree = (Invoke-Git -Repository $clone -Arguments @('write-tree')).Output.Trim()
        Assert-Equal $beforeTree $script:ExpectedBaselineTree 'Clone should start at the baseline tree'

        $result = Invoke-ApplyScript -Repository $clone -Patch $script:PatchPath
        Assert-Equal $result.ExitCode 0 "Apply should succeed. Output:`n$($result.Output)"
        Assert-Match $result.Output 'Patch applied and staged \(42 file\(s\)\)'

        $afterTree = (Invoke-Git -Repository $clone -Arguments @('write-tree')).Output.Trim()
        Assert-Equal $afterTree '883dcd1ca36dd7f55cb7fc24fefbe976a81f090f' 'Applied index must match the pitch fix'
        Assert-Equal (Invoke-Git -Repository $clone -Arguments @('rev-parse', 'HEAD')).Output.Trim() $script:BaselineCommit 'Script must not create a commit'
        $unstaged = Invoke-Git -Repository $clone -Arguments @('diff', '--quiet', '--exit-code') -AllowFailure
        Assert-Equal $unstaged.ExitCode 0 'Worktree must match the staged index'

        $staged = @(Invoke-Git -Repository $clone -Arguments @('diff', '--cached', '--name-only') | ForEach-Object { $_.Lines } | Where-Object { $_ -ne '' })
        Assert-Equal $staged.Count 42 'Exactly 42 files should be staged'
        Assert-True (Test-Path -LiteralPath (Join-Path $clone 'crates/core/src/covers.rs') -PathType Leaf) 'New cover file should exist'
    }

    It 'rejects a dirty working tree, including untracked files, without writing' {
        $clone = New-TestClone -Name 'dirty-tree'
        $readme = Join-Path $clone 'README.md'
        Add-Content -LiteralPath $readme -Value "`nlocal dirty edit" -Encoding UTF8
        $untracked = Join-Path $clone 'untracked-local.txt'
        Set-Content -LiteralPath $untracked -Value 'local only' -Encoding UTF8

        $result = Invoke-ApplyScript -Repository $clone -Patch $script:PatchPath
        Assert-True ($result.ExitCode -ne 0) 'Dirty tree must fail with a non-zero exit code'
        Assert-Match $result.Output 'Working tree is not clean'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $clone 'crates/core/src/covers.rs'))) 'Patch target must not be created'
        Assert-Equal (Invoke-Git -Repository $clone -Arguments @('diff', '--cached', '--name-only')).Output.Trim() '' 'Nothing may be staged'
        $status = (Invoke-Git -Repository $clone -Arguments @('status', '--porcelain=v1', '--untracked-files=all')).Output
        Assert-Match $status '\?\? untracked-local\.txt' 'Untracked file should remain'
        Assert-Match $status ' M README\.md' 'Tracked modification should remain'
    }

    It 'fails on an upstream edit to the same line and leaves no partial writes' {
        $clone = New-TestClone -Name 'conflict-same-line'
        $targetPath = Join-Path $clone ($script:BoundaryFile -replace '/', '\')
        $original = [System.IO.File]::ReadAllText($targetPath)
        Assert-True ($original.Contains($script:BoundaryLine)) 'Fixture line should exist in baseline'
        $edited = $original.Replace($script:BoundaryLine, "$($script:BoundaryLine) // upstream edit")
        [System.IO.File]::WriteAllText($targetPath, $edited, [System.Text.UTF8Encoding]::new($false))

        [void](Invoke-Git -Repository $clone -Arguments @('-c', 'user.name=Cover Test', '-c', 'user.email=cover-test@example.invalid', '-c', 'commit.gpgsign=false', 'commit', '-am', 'simulate upstream change on same line'))
        $headBefore = (Invoke-Git -Repository $clone -Arguments @('rev-parse', 'HEAD')).Output.Trim()
        $treeBefore = (Invoke-Git -Repository $clone -Arguments @('write-tree')).Output.Trim()
        $hashBefore = (Get-FileHash -Algorithm SHA256 -LiteralPath $targetPath).Hash
        Assert-Equal (Invoke-Git -Repository $clone -Arguments @('status', '--porcelain=v1', '--untracked-files=all')).Output.Trim() '' 'Conflict fixture must start clean'

        $result = Invoke-ApplyScript -Repository $clone -Patch $script:PatchPath
        Assert-True ($result.ExitCode -ne 0) 'Conflict must fail with a non-zero exit code'
        Assert-Match $result.Output 'git apply --check failed; no files were modified'
        Assert-Match $result.Output ([regex]::Escape($script:BoundaryFile)) 'Output must name the conflicting file'
        Assert-Match $result.Output 'patch failed|patch does not apply' 'Output must include the failure reason'

        Assert-Equal (Invoke-Git -Repository $clone -Arguments @('rev-parse', 'HEAD')).Output.Trim() $headBefore
        Assert-Equal (Invoke-Git -Repository $clone -Arguments @('write-tree')).Output.Trim() $treeBefore 'Index tree must be unchanged'
        Assert-Equal (Get-FileHash -Algorithm SHA256 -LiteralPath $targetPath).Hash $hashBefore 'Working file must be unchanged'
        Assert-Equal (Invoke-Git -Repository $clone -Arguments @('status', '--porcelain=v1', '--untracked-files=all')).Output.Trim() '' 'No files may be partially written or staged'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $clone 'crates/core/src/covers.rs'))) 'New files must not be added'
        Assert-True ([System.IO.File]::ReadAllText($targetPath).Contains('// upstream edit')) 'Upstream edit must remain'
    }

    It 'rejects a missing patch path before touching the repository' {
        $clone = New-TestClone -Name 'missing-patch'
        $headBefore = (Invoke-Git -Repository $clone -Arguments @('rev-parse', 'HEAD')).Output.Trim()
        $missing = Join-Path $script:TempRoot 'does-not-exist.patch'
        $result = Invoke-ApplyScript -Repository $clone -Patch $missing
        Assert-True ($result.ExitCode -ne 0) 'Missing patch must fail with a non-zero exit code'
        Assert-Match $result.Output 'Patch file does not exist'
        Assert-Equal (Invoke-Git -Repository $clone -Arguments @('rev-parse', 'HEAD')).Output.Trim() $headBefore
        Assert-Equal (Invoke-Git -Repository $clone -Arguments @('status', '--porcelain=v1', '--untracked-files=all')).Output.Trim() '' 'Repository must stay clean'
    }
}
