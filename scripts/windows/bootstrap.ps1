# version: 1.2
# author: wilbur
# decription: Build validated Windows dependencies with LibRaw 0.22.3 and JPEG SIMD from local archives.

param([switch]$Offline, [string]$CacheRoot, [string]$DependencyRoot,
      [string]$BuildRoot, [string]$RustBin, [string]$CudaRoot)
. "$PSScriptRoot\environment.ps1"
if (!$CacheRoot -and !(Test-Path -LiteralPath $DependencyRoot)) {
    $CacheRoot = Split-Path -LiteralPath $manifest
}
if ($CacheRoot) {
    $nasm = Get-Command nasm -CommandType Application -ErrorAction Stop | Select-Object -First 1 -ExpandProperty Source
    $nasmVersion = invokeChecked $nasm @('-v')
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
    # The bundled JPEG dispatcher uses mutable per-thread CPU capability state.
    # OpenCV 4.14.0 disables TLS; restore it for both static Windows consumers.
    $jpegRecipe = "$src\opencv-4.14.0\3rdparty\libjpeg-turbo\CMakeLists.txt"
    $jpegText = [IO.File]::ReadAllText($jpegRecipe)
    $oldTls = 'set(THREAD_LOCAL "")  # WITH_TURBOJPEG is not used'
    if ([regex]::Matches($jpegText, [regex]::Escape($oldTls)).Count -ne 1) { throw 'Unexpected libjpeg-turbo TLS configuration' }
    [IO.File]::WriteAllText($jpegRecipe, $jpegText.Replace($oldTls, 'set(THREAD_LOCAL "__declspec(thread)")'), [Text.UTF8Encoding]::new($false))
    # NASM cannot consume CMake's MSVC_RUNTIME_LIBRARY property. The C
    # dispatcher in the same object target still needs the dynamic CRT.
    $simdRecipe = "$src\opencv-4.14.0\3rdparty\libjpeg-turbo\simd\CMakeLists.txt"
    $simdText = [IO.File]::ReadAllText($simdRecipe)
    $oldSimd = '  add_library(simd OBJECT ${SIMD_SOURCES} ${CPU_TYPE}/jsimd.c)'
    $newSimd = $oldSimd + "`n" + '  if(MSVC)' + "`n" + '    set_property(TARGET simd PROPERTY MSVC_RUNTIME_LIBRARY "")' + "`n" + '    target_compile_options(simd PRIVATE $<$<COMPILE_LANGUAGE:C>:/MD>)' + "`n" + '  endif()'
    if ([regex]::Matches($simdText, [regex]::Escape($oldSimd)).Count -ne 1) { throw 'Unexpected libjpeg-turbo SIMD target' }
    [IO.File]::WriteAllText($simdRecipe, $simdText.Replace($oldSimd, $newSimd), [Text.UTF8Encoding]::new($false))
    $cvOptions = @('-DBUILD_LIST=core,imgproc,imgcodecs,features2d,calib3d','-DOPENCV_DOWNLOAD_TRIES_LIST=0',
        '-DENABLE_LIBJPEG_TURBO_SIMD=ON','-DREQUIRE_SIMD=ON',"-DCMAKE_ASM_NASM_COMPILER=$nasm")
    foreach ($option in 'BUILD_WITH_STATIC_CRT BUILD_TESTS BUILD_PERF_TESTS BUILD_EXAMPLES BUILD_opencv_apps BUILD_DOCS BUILD_JAVA BUILD_opencv_python3 BUILD_opencv_python2 BUILD_opencv_gapi WITH_PROTOBUF WITH_ADE WITH_CUDA WITH_OPENCL WITH_FFMPEG WITH_IPP WITH_MSMF WITH_DSHOW BUILD_opencv_world OPENCV_ENABLE_NONFREE'.Split(' ')) {
        $cvOptions += "-D$option=OFF"
    }
    invokeChecked cmake ($common + $cvOptions + @('-S',"$src\opencv-4.14.0",'-B',"$src\cv","-DCMAKE_INSTALL_PREFIX=$cv"))
    $jpegConfig = "$src\cv\3rdparty\libjpeg-turbo"
    if (!(Select-String -LiteralPath "$jpegConfig\jconfig.h" -Pattern '^#define WITH_SIMD 1$' -Quiet) -or
        !(Select-String -LiteralPath "$jpegConfig\jconfigint.h" -Pattern '^#define THREAD_LOCAL +__declspec\(thread\)\s*$' -Quiet)) {
        throw 'libjpeg-turbo requires NASM SIMD and MSVC thread-local dispatch'
    }
    invokeChecked cmake @('--build',"$src\cv",'--target','install','--parallel','12')
    New-Item -ItemType Directory -Path "$DependencyRoot\jpeg" | Out-Null
    Copy-Item "$src\opencv-4.14.0\3rdparty\libjpeg-turbo\src\*.h","$src\cv\3rdparty\libjpeg-turbo\*.h" "$DependencyRoot\jpeg"
    $exivOptions = @('-DEXIV2_ENABLE_DYNAMIC_RUNTIME=ON')
    foreach ($option in 'ENABLE_XMP ENABLE_PNG ENABLE_NLS ENABLE_LENSDATA ENABLE_WEBREADY ENABLE_CURL ENABLE_BMFF ENABLE_BROTLI ENABLE_VIDEO ENABLE_INIH BUILD_SAMPLES BUILD_EXIV2_COMMAND BUILD_UNIT_TESTS BUILD_DOC'.Split(' ')) {
        $exivOptions += "-DEXIV2_$option=OFF"
    }
    invokeChecked cmake ($common + $exivOptions + @('-S',"$src\exiv2-0.28.5",'-B',"$src\exiv","-DCMAKE_INSTALL_PREFIX=$exiv"))
    invokeChecked cmake @('--build',"$src\exiv",'--target','install','--parallel','12')
    $raw = "$src\LibRaw-0.22.3"
    New-Item -ItemType Directory -Force -Path "$raw\object","$raw\lib","$DependencyRoot\libraw\include\libraw","$DependencyRoot\libraw\lib" | Out-Null
    Push-Location $raw
    try { invokeChecked nmake @('/nologo','-f','Makefile.msvc','lib\libraw_static.lib') } finally { Pop-Location }
    Copy-Item "$raw\libraw\*.h" "$DependencyRoot\libraw\include\libraw"
    Copy-Item "$raw\lib\libraw_static.lib" "$DependencyRoot\libraw\lib"
    $recipeInfo = "$DependencyRoot\recipe.txt"
    @($recipeId, 'JPEG 3.1.2 NASM SIMD MSVC TLS', $nasmVersion) | Set-Content -LiteralPath $recipeInfo -Encoding UTF8
    Get-ChildItem $cv,$exiv,"$DependencyRoot\jpeg","$DependencyRoot\libraw",$recipeInfo -File -Recurse | Get-FileHash | ForEach-Object {
        "$($_.Hash)  $($_.Path.Substring($DependencyRoot.Length+1))"
    } | Set-Content "$DependencyRoot\installed.sha256" -Encoding UTF8
}
. "$PSScriptRoot\dependencies.ps1"
Write-Output "Dependencies verified: $DependencyRoot"
