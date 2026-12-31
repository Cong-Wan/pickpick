# version: 1.0
# author: wilbur
# decription: 校验暂存包并生成带许可声明的独立 ZIP 和中文安装向导

param([Parameter(Mandatory)][string]$Stage,
      [Parameter(Mandatory)][string]$LicenseRoot,
      [Parameter(Mandatory)][string]$Destination)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$stagePath = (Resolve-Path -LiteralPath $Stage).Path
$licenses = (Resolve-Path -LiteralPath $LicenseRoot).Path
$icon = (Resolve-Path -LiteralPath "$PSScriptRoot\..\resources\appIcon.ico").Path
$compiler = "$env:SystemRoot\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
& cmake -Dplatform=windows "-Dstage=$stagePath" -P "$PSScriptRoot\..\..\..\scripts\shared\checkLayout.cmake"
if ($LASTEXITCODE) { throw 'Invalid stage' }
foreach ($name in 'THIRD-PARTY.txt','Rust-crates.txt','NVIDIA-CUDA-EULA.txt','OpenCV','LibRaw-0.22.3','exiv2-0.28.5','Rust') {
    if (!(Test-Path -LiteralPath "$licenses\$name")) { throw "Missing license: $name" }
}
$info = (Get-Item -LiteralPath "$stagePath\pickpick.exe").VersionInfo
$version = $info.ProductVersion
if ($version -cnotmatch '^V\d+\.\d+$' -or $info.FileVersion -notmatch '^\d+\.\d+\.0\.0$') {
    throw 'App version must use two components with zero patch and no suffix'
}
$folder = (New-Item -ItemType Directory -Path $Destination).FullName
$base = "pickpick-windows-$($version.ToLowerInvariant())-x64"
$zip = "$folder\$base.zip"
$exe = "$folder\$base.exe"
$encoding = [Text.UTF8Encoding]::new($false)
$manifest = [Collections.Generic.List[string]]::new()
$archive = [IO.Compression.ZipFile]::Open($zip, [IO.Compression.ZipArchiveMode]::Create)
try {
    foreach ($source in @($stagePath,$licenses)) {
        foreach ($file in Get-ChildItem -LiteralPath $source -Recurse -File | Sort-Object FullName) {
            $name = $file.FullName.Substring($source.Length + 1).Replace('\','/')
            if ($source -eq $stagePath -and $name -eq 'MANIFEST.sha256') { continue }
            if ($source -eq $licenses) { $name = "licenses/$name" }
            if ($name -eq 'licenses/THIRD-PARTY.txt') {
                $notice = [IO.File]::ReadAllText($file.FullName) -replace '^pickpick Windows V[\d.]+ x64',"pickpick Windows $version x64"
                $bytes = $encoding.GetBytes($notice)
                $stream = $archive.CreateEntry($name).Open()
                try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
                $memory = [IO.MemoryStream]::new($bytes)
                try { $digest = (Get-FileHash -InputStream $memory).Hash } finally { $memory.Dispose() }
            } else {
                $digest = (Get-FileHash -LiteralPath $file.FullName).Hash
                [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, $file.FullName, $name) | Out-Null
            }
            $manifest.Add("$digest  $name")
        }
    }
    $writer = [IO.StreamWriter]::new($archive.CreateEntry('MANIFEST.sha256').Open(), $encoding)
    try { foreach ($line in $manifest) { $writer.WriteLine($line) } } finally { $writer.Dispose() }
} finally { $archive.Dispose() }
$sourcePath = Join-Path (New-Item -ItemType Directory -Path "$folder\build").FullName 'setup.cs'
$code = [IO.File]::ReadAllText("$PSScriptRoot\setup.cs").Replace('@fileVersion@',$info.FileVersion).Replace('@version@',$version)
[IO.File]::WriteAllText($sourcePath, $code, $encoding)
& $compiler /nologo /target:winexe /platform:x64 /optimize+ /codepage:65001 /warnaserror+ `
    /reference:System.IO.Compression.dll /reference:System.IO.Compression.FileSystem.dll `
    /reference:System.Windows.Forms.dll /reference:System.Drawing.dll /reference:Microsoft.CSharp.dll `
    "/win32manifest:$PSScriptRoot\setup.manifest" "/win32icon:$icon" "/resource:$zip,payload.zip" "/out:$exe" $sourcePath
if ($LASTEXITCODE) { throw 'Installer compilation failed' }
foreach ($file in @($exe,$zip)) {
    "$((Get-FileHash -LiteralPath $file).Hash)  $([IO.Path]::GetFileName($file))" | Tee-Object -Variable checksum
    Add-Content -LiteralPath "$folder\SHA256SUMS.txt" -Encoding ASCII -Value $checksum
}
