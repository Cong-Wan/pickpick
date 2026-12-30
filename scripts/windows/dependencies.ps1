# version: 1.1
# author: wilbur
# decription: Validate one x64 dependency installation with SIMD and LibRaw identity and supply both build systems.

$opencv = "$DependencyRoot\opencv-4.14.0-msvc"
$libraw = "$DependencyRoot\libraw"
$env:PICKPICK_EXIV2_ROOT = "$DependencyRoot\exiv2-0.28.5-md"
$env:PICKPICK_LIBJPEG_LIB = "$opencv\x64\vc17\staticlib\libjpeg-turbo.lib"
$env:PICKPICK_LIBJPEG_SRC = "$DependencyRoot\jpeg"
$env:PICKPICK_LIBJPEG_INCLUDE = "$DependencyRoot\jpeg"
$env:PICKPICK_CUDART = "$CudaRoot\bin\x64\cudart64_13.dll"
$required = @(
    "$opencv\x64\vc17\staticlib\OpenCVConfig.cmake", "$opencv\x64\vc17\staticlib\opencv_core4140.lib",
    $env:PICKPICK_LIBJPEG_LIB, "$env:PICKPICK_LIBJPEG_SRC\jpeglib.h", "$env:PICKPICK_LIBJPEG_SRC\jmorecfg.h", "$env:PICKPICK_LIBJPEG_INCLUDE\jconfig.h", "$env:PICKPICK_LIBJPEG_INCLUDE\jconfigint.h",
    "$DependencyRoot\installed.sha256", "$DependencyRoot\recipe.txt",
    "$libraw\include\libraw\libraw.h", "$libraw\include\libraw\libraw_version.h", "$libraw\lib\libraw_static.lib",
    "$env:PICKPICK_EXIV2_ROOT\include\exiv2\exiv2.hpp", "$env:PICKPICK_EXIV2_ROOT\include\exiv2\exv_conf.h", "$env:PICKPICK_EXIV2_ROOT\lib\exiv2.lib",
    "$CudaRoot\bin\nvcc.exe", $env:PICKPICK_CUDART
)
$missing = $required | Where-Object { !(Test-Path -LiteralPath $_ -PathType Leaf) }
if ($missing) { throw "Need OpenCV 4.14.0, JPEG 3.1.2 SIMD, Exiv2 0.28.5, LibRaw 0.22.3, CUDA 13.5. Missing:`n$($missing -join "`n")" }
if (!(Select-String -LiteralPath "$env:PICKPICK_LIBJPEG_INCLUDE\jconfig.h" -Pattern '^#define LIBJPEG_TURBO_VERSION_NUMBER +3001002$' -Quiet)) { throw 'Expected libjpeg-turbo 3.1.2' }
if (!(Select-String -LiteralPath "$env:PICKPICK_LIBJPEG_INCLUDE\jconfig.h" -Pattern '^#define WITH_SIMD 1$' -Quiet) -or
    !(Select-String -LiteralPath "$env:PICKPICK_LIBJPEG_INCLUDE\jconfigint.h" -Pattern '^#define THREAD_LOCAL +__declspec\(thread\)\s*$' -Quiet)) { throw 'Expected NASM SIMD with MSVC thread-local dispatch' }
foreach ($part in 'MAJOR_VERSION 0','MINOR_VERSION 22','PATCH_VERSION 3') {
    if (!(Select-String -LiteralPath "$libraw\include\libraw\libraw_version.h" -Pattern "^#define LIBRAW_$part$" -Quiet)) { throw 'Expected LibRaw 0.22.3' }
}
$recipeInfo = "$DependencyRoot\recipe.txt"
$identity = @(Get-Content -LiteralPath $recipeInfo -Encoding UTF8)
if ($identity.Count -lt 3 -or $identity[0] -ne $recipeId -or $identity[1] -ne 'JPEG 3.1.2 NASM SIMD MSVC TLS' -or $identity[2] -notmatch '^NASM version ') {
    throw 'Dependency recipe mismatch. Use bootstrap.ps1 to build a fresh dependency root.'
}
$installed = @{}
foreach ($entry in Get-Content "$DependencyRoot\installed.sha256" -Encoding UTF8) {
    $digest, $relative = $entry -split '  ',2
    if (!$relative -or $installed.ContainsKey($relative) -or (Get-FileHash -LiteralPath "$DependencyRoot\$relative").Hash -ne $digest) { throw "Dependency mismatch: $relative" }
    $installed[$relative] = $true
}
foreach ($file in Get-ChildItem $opencv,$env:PICKPICK_EXIV2_ROOT,"$DependencyRoot\jpeg",$libraw,$recipeInfo -File -Recurse) {
    $relative = $file.FullName.Substring($DependencyRoot.Length+1)
    if (!$installed.ContainsKey($relative)) { throw "Missing dependency checksum: $relative" }
}
foreach ($tool in 'cmake','ninja','cl','cargo','rustc') { Get-Command $tool -CommandType Application -ErrorAction Stop | Select-Object -First 1 -ExpandProperty Source }
$rustVersion = invokeChecked rustc @('-Vv')
$rustVersion
if ($rustVersion -notcontains 'host: x86_64-pc-windows-msvc') { throw 'Expected x64 MSVC Rust toolchain' }
invokeChecked cargo @('-V')
$cudaVersion = invokeChecked "$CudaRoot\bin\nvcc.exe" @('--version')
$cudaVersion
if (!($cudaVersion -match 'release 13\.5,')) { throw 'Expected CUDA Toolkit 13.5 for the required native build' }
Write-Output "MSVC $env:VCToolsVersion SDK $env:WindowsSDKVersion"
