# version: 1.1
# author: wilbur
# decription: Check the native libraries and cross-process analysis history using generated samples.

param([ValidateSet('Release','Debug')][string]$Configuration='Release',
      [string]$DependencyRoot, [string]$BuildRoot, [string]$RustBin, [string]$CudaRoot,
      [ValidateSet('x86_64-pc-windows-msvc')][string]$Target, [switch]$ShellCopies)
. "$PSScriptRoot\environment.ps1"
. "$PSScriptRoot\dependencies.ps1"
$native = "$outputRoot\native\$Configuration"
$env:PICKPICK_BRIDGE_DIR = $native
$artifact = Get-Content -Encoding UTF8 "$logs\cargo-$Configuration.jsonl" | ForEach-Object { $_ | ConvertFrom-Json } |
    Where-Object { $_.reason -eq 'compiler-artifact' -and $_.target.name -eq 'pickpick' -and $_.executable }
if (@($artifact).Count -ne 1 -or !(Test-Path -LiteralPath $artifact.executable -PathType Leaf)) { throw 'Build the workspace before verification' }
$bin = Split-Path $artifact.executable
if ((Get-FileHash "$bin\pickpick_bridge.dll").Hash -ne (Get-FileHash "$native\pickpick_bridge.dll").Hash) { throw 'Stale bridge DLL' }
if ((Get-FileHash "$bin\cudart64_13.dll").Hash -ne (Get-FileHash $env:PICKPICK_CUDART).Hash) { throw 'Stale CUDA runtime DLL' }
invokeChecked "$native\similarityCore\clusteringCheck.exe" @()
invokeChecked "$native\rawDevelopCheck.exe" @() | Tee-Object "$logs\raw-$Configuration.log"
$abi = invokeChecked "$native\abiCheck.exe" @() | Tee-Object "$logs\abi-$Configuration.log"
$abi
$fixtures = @($abi | Where-Object { $_.StartsWith("$repoRoot\.tmp\abiCheck-") })
if ($fixtures.Count -ne 1) { throw 'Expected an isolated ABI fixture directory' }
$album = Join-Path $fixtures[0] 'album'
New-Item -ItemType Directory -Path $album | Out-Null
foreach ($name in 'a','b') { Copy-Item -LiteralPath "$($fixtures[0])\large.jpg" -Destination "$album\$name.jpg" }
$result = invokeChecked "$native\folderCheck.exe" @($album) | Tee-Object "$logs\folder-$Configuration.log"
$result
if (!($result -match 'a b |b a ')) { throw 'Expected a group containing both copies' }
$historyArgs = @('run','--locked','--offline','--manifest-path',"$platformRoot\Cargo.toml",'-p','pickpick-ui','--example','analysisHistoryCheck')
if ($Configuration -eq 'Release') { $historyArgs += '--release' }
if ($Target) { $historyArgs += @('--target',$Target) }
$env:PATH = "$bin;$env:PATH"
invokeChecked cargo ($historyArgs + @('--',"$($fixtures[0])\large.jpg")) | Tee-Object "$logs\history-$Configuration.log"
if ($ShellCopies) {
    invokeChecked "$bin\trash_drill.exe" @('--shell')
}
