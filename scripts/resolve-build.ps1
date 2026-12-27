param([string]$Repository = 'Mingcai-ui/arke-custom-cover')
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$hash = (Get-FileHash "$PSScriptRoot/../patches/custom-cover.patch").Hash.ToLowerInvariant()
$releases = @(gh api "repos/$Repository/releases?per_page=100" | ConvertFrom-Json | ForEach-Object { $_ } | Where-Object {
    !$_.draft -and $_.tag_name -cmatch '^cover-[a-f0-9]{40}-[a-f0-9]{64}$' -and
    'arke.exe' -in $_.assets.name -and 'SHA256SUMS.txt' -in $_.assets.name
})
$last = if ($releases.Count) { $releases[0].tag_name.Substring(6) } else { '' }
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
