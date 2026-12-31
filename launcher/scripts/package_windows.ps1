<#
.SYNOPSIS
    Build and package the AllDayRec Windows desktop launcher into a reproducible portable ZIP
    (and optional Inno Setup installer) without committing large binaries into Git.

.DESCRIPTION
    Bundles:
      1. Flutter Windows Release/Debug runner (`build\windows\x64\runner\<Mode>\`)
      2. Web frontend build (`server\alldayrec\static\dist\index.html`)
      3. Standalone relocatable Python + uv venv (`server\python` + `server\venv\Scripts\python.exe`)
         installed from locked `server\uv.lock`
      4. Verified `bin\ffmpeg.exe` (staged via `fetch_ffmpeg_windows.ps1`)
      5. Third-party license notices + Windows SmartScreen guidance (`SMARTSCREEN_README.txt`)
      6. Post-package self-check + SHA256SUMS.txt

.EXAMPLE
    .\scripts\package_windows.ps1 -Mode release

.EXAMPLE
    .\scripts\package_windows.ps1 -Mode release -SkipFfmpeg -SkipServer

.EXAMPLE
    .\scripts\package_windows.ps1 -Mode release -BuildInstaller
#>
[CmdletBinding()]
param(
    [ValidateSet("release", "debug")]
    [string]$Mode = "release",
    [switch]$SkipFfmpeg,
    [switch]$SkipServer,
    [switch]$BuildInstaller,
    [switch]$SelfCheckOnly,
    [string]$PythonVersion = $(if ($env:ALLDAYREC_BUNDLE_PYTHON_VERSION) { $env:ALLDAYREC_BUNDLE_PYTHON_VERSION } else { "3.12" })
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$LauncherDir = Split-Path -Parent $ScriptDir
$RepoRoot = Split-Path -Parent $LauncherDir
$DistDir = Join-Path $LauncherDir "dist"

function Get-LauncherVersion {
    $pubspec = Join-Path $LauncherDir "pubspec.yaml"
    $match = Select-String -Path $pubspec -Pattern '^\s*version:\s*([0-9]+\.[0-9]+\.[0-9]+)' | Select-Object -First 1
    if ($null -eq $match) {
        return "0.1.0"
    }
    return $match.Matches[0].Groups[1].Value
}

function Invoke-WebBuild {
    $webDir = Join-Path $RepoRoot "web"
    $distIndex = Join-Path $RepoRoot "server\alldayrec\static\dist\index.html"
    if (-not (Test-Path -LiteralPath (Join-Path $webDir "package.json"))) {
        throw "web\package.json not found at $webDir"
    }
    if (-not (Get-Command pnpm -ErrorAction SilentlyContinue)) {
        throw "pnpm is required to build web\ into server\alldayrec\static\dist before packaging."
    }
    Write-Host "==> Building web frontend into server\alldayrec\static\dist..."
    Push-Location $webDir
    try {
        & pnpm install --frozen-lockfile
        if ($LASTEXITCODE -ne 0) { throw "pnpm install failed ($LASTEXITCODE)" }
        & pnpm build
        if ($LASTEXITCODE -ne 0) { throw "pnpm build failed ($LASTEXITCODE)" }
    }
    finally {
        Pop-Location
    }
    if (-not (Test-Path -LiteralPath $distIndex)) {
        throw "Expected web build output missing: $distIndex"
    }
    Write-Host "==> Verified web build output: $distIndex"
}

function Invoke-ServerBundle {
    param([Parameter(Mandatory = $true)][string]$StageRoot)

    $serverSrc = Join-Path $RepoRoot "server"
    $serverDst = Join-Path $StageRoot "server"
    $pyCache = Join-Path $LauncherDir ".build_assets\python-standalone-windows"

    if (-not (Test-Path -LiteralPath (Join-Path $serverSrc "pyproject.toml"))) {
        throw "server\pyproject.toml not found at $serverSrc"
    }
    if (-not (Get-Command uv -ErrorAction SilentlyContinue)) {
        throw "uv is required to build the standalone Windows server runtime."
    }

    Invoke-WebBuild

    Write-Host "==> Building standalone Windows AllDayRec server runtime (Python $PythonVersion, locked uv.lock)..."
    if (Test-Path -LiteralPath $serverDst) {
        Remove-Item -LiteralPath $serverDst -Recurse -Force
    }
    New-Item -ItemType Directory -Force -Path $serverDst, $pyCache | Out-Null

    & uv python install --managed-python --install-dir $pyCache $PythonVersion
    if ($LASTEXITCODE -ne 0) { throw "uv python install failed ($LASTEXITCODE)" }

    $pyHome = Get-ChildItem -Path $pyCache -Directory -Filter "cpython-$PythonVersion*" | Select-Object -First 1
    if ($null -eq $pyHome -or -not (Test-Path -LiteralPath (Join-Path $pyHome.FullName "python.exe"))) {
        throw "Failed to locate standalone Windows Python $PythonVersion under $pyCache"
    }

    $bundledPy = Join-Path $serverDst "python"
    $bundledVenv = Join-Path $serverDst "venv"
    Copy-Item -LiteralPath $pyHome.FullName -Destination $bundledPy -Recurse -Force

    & uv venv --relocatable --python (Join-Path $bundledPy "python.exe") $bundledVenv
    if ($LASTEXITCODE -ne 0) { throw "uv venv failed ($LASTEXITCODE)" }

    $tempWork = Join-Path ([System.IO.Path]::GetTempPath()) ("alldayrec-win-srv-" + [System.Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Force -Path $tempWork | Out-Null
    try {
        $reqFile = Join-Path $tempWork "requirements.locked.txt"
        & uv export --project $serverSrc --frozen --no-dev --no-emit-project --no-hashes -o $reqFile
        if ($LASTEXITCODE -ne 0) { throw "uv export failed ($LASTEXITCODE)" }

        $venvPython = Join-Path $bundledVenv "Scripts\python.exe"
        & uv pip install --python $venvPython --no-cache -r $reqFile
        if ($LASTEXITCODE -ne 0) { throw "uv pip install requirements failed ($LASTEXITCODE)" }

        & uv pip install --python $venvPython --no-cache --no-deps $serverSrc
        if ($LASTEXITCODE -ne 0) { throw "uv pip install server package failed ($LASTEXITCODE)" }

        # Remove any stray __pycache__ created during installation to keep bundle clean.
        Get-ChildItem -Path $serverDst -Recurse -Directory -Filter "__pycache__" -ErrorAction SilentlyContinue |
            Remove-Item -Recurse -Force -ErrorAction SilentlyContinue

        # Relocation self-check: copy to an isolated temp folder and verify `--help` + bundled web UI.
        Write-Host "==> Verifying relocated standalone server runtime and bundled web assets..."
        $relocated = Join-Path $tempWork "relocated-server"
        Copy-Item -LiteralPath $serverDst -Destination $relocated -Recurse -Force
        $relocPython = Join-Path $relocated "venv\Scripts\python.exe"

        $prevPyHome = $env:PYTHONHOME
        $prevNoBytecode = $env:PYTHONDONTWRITEBYTECODE
        $prevUtf8 = $env:PYTHONUTF8
        try {
            $env:PYTHONHOME = Join-Path $relocated "python"
            $env:PYTHONDONTWRITEBYTECODE = "1"
            $env:PYTHONUTF8 = "1"
            & $relocPython -m alldayrec --help | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "Relocated server --help failed ($LASTEXITCODE)" }

            & $relocPython -c "import pathlib, alldayrec; p = pathlib.Path(alldayrec.__file__).parent / 'static/dist/index.html'; assert p.is_file(), f'missing bundled web index: {p}'"
            if ($LASTEXITCODE -ne 0) { throw "Relocated bundled web index check failed ($LASTEXITCODE)" }
        }
        finally {
            $env:PYTHONHOME = $prevPyHome
            $env:PYTHONDONTWRITEBYTECODE = $prevNoBytecode
            $env:PYTHONUTF8 = $prevUtf8
        }
    }
    finally {
        if (Test-Path -LiteralPath $tempWork) {
            Remove-Item -LiteralPath $tempWork -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    Write-Host "==> Bundled & relocation-verified standalone server into $serverDst"
}

function Write-SmartScreenGuide {
    param([Parameter(Mandatory = $true)][string]$StageRoot)

    $guide = @"
AllDayRec Windows 桌面启动器说明（SmartScreen 与自检）
====================================================

1. Windows SmartScreen 提示说明
   当前开源免费分发版本未使用商业 EV 代码签名证书。
   首次双击 `alldayrec_launcher.exe` 或安装程序时，Windows Defender SmartScreen
   可能会提示「Windows 已保护你的电脑」：
   - 请先核对发布页提供的 `SHA256SUMS.txt` 校验值（在 PowerShell 中运行
     `Get-FileHash <压缩包或安装包> -Algorithm SHA256` 比对一致）；
   - 核对一致后点击「更多信息（More info）」->「仍要运行（Run anyway）」。

2. 数据与备份目录
   - 默认数据目录：%LOCALAPPDATA%\AllDayRec
   - 更新前自动数据库备份：%LOCALAPPDATA%\AllDayRec\backups\
   - 脱敏日志：%LOCALAPPDATA%\AllDayRec\logs\launcher-server.log

3. FFmpeg 定位
   - 启动器优先使用同目录下的 `bin\ffmpeg.exe`；
   - 若为开发裁剪包未内置 `bin\ffmpeg.exe`，会自动回退到系统 PATH 中的 `ffmpeg.exe`。
"@
    $guide | Set-Content -Path (Join-Path $StageRoot "SMARTSCREEN_README.txt") -Encoding UTF8
}

function Invoke-PackageSelfCheck {
    param(
        [Parameter(Mandatory = $true)][string]$StageRoot,
        [switch]$ExpectFfmpeg,
        [switch]$ExpectServer
    )

    Write-Host "==> Running Windows package self-check on $StageRoot..."
    $requiredFiles = @(
        "alldayrec_launcher.exe",
        "flutter_windows.dll",
        "data\icudtl.dat",
        "licenses\THIRD_PARTY_NOTICES.md",
        "licenses\FFMPEG_LICENSE.txt",
        "SMARTSCREEN_README.txt"
    )
    foreach ($rel in $requiredFiles) {
        $full = Join-Path $StageRoot $rel
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
            throw "Self-check failed: missing required file $rel"
        }
    }

    if ($ExpectFfmpeg) {
        $ff = Join-Path $StageRoot "bin\ffmpeg.exe"
        if (-not (Test-Path -LiteralPath $ff -PathType Leaf)) {
            throw "Self-check failed: missing bundled bin\ffmpeg.exe"
        }
        & $ff -version | Select-Object -First 1 | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "Self-check failed: bundled ffmpeg.exe exited with $LASTEXITCODE"
        }
    }

    if ($ExpectServer) {
        $py = Join-Path $StageRoot "server\venv\Scripts\python.exe"
        if (-not (Test-Path -LiteralPath $py -PathType Leaf)) {
            throw "Self-check failed: missing bundled server\venv\Scripts\python.exe"
        }
        $prevPyHome = $env:PYTHONHOME
        $prevNoBytecode = $env:PYTHONDONTWRITEBYTECODE
        try {
            $env:PYTHONHOME = Join-Path $StageRoot "server\python"
            $env:PYTHONDONTWRITEBYTECODE = "1"
            & $py -m alldayrec --help | Out-Null
            if ($LASTEXITCODE -ne 0) {
                throw "Self-check failed: bundled server --help exited with $LASTEXITCODE"
            }
        }
        finally {
            $env:PYTHONHOME = $prevPyHome
            $env:PYTHONDONTWRITEBYTECODE = $prevNoBytecode
        }
    }

    Write-Host "==> Self-check passed."
}

$Version = Get-LauncherVersion
$StageDir = Join-Path $DistDir ("AllDayRec-$Version-windows-x64")

if ($SelfCheckOnly) {
    Invoke-PackageSelfCheck -StageRoot $StageDir `
        -ExpectFfmpeg:(-not $SkipFfmpeg) `
        -ExpectServer:(-not $SkipServer)
    exit 0
}

Push-Location $LauncherDir
try {
    Write-Host "==> Building Flutter Windows app ($Mode)..."
    & flutter build windows "--$Mode"
    if ($LASTEXITCODE -ne 0) {
        throw "flutter build windows --$Mode failed ($LASTEXITCODE)"
    }
}
finally {
    Pop-Location
}

$ModeDirName = if ($Mode -eq "release") { "Release" } else { "Debug" }
$RunnerOutDir = Join-Path $LauncherDir "build\windows\x64\runner\$ModeDirName"
if (-not (Test-Path -LiteralPath (Join-Path $RunnerOutDir "alldayrec_launcher.exe"))) {
    throw "Expected Flutter Windows build output not found at $RunnerOutDir"
}

if (Test-Path -LiteralPath $StageDir) {
    Remove-Item -LiteralPath $StageDir -Recurse -Force
}
New-Item -ItemType Directory -Force -Path $StageDir | Out-Null
Copy-Item -Path (Join-Path $RunnerOutDir "*") -Destination $StageDir -Recurse -Force

$LicensesDir = Join-Path $StageDir "licenses"
New-Item -ItemType Directory -Force -Path $LicensesDir | Out-Null
Copy-Item -LiteralPath (Join-Path $LauncherDir "THIRD_PARTY_NOTICES.md") `
          -Destination (Join-Path $LicensesDir "THIRD_PARTY_NOTICES.md") -Force
Copy-Item -LiteralPath (Join-Path $LauncherDir "licenses\FFMPEG_LICENSE.txt") `
          -Destination (Join-Path $LicensesDir "FFMPEG_LICENSE.txt") -Force
Write-SmartScreenGuide -StageRoot $StageDir

$StagedFfmpeg = Join-Path $LauncherDir ".build_assets\ffmpeg-windows\bin\ffmpeg.exe"
if (-not $SkipFfmpeg) {
    if (-not (Test-Path -LiteralPath $StagedFfmpeg -PathType Leaf)) {
        throw "Staged ffmpeg.exe not found at $StagedFfmpeg.`nRun .\scripts\fetch_ffmpeg_windows.ps1 first, or pass -SkipFfmpeg for UI-only dev builds."
    }
    $BinOutDir = Join-Path $StageDir "bin"
    New-Item -ItemType Directory -Force -Path $BinOutDir | Out-Null
    Copy-Item -LiteralPath $StagedFfmpeg -Destination (Join-Path $BinOutDir "ffmpeg.exe") -Force
    $ffVerFile = Join-Path $LauncherDir ".build_assets\ffmpeg-windows\FFMPEG_VERSION.txt"
    if (Test-Path -LiteralPath $ffVerFile) {
        Copy-Item -LiteralPath $ffVerFile -Destination (Join-Path $LicensesDir "FFMPEG_VERSION.txt") -Force
    }
    Write-Host "==> Bundled ffmpeg.exe into $BinOutDir\ffmpeg.exe"
}

