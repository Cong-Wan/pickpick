# version: 1.3
# author: wilbur
# decription: 核对 Release 产物、图形子系统、分析指纹与桥接导出

param([Parameter(Mandatory)][string]$Exe, [Parameter(Mandatory)][string]$NativeDir,
      [Parameter(Mandatory)][string]$Destination)
$ErrorActionPreference = 'Stop'
$env:VSLANG = '1033'
if (!$env:VCToolsRedistDir) { throw 'Run vcvars64.bat to locate VC143 redistributable runtime' }
Get-Command dumpbin.exe -CommandType Application -ErrorAction Stop | Out-Null
$bin = Split-Path $Exe
if ((Split-Path $bin -Leaf) -ne 'release' -or (Split-Path $Exe -Leaf) -ne 'pickpick.exe' -or
    !(Select-String -LiteralPath "$NativeDir\CMakeCache.txt" -Pattern '^CMAKE_BUILD_TYPE:[^=]+=Release$' -Quiet)) {
    throw 'Staging requires a Release EXE and Release native build'
}
if (Test-Path -LiteralPath $Destination) { throw "Stage already exists: $Destination" }
$bridge = "$NativeDir\pickpick_bridge.dll"
$runtime = "$bin\cudart64_13.dll"
$crt = Join-Path $env:VCToolsRedistDir 'x64\Microsoft.VC143.CRT'
$payload = @($Exe, $bridge, $runtime, "$PSScriptRoot\samples.txt",
    "$crt\vcruntime140.dll", "$crt\vcruntime140_1.dll", "$crt\msvcp140.dll", "$crt\concrt140.dll")
foreach ($file in ($payload + @("$bin\pickpick_bridge.dll", $env:PICKPICK_CUDART))) {
    if (!$file -or !(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing release payload or reference: $file" }
}
foreach ($pair in @(@($bridge,"$bin\pickpick_bridge.dll"),@($runtime,$env:PICKPICK_CUDART))) {
    if ((Get-FileHash $pair[0]).Hash -ne (Get-FileHash $pair[1]).Hash) { throw "Mismatched DLL: $($pair[0])" }
}
function readImage($option, $file) {
    $details = & dumpbin.exe $option $file
    if ($LASTEXITCODE) { throw "dumpbin failed: $file" }
    $details -join "`n"
}
if ((readImage '/headers' $Exe) -notmatch '(?im)^\s*2\s+subsystem\s+\(Windows GUI\)') {
    throw 'pickpick.exe must use the Windows GUI subsystem'
}
$appImports = readImage '/dependents' $Exe
$bridgeImports = readImage '/dependents' $bridge
$bridgeExports = readImage '/exports' $bridge
if ($appImports -notmatch 'pickpick_bridge\.dll' -or $appImports -notmatch 'VCRUNTIME140\.dll' -or
    $bridgeImports -notmatch 'CONCRT140\.dll' -or $bridgeExports -notmatch 'pickpick_analyze_start' -or
    $bridgeExports -notmatch 'pickpickAnalysisFingerprint' -or $bridgeExports -notmatch 'pickpickAnalysisProgress' -or
    $bridgeExports -notmatch 'pickpick_analyze_poll' -or
    $bridgeExports -notmatch 'pickpick_raw_display_develop' -or $bridgeExports -notmatch 'pickpick_matcher_probe') {
    throw 'Invalid analysis bridge or MSVC runtime imports'
}
if (!(Select-String -LiteralPath "$NativeDir\build.ninja" -Pattern 'LINK_FLAGS = .*DELAYLOAD:cudart64_13\.dll' -Quiet) -or
    (readImage '/exports' $runtime) -notmatch 'cudaGetDeviceCount') { throw 'Missing CUDA runtime or delay-load option' }
New-Item -ItemType Directory -Path $Destination | Out-Null
$manifest = foreach ($source in $payload) {
    $copy = Copy-Item -LiteralPath $source -Destination $Destination -PassThru
    $digest = (Get-FileHash -LiteralPath $copy.FullName).Hash
    if ($digest -ne (Get-FileHash -LiteralPath $source).Hash) { throw "Copy mismatch: $source" }
    "$digest  $($copy.Name)"
}
$manifest | Set-Content -LiteralPath "$Destination\MANIFEST.sha256" -Encoding ASCII

# Inspect both the ordinary and delay-load import tables of every packaged PE.
# Windows system DLLs and API-set contracts are supplied by the operating system.
# No other dependency may resolve from the SDK, CUDA Toolkit or developer PATH.
$stage = (Resolve-Path -LiteralPath $Destination).Path
$pending = New-Object 'System.Collections.Generic.Queue[string]'
$seen = @{}
$pending.Enqueue('pickpick.exe')
# The RAW backend explicitly loads cudart and nvcuda; the latter is the optional
# NVIDIA display driver supplied by Windows, with the existing CPU fallback.
$pending.Enqueue('cudart64_13.dll')
foreach ($image in Get-ChildItem -LiteralPath $stage -File | Where-Object Extension -eq '.dll') {
    $pending.Enqueue($image.Name)
}
while ($pending.Count) {
    $name = $pending.Dequeue()
    if ($seen.ContainsKey($name)) { continue }
    $seen[$name] = $true
    $path = Join-Path $stage $name
    $imports = readImage '/dependents' $path
    # CUDA's hybrid loader can leave this directory empty even with /DELAYLOAD.
    # Inspect the actual PE, rather than inferring imports from linker flags.
    $headers = readImage '/headers' $path
    $delay = [regex]::Match($headers, '(?im)^\s*([0-9a-f]+)\s+\[\s*[0-9a-f]+\]\s+RVA \[size\] of Delay Import Directory\s*$')
    if (!$delay.Success -or ($delay.Groups[1].Value -ne '0' -and $imports -notmatch 'delay load dependencies')) {
        throw "Cannot inspect delay-load dependencies: $name"
    }
    Write-Output "$name delay import directory: $($delay.Groups[1].Value)"
    $dependencies = [regex]::Matches($imports, '(?im)^\s+([a-z0-9_.-]+\.dll)\s*$')
    if (!$dependencies.Count) { throw "Cannot inspect ordinary dependencies: $name" }
    foreach ($dependency in $dependencies) {
        $dll = $dependency.Groups[1].Value
        if (Test-Path -LiteralPath (Join-Path $stage $dll) -PathType Leaf) {
            Write-Output "$name -> $dll (stage)"
            $pending.Enqueue($dll)
        } elseif ($dll -match '^(api|ext)-ms-win-' -or
                  ($dll -notmatch '^(vcruntime|msvcp|msvcr|concrt|vcomp|ucrtbased|cudart|pickpick)' -and
                   (Test-Path -LiteralPath (Join-Path "$env:SystemRoot\System32" $dll) -PathType Leaf))) {
            Write-Output "$name -> $dll (Windows)"
        } else {
            throw "Unresolved packaged dependency: $name -> $dll"
        }
    }
}
Write-Output 'Explicit loads: cudart64_13.dll (stage), nvcuda.dll (optional NVIDIA Windows driver)'
Write-Output "Staged $Destination"
