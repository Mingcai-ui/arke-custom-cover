#requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$SourceDir,

    [Parameter(Mandatory = $true)]
    [string]$PatchPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-Failure {
    param([Parameter(Mandatory = $true)][string]$Message)
    [Console]::Error.WriteLine("ERROR: $Message")
}

function ConvertTo-ProcessArgument {
    param([Parameter(Mandatory = $true)][string]$Value)

    if ($Value -notmatch '[\s"]') {
        return $Value
    }

    $builder = [System.Text.StringBuilder]::new()
    [void]$builder.Append('"')
    $backslashes = 0
    foreach ($character in $Value.ToCharArray()) {
        if ($character -eq '\') {
            $backslashes++
            continue
        }
        if ($character -eq '"') {
            if ($backslashes -gt 0) {
                [void]$builder.Append('\' * ($backslashes * 2 + 1))
                $backslashes = 0
            }
            [void]$builder.Append('"')
            continue
        }
        if ($backslashes -gt 0) {
            [void]$builder.Append('\' * $backslashes)
            $backslashes = 0
        }
        [void]$builder.Append($character)
    }
    if ($backslashes -gt 0) {
        [void]$builder.Append('\' * ($backslashes * 2))
    }
    [void]$builder.Append('"')
    return $builder.ToString()
}

function Invoke-Git {
    param(
        [Parameter(Mandatory = $true)][string]$Repository,
        [Parameter(Mandatory = $true)][string[]]$GitArguments,
        [Parameter(Mandatory = $true)][string]$GitPath
    )

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $GitPath
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.CreateNoWindow = $true
    $startInfo.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $startInfo.StandardErrorEncoding = [System.Text.UTF8Encoding]::new($false)
    $startInfo.EnvironmentVariables['LC_ALL'] = 'C'
    $startInfo.EnvironmentVariables['GIT_TERMINAL_PROMPT'] = '0'

    $arguments = @('-C', $Repository) + $GitArguments
    if ($null -ne $startInfo.PSObject.Properties['ArgumentList']) {
        foreach ($argument in $arguments) {
            [void]$startInfo.ArgumentList.Add($argument)
        }
    } else {
        $startInfo.Arguments = ($arguments | ForEach-Object { ConvertTo-ProcessArgument $_ }) -join ' '
    }

    $process = [System.Diagnostics.Process]::Start($startInfo)
    try {
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()
        $stdout = $stdoutTask.GetAwaiter().GetResult()
        $stderr = $stderrTask.GetAwaiter().GetResult()
        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            StdOut   = $stdout
            StdErr   = $stderr
        }
    } finally {
        $process.Dispose()
    }
}

function Get-CombinedLines {
    param([Parameter(Mandatory = $true)]$Result)

    $lines = @()
    if (-not [string]::IsNullOrEmpty($Result.StdOut)) {
        $lines += @($Result.StdOut -split "`r?`n" | Where-Object { $_ -ne '' })
    }
    if (-not [string]::IsNullOrEmpty($Result.StdErr)) {
        $lines += @($Result.StdErr -split "`r?`n" | Where-Object { $_ -ne '' })
    }
    return $lines
}

function Show-ConflictDetails {
    param([Parameter(Mandatory = $true)]$Result)

    $lines = @(Get-CombinedLines -Result $Result)
    $order = [System.Collections.Generic.List[string]]::new()
    $reasons = @{}

    foreach ($rawLine in $lines) {
        $line = $rawLine.Trim()
        $fileName = $null
        $reason = $null

        if ($line -match '^error:\s+patch failed:\s+(.+):(\d+)\s*$') {
            $fileName = $Matches[1]
            $reason = "patch failed at line $($Matches[2])"
        } elseif ($line -match '^error:\s+(.+?):\s+(.+)$') {
            $fileName = $Matches[1]
            $reason = $Matches[2]
        }

        if ($null -eq $fileName -or [string]::IsNullOrWhiteSpace($fileName)) {
            continue
        }
        if (-not $reasons.ContainsKey($fileName)) {
            $order.Add($fileName)
            $reasons[$fileName] = $reason
        } elseif (-not $reasons[$fileName].Contains($reason)) {
            $reasons[$fileName] = "$($reasons[$fileName]); $reason"
        }
    }

    Write-Output 'Conflict files:'
    if ($order.Count -eq 0) {
        Write-Output '  (git did not report a specific file; see git output below)'
    } else {
        foreach ($fileName in $order) {
            Write-Output "  - ${fileName}: $($reasons[$fileName])"
        }
    }
    Write-Output 'Git output:'
    if ($lines.Count -eq 0) {
        Write-Output '  (no output)'
    } else {
        foreach ($line in $lines) {
            Write-Output "  $line"
        }
    }
}

function Invoke-Main {
    $gitCommand = Get-Command git -ErrorAction SilentlyContinue
    if ($null -eq $gitCommand) {
        Write-Failure 'Git was not found in PATH.'
        exit 1
    }
    $gitPath = $gitCommand.Source

    if ([string]::IsNullOrWhiteSpace($PatchPath) -or -not [System.IO.Path]::IsPathRooted($PatchPath)) {
        Write-Failure "PatchPath must be an absolute path: $PatchPath"
        exit 1
    }
    if (-not (Test-Path -LiteralPath $PatchPath -PathType Leaf)) {
        Write-Failure "Patch file does not exist: $PatchPath"
        exit 1
    }
    $patchItem = Get-Item -LiteralPath $PatchPath
    if ($patchItem.Length -eq 0) {
        Write-Failure "Patch file is empty: $PatchPath"
        exit 1
    }
    $resolvedPatch = [System.IO.Path]::GetFullPath($patchItem.FullName)

    if ([string]::IsNullOrWhiteSpace($SourceDir) -or -not (Test-Path -LiteralPath $SourceDir -PathType Container)) {
        Write-Failure "SourceDir must be an existing directory: $SourceDir"
        exit 1
    }
    $resolvedSource = [System.IO.Path]::GetFullPath((Resolve-Path -LiteralPath $SourceDir).Path)

    $inside = Invoke-Git -Repository $resolvedSource -GitArguments @('rev-parse', '--is-inside-work-tree') -GitPath $gitPath
    if ($inside.ExitCode -ne 0 -or $inside.StdOut.Trim() -ne 'true') {
        Write-Failure "SourceDir is not a Git working tree: $resolvedSource"
        Show-ConflictDetails -Result $inside
        exit 1
    }

    $topLevel = Invoke-Git -Repository $resolvedSource -GitArguments @('rev-parse', '--show-toplevel') -GitPath $gitPath
    if ($topLevel.ExitCode -ne 0) {
        Write-Failure "Could not resolve the repository root for: $resolvedSource"
        Show-ConflictDetails -Result $topLevel
        exit 1
    }
    $resolvedTop = [System.IO.Path]::GetFullPath($topLevel.StdOut.Trim()).TrimEnd('\', '/')
    $sourceTrimmed = $resolvedSource.TrimEnd('\', '/')
    if (-not [string]::Equals($resolvedTop, $sourceTrimmed, [System.StringComparison]::OrdinalIgnoreCase)) {
        Write-Failure "SourceDir must be the repository root. Given: $resolvedSource; root: $resolvedTop"
        exit 1
    }
    $resolvedSource = $resolvedTop

    $status = Invoke-Git -Repository $resolvedSource -GitArguments @('status', '--porcelain=v1', '--untracked-files=all') -GitPath $gitPath
    if ($status.ExitCode -ne 0) {
        Write-Failure 'Could not inspect the working tree status.'
        Show-ConflictDetails -Result $status
        exit 1
    }
    $statusLines = @($status.StdOut -split "`r?`n" | Where-Object { $_ -ne '' })
    if ($statusLines.Count -gt 0) {
        Write-Failure 'Working tree is not clean. Commit, stash, or remove these changes before applying:'
        foreach ($line in $statusLines) {
            Write-Output "  $line"
        }
        exit 1
    }

    $check = Invoke-Git -Repository $resolvedSource -GitArguments @('apply', '--check', '--', $resolvedPatch) -GitPath $gitPath
    if ($check.ExitCode -ne 0) {
        Write-Failure 'git apply --check failed; no files were modified.'
        Show-ConflictDetails -Result $check
        exit 1
    }

    $apply = Invoke-Git -Repository $resolvedSource -GitArguments @('apply', '--index', '--', $resolvedPatch) -GitPath $gitPath
    if ($apply.ExitCode -ne 0) {
        Write-Failure 'git apply --index failed; no files were forced or skipped. Inspect the repository state.'
        Show-ConflictDetails -Result $apply
        $after = Invoke-Git -Repository $resolvedSource -GitArguments @('status', '--porcelain=v1', '--untracked-files=all') -GitPath $gitPath
        if ($after.ExitCode -eq 0) {
            Write-Output 'Current repository status:'
            $afterLines = @($after.StdOut -split "`r?`n" | Where-Object { $_ -ne '' })
            if ($afterLines.Count -eq 0) {
                Write-Output '  (clean)'
            } else {
                foreach ($line in $afterLines) {
                    Write-Output "  $line"
                }
            }
        }
        exit 1
    }

    $staged = Invoke-Git -Repository $resolvedSource -GitArguments @('diff', '--cached', '--name-only') -GitPath $gitPath
    $stagedFiles = @()
    if ($staged.ExitCode -eq 0) {
        $stagedFiles = @($staged.StdOut -split "`r?`n" | Where-Object { $_ -ne '' })
    }
    Write-Output "Patch applied and staged ($($stagedFiles.Count) file(s)); no commit was created."
    foreach ($file in $stagedFiles) {
        Write-Output "  $file"
    }
}

try {
    Invoke-Main
} catch {
    Write-Failure $_.Exception.Message
    exit 1
}