if (-not $SkipServer) {
    Invoke-ServerBundle -StageRoot $StageDir
}

Invoke-PackageSelfCheck -StageRoot $StageDir `
    -ExpectFfmpeg:(-not $SkipFfmpeg) `
    -ExpectServer:(-not $SkipServer)

$ZipName = "AllDayRec-$Version-windows-x64.zip"
$ZipPath = Join-Path $DistDir $ZipName
if (Test-Path -LiteralPath $ZipPath) {
    Remove-Item -LiteralPath $ZipPath -Force
}
Write-Host "==> Creating portable archive: $ZipPath"
Compress-Archive -Path (Join-Path $StageDir "*") -DestinationPath $ZipPath -CompressionLevel Optimal

$ChecksumEntries = @()
$ZipHash = (Get-FileHash -Path $ZipPath -Algorithm SHA256).Hash.ToLowerInvariant()
$ChecksumEntries += "$ZipHash  $ZipName"

if ($BuildInstaller) {
    $iscc = Get-Command ISCC.exe -ErrorAction SilentlyContinue
    if ($null -eq $iscc) {
        $defaultIscc = "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe"
        if (Test-Path -LiteralPath $defaultIscc) {
            $iscc = Get-Item -LiteralPath $defaultIscc
        }
    }
    if ($null -eq $iscc) {
        throw "Inno Setup (ISCC.exe) not found. Install Inno Setup 6 or omit -BuildInstaller to produce the portable ZIP only."
    }
    $issPath = Join-Path $ScriptDir "installer_windows.iss"
    Write-Host "==> Building Inno Setup installer via $($iscc.FullName)..."
    & $iscc.FullName "/DMyAppVersion=$Version" "/DMyStageDir=$StageDir" "/DMyOutputDir=$DistDir" $issPath
    if ($LASTEXITCODE -ne 0) {
        throw "ISCC.exe failed ($LASTEXITCODE)"
    }
    $SetupName = "AllDayRec-$Version-windows-x64-setup.exe"
    $SetupPath = Join-Path $DistDir $SetupName
    if (Test-Path -LiteralPath $SetupPath) {
        $SetupHash = (Get-FileHash -Path $SetupPath -Algorithm SHA256).Hash.ToLowerInvariant()
        $ChecksumEntries += "$SetupHash  $SetupName"
    }
}

$SumsPath = Join-Path $DistDir "SHA256SUMS.txt"
$ChecksumEntries | Set-Content -Path $SumsPath -Encoding UTF8

Write-Host ""
Write-Host "==> Packaged successfully!"
Write-Host "    Portable ZIP: $ZipPath"
Write-Host "    Checksums:    $SumsPath"
Write-Host "    Note: Unsigned builds trigger Windows SmartScreen on first launch;"
Write-Host "          verify SHA256SUMS.txt before clicking 'More info -> Run anyway'."
