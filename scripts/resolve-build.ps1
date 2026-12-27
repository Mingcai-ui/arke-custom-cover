param([string]$Repository = 'Mingcai-ui/arke-custom-cover')
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$hash = (Get-FileHash "$PSScriptRoot/../patches/custom-cover.patch").Hash.ToLowerInvariant()
$releases = @(gh api "repos/$Repository/releases?per_page=100" | ConvertFrom-Json | ForEach-Object { $_ })
$last = ''
foreach ($release in $releases) {
    if ($release.draft -or 'arke.exe' -notin $release.assets.name -or 'SHA256SUMS.txt' -notin $release.assets.name) { continue }
    if ($release.tag_name -cmatch '^cover-([a-f0-9]{40}-[a-f0-9]{64})$' -or
        $release.body -cmatch '(?m)^Build-Key: ([a-f0-9]{40}-[a-f0-9]{64})\s*$') {
        $last = $Matches[1]
        break
    }
}
function Get-UpstreamDecision([string]$Previous, [string]$PatchHash) {
    pwsh -NoProfile -File "$PSScriptRoot/check-upstream.ps1" -LastSuccessKey $Previous -PatchSha256 $PatchHash | ConvertFrom-Json
}
$r = Get-UpstreamDecision $last $hash
if ($r.sha -cnotmatch '^[a-f0-9]{40}$' -or $r.key -cne "$($r.sha)-$hash" -or
    $r.shouldBuild -isnot [bool] -or $r.shouldBuild -ne ($r.key -ne $last)) { throw 'Invalid version result' }
Write-Host "Upstream $($r.tag) at $($r.sha)"
"sha=$($r.sha)"
"key=$($r.key)"
"build=$($r.shouldBuild.ToString().ToLowerInvariant())"

if ($r.tag -cnotmatch '^v?([0-9]+\.[0-9]+\.[0-9]+)$') { throw 'Unsupported stable tag format' }
$base = $Matches[1]
$serial = 1
foreach ($release in $releases) {
    if ($release.tag_name -cmatch ('^v' + [regex]::Escape($base) + '-cover\.([0-9]+)$')) {
        $serial = [Math]::Max($serial, [int]$Matches[1] + 1)
    }
}
"version=$base-cover.$serial"
