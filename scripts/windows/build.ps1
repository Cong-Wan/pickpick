# version: 1.1
# author: wilbur
# decription: Build native targets and the locked Cargo workspace, then stage two-component app versions.

param([ValidateSet('Release','Debug')][string]$Configuration='Release',
      [string]$DependencyRoot, [string]$BuildRoot, [string]$RustBin, [string]$CudaRoot,
      [ValidateSet('x86_64-pc-windows-msvc')][string]$Target, [switch]$Stage)
. "$PSScriptRoot\environment.ps1"
. "$PSScriptRoot\dependencies.ps1"
invokeChecked cmake @('-Dplatform=windows','-P',"$repoRoot\scripts\shared\checkLayout.cmake")
if ($Stage -and $Configuration -ne 'Release') { throw 'Only Release can be staged' }
$native = "$outputRoot\native\$Configuration"
$env:PICKPICK_BRIDGE_DIR = $native
$configure = @('-G','Ninja','-S',$nativeSource,'-B',$native,"-DCMAKE_BUILD_TYPE=$Configuration",
    '-DCMAKE_CXX_COMPILER=cl',"-DCMAKE_CUDA_COMPILER=$CudaRoot\bin\nvcc.exe","-DCUDAToolkit_ROOT=$CudaRoot",
    "-DPICKPICK_CORE_ROOT=$coreRoot","-DPICKPICK_OPENCV_WIN=$opencv","-DPICKPICK_LIBRAW_ROOT=$libraw",
    "-DPICKPICK_LIBJPEG_SRC=$env:PICKPICK_LIBJPEG_SRC","-DPICKPICK_LIBJPEG_INCLUDE=$env:PICKPICK_LIBJPEG_INCLUDE",
    "-DPICKPICK_LIBJPEG_LIB=$env:PICKPICK_LIBJPEG_LIB")
invokeChecked cmake $configure | Tee-Object "$logs\configure-$Configuration.log"
invokeChecked cmake @('--build',$native,'--parallel','8') | Tee-Object "$logs\native-$Configuration.log"
$common = @('--locked','--offline','--manifest-path',"$platformRoot\Cargo.toml")
$metadata = invokeChecked cargo (@('metadata','--format-version','1','--no-deps') + $common) | ConvertFrom-Json
if ($metadata.workspace_members.Count -ne 6 -or $metadata.workspace_root -ne $platformRoot) { throw 'Unexpected Cargo workspace' }
foreach ($package in $metadata.packages) {
    if ($package.manifest_path -ne "$platformRoot\crates\$($package.name)\Cargo.toml") { throw "Unexpected manifest: $($package.manifest_path)" }
}
$flags = @('build','--workspace','--message-format=json-render-diagnostics') + $common
if ($Configuration -eq 'Release') { $flags += '--release' }
if ($Target) { $flags += @('--target',$Target) }
$messages = invokeChecked cargo $flags
[IO.File]::WriteAllLines("$logs\cargo-$Configuration.jsonl", [string[]]$messages, [Text.UTF8Encoding]::new($false))
$app = @($messages | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.reason -eq 'compiler-artifact' -and $_.target.name -eq 'pickpick' -and $_.executable })
if ($app.Count -ne 1) { throw 'Expected one pickpick executable' }
$exe = $app[0].executable
$bin = Split-Path $exe
foreach ($file in "$native\pickpick_bridge.dll", $env:PICKPICK_CUDART) {
    $to = Join-Path $bin (Split-Path $file -Leaf)
    Copy-Item -LiteralPath $file -Destination $to -Force
    if ((Get-FileHash $to).Hash -ne (Get-FileHash $file).Hash) { throw "DLL mismatch: $to" }
}
Write-Output "Built $exe"
if ($Stage) {
    $version = ($metadata.packages | Where-Object name -eq 'pickpick-app').version
    if ($version -match '^(\d+\.\d+)\.0$') { $version = $Matches[1] } else { throw 'App version must use two components with zero patch' }
    & "$platformRoot\pack\stage-package.ps1" -Exe $exe -NativeDir $native -Destination "$outputRoot\stage\$version"
    invokeChecked cmake @('-Dplatform=windows',"-Dstage=$outputRoot\stage\$version",'-P',"$repoRoot\scripts\shared\checkLayout.cmake")
}
