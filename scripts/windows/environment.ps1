# version: 1.0
# author: wilbur
# decription: Resolve MSVC x64, CUDA and the offline build roots.

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$repoRoot = (Resolve-Path "$PSScriptRoot\..\..").Path
$platformRoot = "$repoRoot\apps\windows"
$coreRoot = "$repoRoot\core\similarityCore"
$nativeSource = "$platformRoot\native"
if (!$BuildRoot) { $BuildRoot = "$repoRoot\.build" }
$buildPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($BuildRoot)
$outputRoot = "$buildPath\windows\x64"
$commit = git -C $repoRoot rev-parse --short HEAD
if (!$commit) { $commit = 'local' }
$logs = "$buildPath\logs\windows\$commit"
if ($Target) { $logs = "$logs\$Target" }
New-Item -ItemType Directory -Force -Path $logs | Out-Null
if (!$env:VCToolsInstallDir -or $env:VSCMD_ARG_TGT_ARCH -ne 'x64') {
    $vcvars = $env:PICKPICK_VCVARS64
    if (!$vcvars) {
        $vs = & "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe" -latest -version '[17.0,18.0)' -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
        $vcvars = "$vs\VC\Auxiliary\Build\vcvars64.bat"
    }
    if (!(Test-Path -LiteralPath $vcvars)) { throw "Missing VS 2022 vcvars64.bat: $vcvars" }
    cmd.exe /d /c "call `"$vcvars`" >nul && set" | ForEach-Object {
        if ($_ -match '^([^=]+)=(.*)$') { [Environment]::SetEnvironmentVariable($Matches[1], $Matches[2], 'Process') }
    }
    if ($LASTEXITCODE -or $env:VSCMD_ARG_TGT_ARCH -ne 'x64') { throw 'vcvars64 failed' }
}
if ($RustBin) {
    $RustBin = (Resolve-Path -LiteralPath $RustBin).Path
    foreach ($tool in 'rustc.exe','cargo.exe') {
        if (!(Test-Path -LiteralPath "$RustBin\$tool" -PathType Leaf)) { throw "Missing $tool in -RustBin: $RustBin" }
    }
    $env:PATH = "$RustBin;$env:PATH"
}
if (!$CudaRoot) { $CudaRoot = $env:CUDA_PATH }
if (!$CudaRoot) { throw 'Supply -CudaRoot or CUDA_PATH for CUDA Toolkit 13.5' }
$CudaRoot = (Resolve-Path -LiteralPath $CudaRoot).Path
$env:PATH = "$CudaRoot\bin;$CudaRoot\bin\x64;$env:PATH"
$env:VSLANG = "1033"
$env:CARGO_NET_OFFLINE = 'true'
$env:CARGO_TARGET_DIR = "$outputRoot\cargo"
function invokeChecked($program, [string[]]$arguments) {
    & $program @arguments
    if ($LASTEXITCODE) { throw "$program failed ($LASTEXITCODE)" }
}
$manifest = "$repoRoot\third_party\windows\sources.sha256"
$recipeId = (Get-FileHash $manifest).Hash.Substring(0,12) + (Get-FileHash "$PSScriptRoot\bootstrap.ps1").Hash.Substring(0,8)
if (!$DependencyRoot) { $DependencyRoot = "$outputRoot\deps\$($env:VCToolsVersion)-$recipeId" }
$DependencyRoot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($DependencyRoot)
