# version: 1.0
# author: wilbur
# decription: Validate one x64 dependency installation and supply both build systems.

$opencv = "$DependencyRoot\opencv-4.14.0-msvc"
$libraw = "$DependencyRoot\libraw"
$env:PICKPICK_EXIV2_ROOT = "$DependencyRoot\exiv2-0.28.5-md"
$env:PICKPICK_LIBJPEG_LIB = "$opencv\x64\vc17\staticlib\libjpeg-turbo.lib"
$env:PICKPICK_LIBJPEG_SRC = "$DependencyRoot\jpeg"
$env:PICKPICK_LIBJPEG_INCLUDE = "$DependencyRoot\jpeg"
if (!(Test-Path "$DependencyRoot\jpeg")) {
    $env:PICKPICK_LIBJPEG_SRC = "$DependencyRoot\opencv-4.14.0\3rdparty\libjpeg-turbo\src"
    $env:PICKPICK_LIBJPEG_INCLUDE = "$DependencyRoot\opencv-4.14.0-msvc-final-build\3rdparty\libjpeg-turbo"
}
$env:PICKPICK_CUDART = "$CudaRoot\bin\x64\cudart64_13.dll"
$required = @(
    "$opencv\x64\vc17\staticlib\OpenCVConfig.cmake", "$opencv\x64\vc17\staticlib\opencv_core4140.lib",
    $env:PICKPICK_LIBJPEG_LIB, "$env:PICKPICK_LIBJPEG_SRC\jpeglib.h", "$env:PICKPICK_LIBJPEG_SRC\jmorecfg.h", "$env:PICKPICK_LIBJPEG_INCLUDE\jconfig.h",
    "$libraw\include\libraw\libraw.h", "$libraw\include\libraw\libraw_version.h", "$libraw\lib\libraw_static.lib",
    "$env:PICKPICK_EXIV2_ROOT\include\exiv2\exiv2.hpp", "$env:PICKPICK_EXIV2_ROOT\include\exiv2\exv_conf.h", "$env:PICKPICK_EXIV2_ROOT\lib\exiv2.lib",
    "$CudaRoot\bin\nvcc.exe", $env:PICKPICK_CUDART
)
$missing = $required | Where-Object { !(Test-Path -LiteralPath $_ -PathType Leaf) }
if ($missing) { throw "Need OpenCV 4.14.0, JPEG 3.1.2, Exiv2 0.28.5, LibRaw 0.21.4, CUDA 13.5. Missing:`n$($missing -join "`n")" }
if (!(Select-String -LiteralPath "$env:PICKPICK_LIBJPEG_INCLUDE\jconfig.h" -Pattern '^#define LIBJPEG_TURBO_VERSION_NUMBER +3001002$' -Quiet)) { throw 'Expected libjpeg-turbo 3.1.2' }
foreach ($part in 'MAJOR_VERSION 0','MINOR_VERSION 21','PATCH_VERSION 4') {
    if (!(Select-String -LiteralPath "$libraw\include\libraw\libraw_version.h" -Pattern "^#define LIBRAW_$part$" -Quiet)) { throw 'Expected LibRaw 0.21.4' }
}
if (Test-Path "$DependencyRoot\installed.sha256") {
    foreach ($entry in Get-Content "$DependencyRoot\installed.sha256" -Encoding UTF8) {
        $digest, $relative = $entry -split '  ',2
        if ((Get-FileHash -LiteralPath "$DependencyRoot\$relative").Hash -ne $digest) { throw "Dependency mismatch: $relative" }
    }
} elseif ((Get-FileHash "$env:PICKPICK_EXIV2_ROOT\lib\exiv2.lib").Hash -ne '32acf6fb4913da5a46055afc6725b33a01447988c0ce50da037d72b67a34f783' -or
          (Get-FileHash "$env:PICKPICK_EXIV2_ROOT\include\exiv2\exv_conf.h").Hash -ne '74ed9c511fae13df532a416b8080b068ea521194015dd715948d32e7e57799d2') {
    throw 'Unverified Exiv2 headers or archive. Use bootstrap.ps1 -CacheRoot to generate installed.sha256.'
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
