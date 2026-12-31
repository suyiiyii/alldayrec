<#
.SYNOPSIS
    Build and package the AllDayRec Windows desktop launcher into a reproducible portable ZIP
    (and optional Inno Setup installer) without committing large binaries into Git.

.DESCRIPTION
    Bundles:
      1. Flutter Windows Release/Debug runner (`build\windows\x64\runner\<Mode>\`)
      2. Web frontend build (`server\alldayrec\static\dist\index.html`)
      3. Relocatable standalone Python base interpreter (`server\python\python.exe`)
         + bundled `server\site-packages` installed from locked `server\uv.lock`
         (no build-machine `pyvenv.cfg` absolute paths)
      4. Verified `bin\ffmpeg.exe` (staged via `fetch_ffmpeg_windows.ps1`)
      5. Third-party license notices + Windows SmartScreen & manual upgrade guidance (`SMARTSCREEN_README.txt`)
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

    Write-Host "==> Building relocatable standalone Windows server runtime (Python $PythonVersion, locked uv.lock)..."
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

    # Copy the standalone base interpreter directly (no venvlauncher.exe / pyvenv.cfg).
    $bundledPy = Join-Path $serverDst "python"
    $bundledPyExe = Join-Path $bundledPy "python.exe"
    $sitePackages = Join-Path $serverDst "site-packages"
    Copy-Item -LiteralPath $pyHome.FullName -Destination $bundledPy -Recurse -Force
    New-Item -ItemType Directory -Force -Path $sitePackages | Out-Null

    # Add a relative .pth pointer so direct invocation of server\python\python.exe
    # also resolves server\site-packages on any machine without absolute paths.
    $stdlibSite = Join-Path $bundledPy "Lib\site-packages"
    New-Item -ItemType Directory -Force -Path $stdlibSite | Out-Null
    "..\..\..\site-packages" | Set-Content -Path (Join-Path $stdlibSite "alldayrec_bundle.pth") -Encoding ASCII

    $tempWork = Join-Path ([System.IO.Path]::GetTempPath()) ("alldayrec-win-srv-" + [System.Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Force -Path $tempWork | Out-Null
    try {
        $reqFile = Join-Path $tempWork "requirements.locked.txt"
        & uv export --project $serverSrc --frozen --no-dev --no-emit-project --no-hashes -o $reqFile
        if ($LASTEXITCODE -ne 0) { throw "uv export failed ($LASTEXITCODE)" }

        & uv pip install --python $bundledPyExe --target $sitePackages --no-cache -r $reqFile
        if ($LASTEXITCODE -ne 0) { throw "uv pip install requirements failed ($LASTEXITCODE)" }

        & uv pip install --python $bundledPyExe --target $sitePackages --no-cache --no-deps $serverSrc
        if ($LASTEXITCODE -ne 0) { throw "uv pip install server package failed ($LASTEXITCODE)" }

        # Remove any stray __pycache__ and confirm no pyvenv.cfg exists anywhere in the bundle.
        Get-ChildItem -Path $serverDst -Recurse -Directory -Filter "__pycache__" -ErrorAction SilentlyContinue |
            Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
        $staleVenvCfg = Get-ChildItem -Path $serverDst -Recurse -Filter "pyvenv.cfg" -File -ErrorAction SilentlyContinue
        if ($null -ne $staleVenvCfg) {
            throw "Unexpected pyvenv.cfg found in portable Windows bundle: $($staleVenvCfg.FullName)"
        }

        # Strict relocation test: copy server to an isolated directory and temporarily hide
        # BOTH original build paths ($serverDst and $pyCache) so any hidden dependency on
        # build-machine paths fails immediately.
        Write-Host "==> Verifying strict cross-machine relocation (hiding original build paths)..."
        $relocated = Join-Path $tempWork "relocated-server"
        Copy-Item -LiteralPath $serverDst -Destination $relocated -Recurse -Force
        $relocPython = Join-Path $relocated "python\python.exe"
        $relocSite = Join-Path $relocated "site-packages"

        $hiddenServer = "$serverDst.reloc-check-hidden"
        $hiddenCache = "$pyCache.reloc-check-hidden"
        Move-Item -LiteralPath $serverDst -Destination $hiddenServer
        Move-Item -LiteralPath $pyCache -Destination $hiddenCache

        $prevPyHome = $env:PYTHONHOME
        $prevPyPath = $env:PYTHONPATH
        $prevNoUserSite = $env:PYTHONNOUSERSITE
        $prevNoBytecode = $env:PYTHONDONTWRITEBYTECODE
        $prevUtf8 = $env:PYTHONUTF8
        try {
            $env:PYTHONHOME = Join-Path $relocated "python"
            $env:PYTHONPATH = $relocSite
            $env:PYTHONNOUSERSITE = "1"
            $env:PYTHONDONTWRITEBYTECODE = "1"
            $env:PYTHONUTF8 = "1"

            & $relocPython -m alldayrec --help | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "Relocated server --help failed ($LASTEXITCODE)" }

            $verifyScript = @'
import pathlib, sys, alldayrec, uvicorn
root = pathlib.Path(sys.argv[1]).resolve()
exe = pathlib.Path(sys.executable).resolve()
pkg = pathlib.Path(alldayrec.__file__).resolve()
uv_pkg = pathlib.Path(uvicorn.__file__).resolve()
web_index = pkg.parent / "static" / "dist" / "index.html"
assert exe.is_relative_to(root), f"sys.executable escaped relocated root: {exe}"
assert pkg.is_relative_to(root), f"alldayrec escaped relocated root: {pkg}"
assert uv_pkg.is_relative_to(root), f"uvicorn escaped relocated root: {uv_pkg}"
assert web_index.is_file(), f"missing bundled web index: {web_index}"
print("RELOC_OK", exe, pkg)
'@
            & $relocPython -c $verifyScript $relocated
            if ($LASTEXITCODE -ne 0) { throw "Relocated module/asset isolation check failed ($LASTEXITCODE)" }
        }
        finally {
            $env:PYTHONHOME = $prevPyHome
            $env:PYTHONPATH = $prevPyPath
            $env:PYTHONNOUSERSITE = $prevNoUserSite
            $env:PYTHONDONTWRITEBYTECODE = $prevNoBytecode
            $env:PYTHONUTF8 = $prevUtf8
            if (Test-Path -LiteralPath $hiddenServer) {
                Move-Item -LiteralPath $hiddenServer -Destination $serverDst
            }
            if (Test-Path -LiteralPath $hiddenCache) {
                Move-Item -LiteralPath $hiddenCache -Destination $pyCache
            }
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

    $guide = @'
AllDayRec Windows 桌面启动器说明（SmartScreen、数据目录与手动升级）
================================================================

1. Windows SmartScreen 提示说明
   当前开源免费分发版本未使用商业 EV 代码签名证书。
   首次双击 `alldayrec_launcher.exe` 或安装程序时，Windows Defender SmartScreen
   可能会提示「Windows 已保护你的电脑」：
   - 请先核对发布页提供的 `SHA256SUMS.txt` 校验值（在 PowerShell 中运行
     `Get-FileHash <压缩包或安装包> -Algorithm SHA256` 比对一致）；
   - 核对一致后点击「更多信息（More info）」->「仍要运行（Run anyway）」。

2. 数据目录与手动升级说明
   - 默认数据目录：%LOCALAPPDATA%\AllDayRec
   - 脱敏日志：%LOCALAPPDATA%\AllDayRec\logs\launcher-server.log
   - Windows 当前通过 GitHub Releases 手动升级：升级前请先从系统托盘菜单选择「退出 AllDayRec」，
     建议手工复制备份 `%LOCALAPPDATA%\AllDayRec\live.db` 与 `tenants.json`，再解压新版便携包
     或运行新版安装程序覆盖。

3. FFmpeg 定位
   - 启动器优先使用同目录下的 `bin\ffmpeg.exe`；
   - 若为开发裁剪包未内置 `bin\ffmpeg.exe`，会自动回退到系统 PATH 中的 `ffmpeg.exe`。
'@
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
        $py = Join-Path $StageRoot "server\python\python.exe"
        $site = Join-Path $StageRoot "server\site-packages"
        if (-not (Test-Path -LiteralPath $py -PathType Leaf)) {
            throw "Self-check failed: missing bundled server\python\python.exe"
        }
        if (-not (Test-Path -LiteralPath $site -PathType Container)) {
            throw "Self-check failed: missing bundled server\site-packages"
        }
        $venvCfg = Get-ChildItem -Path (Join-Path $StageRoot "server") -Recurse -Filter "pyvenv.cfg" -File -ErrorAction SilentlyContinue
        if ($null -ne $venvCfg) {
            throw "Self-check failed: portable bundle must not contain pyvenv.cfg"
        }
        $prevPyHome = $env:PYTHONHOME
        $prevPyPath = $env:PYTHONPATH
        $prevNoUserSite = $env:PYTHONNOUSERSITE
        $prevNoBytecode = $env:PYTHONDONTWRITEBYTECODE
        try {
            $env:PYTHONHOME = Join-Path $StageRoot "server\python"
            $env:PYTHONPATH = $site
            $env:PYTHONNOUSERSITE = "1"
            $env:PYTHONDONTWRITEBYTECODE = "1"
            & $py -m alldayrec --help | Out-Null
            if ($LASTEXITCODE -ne 0) {
                throw "Self-check failed: bundled server --help exited with $LASTEXITCODE"
            }
        }
        finally {
            $env:PYTHONHOME = $prevPyHome
            $env:PYTHONPATH = $prevPyPath
            $env:PYTHONNOUSERSITE = $prevNoUserSite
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
    [string]$isccPath = ""
    $isccCmd = Get-Command ISCC.exe -ErrorAction SilentlyContinue
    if ($null -ne $isccCmd) {
        $isccPath = $isccCmd.Source
    }
    else {
        $defaultIscc = "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe"
        if (Test-Path -LiteralPath $defaultIscc -PathType Leaf) {
            $isccPath = $defaultIscc
        }
    }
    if ([string]::IsNullOrWhiteSpace($isccPath)) {
        throw "Inno Setup (ISCC.exe) not found. Install Inno Setup 6 or omit -BuildInstaller to produce the portable ZIP only."
    }
    $issPath = Join-Path $ScriptDir "installer_windows.iss"
    Write-Host "==> Building Inno Setup installer via $isccPath..."
    & $isccPath "/DMyAppVersion=$Version" "/DMyStageDir=$StageDir" "/DMyOutputDir=$DistDir" $issPath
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
