# version: 1.4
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
    $archives = foreach ($entry in Get-Content -LiteralPath $manifest) {
        $digest, $name = $entry -split '  '
        $archive = Join-Path $CacheRoot $name
        if (!(Test-Path -LiteralPath $archive) -or (Get-FileHash -LiteralPath $archive).Hash -ne $digest) {
            throw "Missing or incorrect $archive (expected SHA-256 $digest)"
        }
        (Resolve-Path -LiteralPath $archive).Path
    }
    if (Test-Path -LiteralPath $DependencyRoot) { throw "Use a fresh dependency root: $DependencyRoot" }
    $patternChars = '[\[\]\*\?]'
    $src = joinDirectoryPath $DependencyRoot 'src'
    if ($DependencyRoot -match $patternChars) {
        if ($buildPath -match $patternChars) { throw "BuildRoot must not contain wildcard characters: $buildPath" }
        $staging = joinDirectoryPath $buildPath "deps-staging\$recipeId-$([guid]::NewGuid().ToString('N'))"
        $src = joinDirectoryPath $staging 'src'
    }
    [IO.Directory]::CreateDirectory($src) | Out-Null
    foreach ($archive in $archives) { invokeChecked "$env:SystemRoot\System32\tar.exe" @('-xzf',$archive,'-C',$src) }
    $cv = joinDirectoryPath $DependencyRoot 'opencv-4.14.0-msvc'
    $exiv = joinDirectoryPath $DependencyRoot 'exiv2-0.28.5-md'
    $jpeg = joinDirectoryPath $DependencyRoot 'jpeg'
    $libraw = joinDirectoryPath $DependencyRoot 'libraw'
    $recipeInfo = joinDirectoryPath $DependencyRoot 'recipe.txt'
    $installedInfo = joinDirectoryPath $DependencyRoot 'installed.sha256'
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
    [IO.Directory]::CreateDirectory($jpeg) | Out-Null
    foreach ($headerDir in "$src\opencv-4.14.0\3rdparty\libjpeg-turbo\src","$src\cv\3rdparty\libjpeg-turbo") {
        foreach ($header in Get-ChildItem -LiteralPath $headerDir -Filter '*.h' -File) {
            [IO.File]::Copy($header.FullName, (joinDirectoryPath $jpeg $header.Name), $true)
        }
    }
    $opencvModules = joinDirectoryPath $cv 'x64\vc17\staticlib\OpenCVModules.cmake'
    $opencvModulesRelease = joinDirectoryPath $cv 'x64\vc17\staticlib\OpenCVModules-release.cmake'
    if (!(Test-Path -LiteralPath $opencvModules -PathType Leaf)) { throw "Missing OpenCV module configuration: $opencvModules" }
    if (!(Test-Path -LiteralPath $opencvModulesRelease -PathType Leaf)) { throw "Missing OpenCV release module configuration: $opencvModulesRelease" }
    $modulesText = [IO.File]::ReadAllText($opencvModules)
    if ([regex]::Matches($modulesText, '(?i)file\s*\(\s*GLOB').Count -ne 1) { throw 'Unexpected OpenCVModules GLOB configuration' }
    $modulesNewline = if ($modulesText.Contains("`r`n")) { "`r`n" } else { "`n" }
    $oldModulesBlock = @(
        '# Load information for each installed configuration.',
        'file(GLOB _cmake_config_files "${CMAKE_CURRENT_LIST_DIR}/OpenCVModules-*.cmake")',
        'foreach(_cmake_config_file IN LISTS _cmake_config_files)',
        '  include("${_cmake_config_file}")',
        'endforeach()',
        'unset(_cmake_config_file)',
        'unset(_cmake_config_files)'
    ) -join $modulesNewline
    $oldModulesBlock += $modulesNewline
    if ([regex]::Matches($modulesText, [regex]::Escape($oldModulesBlock)).Count -ne 1) { throw 'Unexpected OpenCVModules configuration template' }
    $newModulesBlock = @(
        '# Load information for the locked release configuration.',
        'if(NOT EXISTS "${CMAKE_CURRENT_LIST_DIR}/OpenCVModules-release.cmake")',
        '  message(FATAL_ERROR "Missing OpenCV release configuration: ${CMAKE_CURRENT_LIST_DIR}/OpenCVModules-release.cmake")',
        'endif()',
        'include("${CMAKE_CURRENT_LIST_DIR}/OpenCVModules-release.cmake")'
    ) -join $modulesNewline
    $newModulesBlock += $modulesNewline
    $patchedModules = $modulesText.Replace($oldModulesBlock, $newModulesBlock)
    if ($patchedModules -match 'OpenCVModules-\*\.cmake' -or !$patchedModules.Contains('OpenCVModules-release.cmake')) { throw 'Unexpected OpenCVModules configuration after patch' }
    [IO.File]::WriteAllText($opencvModules, $patchedModules, [Text.UTF8Encoding]::new($false))
    $exivOptions = @('-DEXIV2_ENABLE_DYNAMIC_RUNTIME=ON')
    foreach ($option in 'ENABLE_XMP ENABLE_PNG ENABLE_NLS ENABLE_LENSDATA ENABLE_WEBREADY ENABLE_CURL ENABLE_BMFF ENABLE_BROTLI ENABLE_VIDEO ENABLE_INIH BUILD_SAMPLES BUILD_EXIV2_COMMAND BUILD_UNIT_TESTS BUILD_DOC'.Split(' ')) {
        $exivOptions += "-DEXIV2_$option=OFF"
    }
    invokeChecked cmake ($common + $exivOptions + @('-S',"$src\exiv2-0.28.5",'-B',"$src\exiv","-DCMAKE_INSTALL_PREFIX=$exiv"))
    invokeChecked cmake @('--build',"$src\exiv",'--target','install','--parallel','12')
    $raw = "$src\LibRaw-0.22.3"
    $librawInclude = joinDirectoryPath $libraw 'include\libraw'
    $librawLib = joinDirectoryPath $libraw 'lib'
    foreach ($dir in "$raw\object","$raw\lib",$librawInclude,$librawLib) { [IO.Directory]::CreateDirectory($dir) | Out-Null }
    Push-Location -LiteralPath $raw
    try { invokeChecked nmake @('/nologo','-f','Makefile.msvc','lib\libraw_static.lib') } finally { Pop-Location }
    foreach ($header in Get-ChildItem -LiteralPath "$raw\libraw" -Filter '*.h' -File) {
        [IO.File]::Copy($header.FullName, (joinDirectoryPath $librawInclude $header.Name), $true)
    }
    [IO.File]::Copy("$raw\lib\libraw_static.lib", (joinDirectoryPath $librawLib 'libraw_static.lib'), $true)
    @($recipeId, 'JPEG 3.1.2 NASM SIMD MSVC TLS', $nasmVersion) | Set-Content -LiteralPath $recipeInfo -Encoding UTF8
    $manifestLines = foreach ($file in Get-ChildItem -LiteralPath $cv,$exiv,$jpeg,$libraw,$recipeInfo -File -Recurse -Force) {
        "$((Get-FileHash -LiteralPath $file.FullName).Hash)  $(getRelativePath $file.FullName $DependencyRoot)"
    }
    $manifestLines | Set-Content -LiteralPath $installedInfo -Encoding UTF8
}
. "$PSScriptRoot\dependencies.ps1"
Write-Output "Dependencies verified: $DependencyRoot"
