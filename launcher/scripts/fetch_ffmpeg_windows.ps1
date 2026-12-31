<#
.SYNOPSIS
    Fetch or stage a verified Windows ffmpeg.exe into launcher\.build_assets\ffmpeg-windows\bin\ffmpeg.exe
    without committing large binaries into Git.

.DESCRIPTION
    Supports either downloading a pinned Windows ffmpeg ZIP archive with mandatory 64-hex SHA-256
    verification, or staging a local ffmpeg.exe (optional SHA-256 verification).

.EXAMPLE
    .\scripts\fetch_ffmpeg_windows.ps1 -Url "https://.../ffmpeg-release-essentials.zip" -Sha256 "<64-hex>"

.EXAMPLE
    .\scripts\fetch_ffmpeg_windows.ps1 -FromLocal "C:\Tools\ffmpeg\bin\ffmpeg.exe"
#>
[CmdletBinding()]
param(
    [string]$Url = $env:FFMPEG_WINDOWS_DOWNLOAD_URL,
    [string]$Sha256 = $env:FFMPEG_WINDOWS_SHA256,
    [string]$FromLocal = ""
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$LauncherDir = Split-Path -Parent $ScriptDir
$StageDir = Join-Path $LauncherDir ".build_assets\ffmpeg-windows"
$BinDir = Join-Path $StageDir "bin"
$OutBin = Join-Path $BinDir "ffmpeg.exe"

function Assert-Sha256 {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string]$Expected
    )
    $actual = (Get-FileHash -Path $FilePath -Algorithm SHA256).Hash.ToLowerInvariant()
    if (-not [string]::IsNullOrWhiteSpace($Expected)) {
        $want = $Expected.Trim().ToLowerInvariant()
        if ($actual -ne $want) {
            throw "SHA-256 mismatch for $FilePath`n  expected: $want`n  actual:   $actual"
        }
    }
    Write-Host "SHA-256 ($FilePath): $actual"
}

New-Item -ItemType Directory -Force -Path $BinDir | Out-Null
$TempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("alldayrec-ffmpeg-" + [System.Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $TempDir | Out-Null

try {
    if (-not [string]::IsNullOrWhiteSpace($FromLocal)) {
        if (-not (Test-Path -LiteralPath $FromLocal -PathType Leaf)) {
            throw "Local ffmpeg.exe not found: $FromLocal"
        }
        Assert-Sha256 -FilePath $FromLocal -Expected $Sha256
        Copy-Item -LiteralPath $FromLocal -Destination $OutBin -Force
    }
    elseif (-not [string]::IsNullOrWhiteSpace($Url)) {
        if ([string]::IsNullOrWhiteSpace($Sha256) -or ($Sha256.Trim() -notmatch '^[0-9a-fA-F]{64}$')) {
            throw "A 64-hex -Sha256 (or FFMPEG_WINDOWS_SHA256) is required when downloading from -Url."
        }
        $archive = Join-Path $TempDir "ffmpeg-download.bin"
        Write-Host "==> Downloading Windows ffmpeg from $Url..."
        Invoke-WebRequest -Uri $Url -OutFile $archive -UseBasicParsing
        Assert-Sha256 -FilePath $archive -Expected $Sha256

        if ($Url.ToLowerInvariant().EndsWith(".zip")) {
            $unpackDir = Join-Path $TempDir "unpacked"
            Expand-Archive -LiteralPath $archive -DestinationPath $unpackDir -Force
            $found = Get-ChildItem -Path $unpackDir -Recurse -Filter "ffmpeg.exe" -File | Select-Object -First 1
            if ($null -eq $found) {
                throw "ZIP archive did not contain ffmpeg.exe"
            }
            Copy-Item -LiteralPath $found.FullName -Destination $OutBin -Force
        }
        elseif ($Url.ToLowerInvariant().EndsWith(".exe")) {
            Copy-Item -LiteralPath $archive -Destination $OutBin -Force
        }
        else {
            throw "Unsupported archive format for Windows staging. Provide a .zip or .exe URL."
        }
    }
    else {
        throw "Provide either -Url <zip-or-exe-url> -Sha256 <64-hex> or -FromLocal <path-to-ffmpeg.exe>."
    }

    $versionLines = & $OutBin -version 2>&1 | Select-Object -First 4
    if ($LASTEXITCODE -ne 0) {
        throw "Staged ffmpeg.exe failed to execute (exit code $LASTEXITCODE)."
    }
    $versionLines | Set-Content -Path (Join-Path $StageDir "FFMPEG_VERSION.txt") -Encoding UTF8
    Copy-Item -LiteralPath (Join-Path $LauncherDir "licenses\FFMPEG_LICENSE.txt") `
              -Destination (Join-Path $StageDir "FFMPEG_LICENSE.txt") -Force

    Write-Host "==> Staged Windows ffmpeg -> $OutBin"
    $versionLines | ForEach-Object { Write-Host "    $_" }
}
finally {
    if (Test-Path -LiteralPath $TempDir) {
        Remove-Item -LiteralPath $TempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
