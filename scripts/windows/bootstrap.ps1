# version: 1.0
# author: wilbur
# decription: Verify local archives and build the Windows dependency cache offline.

param([switch]$Offline, [string]$CacheRoot, [string]$DependencyRoot,
      [string]$BuildRoot, [string]$RustBin, [string]$CudaRoot)
. "$PSScriptRoot\environment.ps1"
if ($CacheRoot) {
    $archives = foreach ($entry in Get-Content $manifest) {
        $digest, $name = $entry -split '  '
        $archive = Join-Path $CacheRoot $name
        if (!(Test-Path -LiteralPath $archive) -or (Get-FileHash $archive).Hash -ne $digest) {
            throw "Missing or incorrect $archive (expected SHA-256 $digest)"
        }
        (Resolve-Path $archive).Path
    }
    $src = "$DependencyRoot\src"
    if (Test-Path $DependencyRoot) { throw "Use a fresh dependency root: $DependencyRoot" }
    New-Item -ItemType Directory -Path $src | Out-Null
    foreach ($archive in $archives) { invokeChecked "$env:SystemRoot\System32\tar.exe" @('-xzf',$archive,'-C',$src) }
    $cv = "$DependencyRoot\opencv-4.14.0-msvc"
    $exiv = "$DependencyRoot\exiv2-0.28.5-md"
    $common = @('-G','Ninja','-DCMAKE_C_COMPILER=cl','-DCMAKE_CXX_COMPILER=cl','-DCMAKE_BUILD_TYPE=Release','-DBUILD_SHARED_LIBS=OFF','-DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreadedDLL')
    $cvOptions = @('-DBUILD_LIST=core,imgproc,imgcodecs,features2d,calib3d','-DOPENCV_DOWNLOAD_TRIES_LIST=0')
    foreach ($option in 'BUILD_WITH_STATIC_CRT ENABLE_LIBJPEG_TURBO_SIMD BUILD_TESTS BUILD_PERF_TESTS BUILD_EXAMPLES BUILD_opencv_apps BUILD_DOCS BUILD_JAVA BUILD_opencv_python3 BUILD_opencv_python2 BUILD_opencv_gapi WITH_PROTOBUF WITH_ADE WITH_CUDA WITH_OPENCL WITH_FFMPEG WITH_IPP WITH_MSMF WITH_DSHOW BUILD_opencv_world OPENCV_ENABLE_NONFREE'.Split(' ')) {
        $cvOptions += "-D$option=OFF"
    }
    invokeChecked cmake ($common + $cvOptions + @('-S',"$src\opencv-4.14.0",'-B',"$src\cv","-DCMAKE_INSTALL_PREFIX=$cv"))
    invokeChecked cmake @('--build',"$src\cv",'--target','install','--parallel','12')
    New-Item -ItemType Directory -Path "$DependencyRoot\jpeg" | Out-Null
    Copy-Item "$src\opencv-4.14.0\3rdparty\libjpeg-turbo\src\*.h","$src\cv\3rdparty\libjpeg-turbo\*.h" "$DependencyRoot\jpeg"
    $exivOptions = @('-DEXIV2_ENABLE_DYNAMIC_RUNTIME=ON')
    foreach ($option in 'ENABLE_XMP ENABLE_PNG ENABLE_NLS ENABLE_LENSDATA ENABLE_WEBREADY ENABLE_CURL ENABLE_BMFF ENABLE_BROTLI ENABLE_VIDEO ENABLE_INIH BUILD_SAMPLES BUILD_EXIV2_COMMAND BUILD_UNIT_TESTS BUILD_DOC'.Split(' ')) {
        $exivOptions += "-DEXIV2_$option=OFF"
    }
    invokeChecked cmake ($common + $exivOptions + @('-S',"$src\exiv2-0.28.5",'-B',"$src\exiv","-DCMAKE_INSTALL_PREFIX=$exiv"))
    invokeChecked cmake @('--build',"$src\exiv",'--target','install','--parallel','12')
    $raw = "$src\LibRaw-0.21.4"
    New-Item -ItemType Directory -Force -Path "$raw\object","$raw\lib","$DependencyRoot\libraw\include\libraw","$DependencyRoot\libraw\lib" | Out-Null
    Push-Location $raw
    try { invokeChecked nmake @('/nologo','-f','Makefile.msvc','lib\libraw_static.lib') } finally { Pop-Location }
    Copy-Item "$raw\libraw\*.h" "$DependencyRoot\libraw\include\libraw"
    Copy-Item "$raw\lib\libraw_static.lib" "$DependencyRoot\libraw\lib"
    Get-ChildItem $cv,$exiv,"$DependencyRoot\jpeg","$DependencyRoot\libraw" -File -Recurse | Get-FileHash | ForEach-Object {
        "$($_.Hash)  $($_.Path.Substring($DependencyRoot.Length+1))"
    } | Set-Content "$DependencyRoot\installed.sha256" -Encoding UTF8
}
. "$PSScriptRoot\dependencies.ps1"
Write-Output "Dependencies verified: $DependencyRoot"
