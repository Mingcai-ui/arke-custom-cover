param([Parameter(Mandatory)][string]$SourceDir, [Parameter(Mandatory)][string]$Key)
$ErrorActionPreference='Stop'
$PSNativeCommandUseErrorActionPreference=$true
$patch=(Resolve-Path "$PSScriptRoot/../patches/custom-cover.patch").Path
$sha=git -C $SourceDir rev-parse HEAD
$hash=(Get-FileHash $patch).Hash.ToLowerInvariant()
if ($Key -cne "$sha-$hash" -or (git -C $SourceDir status --porcelain)) { throw 'Wrong or dirty checkout' }
if (Test-Path "$PSScriptRoot/apply-cover.ps1") {
    pwsh -NoProfile -File "$PSScriptRoot/apply-cover.ps1" -SourceDir $SourceDir -PatchPath $patch
} else {
    git -C $SourceDir apply --check --index $patch
    git -C $SourceDir apply --index $patch
}
git -C $SourceDir diff --exit-code
$changed=git -C $SourceDir diff --cached --name-only
foreach ($path in 'crates/app/src/covers.rs','crates/core/src/covers.rs','crates/core/tests/covers.rs') {
    if ($path -notin $changed) { throw "Incomplete patch: $path" }
}
git -C $SourceDir diff --cached --stat
