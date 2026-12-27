# Offline tests for the orchestration layer. No GitHub writes or Rust installation.
param([string]$PatchedCheckout)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$hash = (Get-FileHash "$root/patches/custom-cover.patch").Hash.ToLowerInvariant()
$sha = 'a' * 40
$key = "$sha-$hash"
function Test-Decision([string]$Response, [string]$Expected, [int]$Next = 1) {
    function gh {
        if ($args[1] -like 'repos/*/releases?per_page=*') { return $Response }
        if ($args[1] -eq 'repos/Koimsurai/Arke/releases/latest') { return 'v1' }
        if ($args[1] -eq 'repos/Koimsurai/Arke/commits/v1') { return $sha }
        throw "Unexpected request $args"
    }
    function pwsh {
        $previous = $args[[array]::IndexOf($args, '-LastSuccessKey')+1]
        $inputHash = $args[[array]::IndexOf($args, '-PatchSha256')+1]
        if ($inputHash -ne $hash) { throw 'Unexpected patch hash' }
        @{sha=$sha;tag='v0.15.1';key=$key;shouldBuild=($previous -ne $key)} | ConvertTo-Json -Compress
    }
    $results = & "$root/scripts/resolve-build.ps1"
    if ("version=0.15.1-cover.$Next" -notin $results) { throw "Bad revision $results" }
    if ("build=$Expected" -notin $results -or "key=$key" -notin $results) { throw "Bad decision $results" }
}
& {
    $release = @{draft=$false;tag_name="cover-$key";assets=@(@{name='arke.exe'},@{name='SHA256SUMS.txt'})}
    Test-Decision '[]' true
    Test-Decision (ConvertTo-Json -InputObject @($release) -Depth 5) false
    $release.tag_name = 'v0.15.1-cover.1'
    $release.body = "Build-Key: $key"
    Test-Decision (ConvertTo-Json -InputObject @($release) -Depth 5) false 2
    $release.draft = $true
    Test-Decision (ConvertTo-Json -InputObject @($release) -Depth 5) true 2
    $release.draft = $false
    $release.assets = @(@{name='arke.exe'})
    Test-Decision (ConvertTo-Json -InputObject @($release) -Depth 5) true 2
    $release.tag_name = 'v0.15.1-cover.9'
    Test-Decision (ConvertTo-Json -InputObject @($release) -Depth 5) true 10
    $release.tag_name = 'v0.15.0-cover.9'
    Test-Decision (ConvertTo-Json -InputObject @($release) -Depth 5) true 1
    Write-Host 'PASS legacy release, named release, drafts, incomplete assets, revision and upstream rollover'
}
if ($PatchedCheckout) {
    $head = git -C $PatchedCheckout rev-parse HEAD
    $before = git -C $PatchedCheckout write-tree
    if ((git -C $PatchedCheckout rev-parse 'HEAD^{tree}') -eq $before) { throw 'Expected previously patched checkout' }
    $caught = $false
    try { & "$root/scripts/prepare-source.ps1" -SourceDir $PatchedCheckout -Key "$head-$hash" }
    catch { if ($_ -notmatch 'Wrong or dirty checkout') { throw }; $caught = $true }
    if (!$caught -or $before -ne (git -C $PatchedCheckout write-tree)) { throw 'Reapplication guard failed' }
    Write-Host 'PASS duplicate application rejected without index changes'
}
