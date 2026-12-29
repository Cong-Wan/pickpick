# version: 1.1
# author: wilbur
# decription: Stage only the matched Release artifacts and their redistributable runtimes.

param([Parameter(Mandatory)][string]$Exe, [Parameter(Mandatory)][string]$NativeDir,
      [Parameter(Mandatory)][string]$Destination)
$ErrorActionPreference = 'Stop'
$bin = Split-Path $Exe
if ((Split-Path $bin -Leaf) -ne 'release' -or (Split-Path $Exe -Leaf) -ne 'pickpick.exe' -or
    !(Select-String -LiteralPath "$NativeDir\CMakeCache.txt" -Pattern '^CMAKE_BUILD_TYPE:[^=]+=Release$' -Quiet)) {
    throw 'Staging requires a Release EXE and Release native build'
}
if (Test-Path -LiteralPath $Destination) { throw "Stage already exists: $Destination" }
$bridge = "$NativeDir\pickpick_bridge.dll"
$runtime = "$bin\cudart64_13.dll"
foreach ($pair in @(@($bridge,"$bin\pickpick_bridge.dll"),@($runtime,$env:PICKPICK_CUDART))) {
    if ((Get-FileHash $pair[0]).Hash -ne (Get-FileHash $pair[1]).Hash) { throw "Mismatched DLL: $($pair[0])" }
}
function readImage($option, $file) {
    $details = & dumpbin.exe $option $file
    if ($LASTEXITCODE) { throw "dumpbin failed: $file" }
    $details -join "`n"
}
$appImports = readImage '/dependents' $Exe
$bridgeImports = readImage '/dependents' $bridge
if ($appImports -notmatch 'pickpick_bridge\.dll' -or $appImports -notmatch 'VCRUNTIME140\.dll' -or
    $bridgeImports -notmatch 'CONCRT140\.dll' -or (readImage '/exports' $bridge) -notmatch 'pickpick_analyze_start') {
    throw 'Invalid analysis bridge or MSVC runtime imports'
}
if (!(Select-String -LiteralPath "$NativeDir\build.ninja" -Pattern 'LINK_FLAGS = .*DELAYLOAD:cudart64_13\.dll' -Quiet) -or
    (readImage '/exports' $runtime) -notmatch 'cudaGetDeviceCount') { throw 'Missing CUDA runtime or delay-load option' }
$crt = Join-Path $env:VCToolsRedistDir 'x64\Microsoft.VC143.CRT'
$payload = @($Exe, $bridge, $runtime, "$PSScriptRoot\samples.txt",
    "$crt\vcruntime140.dll", "$crt\vcruntime140_1.dll", "$crt\msvcp140.dll", "$crt\concrt140.dll")
New-Item -ItemType Directory -Path $Destination | Out-Null
$manifest = foreach ($source in $payload) {
    $copy = Copy-Item -LiteralPath $source -Destination $Destination -PassThru
    $digest = (Get-FileHash -LiteralPath $copy.FullName).Hash
    if ($digest -ne (Get-FileHash -LiteralPath $source).Hash) { throw "Copy mismatch: $source" }
    "$digest  $($copy.Name)"
}
$manifest | Set-Content -LiteralPath "$Destination\MANIFEST.sha256" -Encoding ASCII
Write-Output "Staged $Destination"
