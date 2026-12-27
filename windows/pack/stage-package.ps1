# version: 1.0
# author: wilbur
# decription: 收集 pickpick.exe、VC++ 运行库、延迟加载的 cudart 和示例说明

# 安装包只放这四类东西。不复制 CUDA Toolkit，不复制 Mac 版 OpenCV，不改成静态 CRT。
# 产物写到 windows/pack/dist，那个目录不入库。

$ErrorActionPreference = "Stop"
$PackRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$RepoRoot = Resolve-Path (Join-Path $PackRoot "..\..")
$Dest = Join-Path $PackRoot "dist"
New-Item -ItemType Directory -Force -Path $Dest | Out-Null

$ExeCandidates = @(
    (Join-Path $RepoRoot "windows\target\release\pickpick.exe"),
    (Join-Path $RepoRoot "windows\target\debug\pickpick.exe")
)
$Exe = $ExeCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $Exe) {
    throw "找不到 pickpick.exe。先 cargo build --manifest-path windows/Cargo.toml -p pickpick-app"
}
Copy-Item -LiteralPath $Exe -Destination (Join-Path $Dest "pickpick.exe")

$RedistRoot = "C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Redist\MSVC"
$CrtDir = Get-ChildItem -Path $RedistRoot -Directory |
    ForEach-Object { Join-Path $_.FullName "x64\Microsoft.VC143.CRT" } |
    Where-Object { Test-Path $_ } |
    Select-Object -Last 1
if (-not $CrtDir) {
    throw "找不到 x64 Microsoft.VC143.CRT"
}
$RuntimeNames = @("vcruntime140.dll", "vcruntime140_1.dll", "msvcp140.dll")
foreach ($name in $RuntimeNames) {
    $source = Join-Path $CrtDir $name
    if (-not (Test-Path $source)) {
        throw "VC++ 运行库缺少 $name"
    }
    Copy-Item -LiteralPath $source -Destination (Join-Path $Dest $name)
}

$CudaBin = "C:\Program Files\NVIDIA GPU Computing Toolkit\CUDA\v13.5\bin\x64"
$Cudart = Join-Path $CudaBin "cudart64_13.dll"
if (-not (Test-Path $Cudart)) {
    throw "找不到延迟加载的 cudart64_13.dll"
}
Copy-Item -LiteralPath $Cudart -Destination (Join-Path $Dest "cudart64_13.dll")

Copy-Item -LiteralPath (Join-Path $PackRoot "samples.txt") -Destination (Join-Path $Dest "samples.txt")

$Staged = Get-ChildItem -LiteralPath $Dest -File | Select-Object -ExpandProperty Name
$Forbidden = $Staged | Where-Object {
    $_ -match "opencv|nvcc|nvcuda|cudadevrt|libcmtd|libcmt" -or $_ -like "*.a"
}
if ($Forbidden) {
    throw "安装包混入了不该有的文件: $($Forbidden -join ', ')"
}
$Required = @("pickpick.exe", "vcruntime140.dll", "vcruntime140_1.dll", "msvcp140.dll", "cudart64_13.dll", "samples.txt")
foreach ($name in $Required) {
    if ($Staged -notcontains $name) {
        throw "安装包缺少 $name"
    }
}

$Vcvars = "C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat"
$Dump = Join-Path $env:TEMP "pickpick-dependents.txt"
cmd /c "`"$Vcvars`" >nul && dumpbin /dependents `"$(Join-Path $Dest 'pickpick.exe')`" > `"$Dump`""
if ($LASTEXITCODE -ne 0) {
    throw "dumpbin 失败"
}
$Depends = Get-Content -LiteralPath $Dump -Raw
if ($Depends -notmatch "VCRUNTIME140\.dll") {
    throw "pickpick.exe 没有依赖 VCRUNTIME140.dll，不能是静态 CRT"
}
if ($Depends -match "LIBCMT") {
    throw "pickpick.exe 链接了静态 CRT"
}
$Manifest = @(
    "pickpick.exe",
    "vcruntime140.dll",
    "vcruntime140_1.dll",
    "msvcp140.dll",
    "cudart64_13.dll",
    "samples.txt",
    "",
    "cudart64_13.dll is delay-loaded with /DELAYLOAD:cudart64_13.dll.",
    "The package has no CUDA Toolkit, no Mac OpenCV, and no static CRT.",
    "Build notes for the three sample albums are in samples.txt."
) -join "`r`n"
Set-Content -LiteralPath (Join-Path $Dest "MANIFEST.txt") -Value $Manifest -Encoding utf8
Write-Output "staged $Dest"
Get-Content -LiteralPath (Join-Path $Dest "MANIFEST.txt")
