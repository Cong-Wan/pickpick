# Windows x64 离线依赖

在仓库的 `third_party/windows/` 下保留 [sources.sha256](sources.sha256) 列出的三个源包 `opencv-4.14.0.tar.gz`、`exiv2-0.28.5.tar.gz` 和 `LibRaw-0.22.3.tar.gz`。在仓库根目录运行 `./scripts/windows/bootstrap.ps1 -Offline`。首次运行时，脚本逐个校验 SHA-256，全部匹配后才解包，使用 VS 2022 x64 的动态 CRT 和 Release 静态库。引导脚本对已验证的 OpenCV 4.14.0 源码内置 JPEG 配置应用最小 TLS 修订，并要求 NASM SIMD。LibRaw 0.22.3 使用 GitHub 标签源包。旧归档和依赖目录可继续留存。完整参数以 [引导脚本](../../scripts/windows/bootstrap.ps1) 为准。为避免覆盖已有安装，冷构建使用新目录。默认按 x64、MSVC 工具版本、清单与配方摘要隔离。再次运行时校验已有安装。首次构建可传 `-CacheRoot <目录>` 指定其他源包目录，显式指定源包目录时安装目录必须尚不存在。使用 `-DependencyRoot <安装根>` 可更改安装位置。安装根内 `installed.sha256` 是按文件生成的完整安装清单，包含记录当前配方摘要与 NASM 版本的 `recipe.txt`，后续构建复核它们与 JPEG 生成配置。源包摘要与本机生成库的摘要用途不同。

| 来源和版本 | 许可证 | 关键配置与安装位置 |
| --- | --- | --- |
| [OpenCV 4.14.0](https://github.com/opencv/opencv/releases/tag/4.14.0) | Apache-2.0，其他组件见安装许可 | Ninja、`BUILD_WITH_STATIC_CRT=OFF`，core、imgproc、imgcodecs、features2d、calib3d、flann。关闭 IPP、CUDA、OpenCL、FFmpeg、G-API、ADE、protobuf。`opencv-4.14.0-msvc/include` 和 `x64/vc17/staticlib` |
| OpenCV 内含 libjpeg-turbo 3.1.2 | IJG、BSD、zlib，见上游 LICENSE.md | 启用 NASM SIMD，冷构建要求 NASM 可用。将内置 JPEG 的 `THREAD_LOCAL` 配置恢复为 MSVC `__declspec(thread)`，使静态链接模块内每个线程独立初始化 SIMD 能力。该修订位于引导脚本并计入配方摘要。`jpeg/` 合并源码头与生成头，静态库位于上述 staticlib |
| [Exiv2 v0.28.5](https://github.com/Exiv2/exiv2/releases/tag/v0.28.5) | GPL-2.0-or-later | `/MD`，关闭 XMP、PNG、NLS、BMFF、网络、命令行、示例和测试。`exiv2-0.28.5-md/include/exiv2`、`lib/exiv2.lib` |
| [LibRaw 0.22.3](https://github.com/LibRaw/LibRaw/releases/tag/0.22.3) | LGPL-2.1 或 CDDL-1.0 | 使用上游 `Makefile.msvc` 的 `lib\libraw_static.lib` 目标和 `/MD`，安装到 `libraw/include/libraw` 与 `libraw/lib` |

旧安装继续保留作标量 JPEG 与旧 RAW 独立对照。正式构建使用当前配方与完整安装清单。桥接 DLL 始终由本仓库新建的 CMake 目标提供。

## 开发工具和分发

- Rust 官方 `x86_64-pc-windows-msvc` 1.101.0，MIT 或 Apache-2.0。用 `-RustBin` 指定工具目录。Cargo 使用工作区锁文件和本地 registry 缓存。本机 `rustc.exe` SHA-256 为 `e2a1cbf58a95db9fbbcd7d5086fa993626f1abab4d882425b9a4bf023966c996`，`cargo.exe` 为 `1ccf05987b9f07a7d37bffb6815be61e2cc556c1e1f2c758fbb539b411013ffe`。未验证 rustup 重新下载。
- Microsoft VS 2022 Build Tools、VC143 CRT、Windows SDK 按微软授权安装。NVIDIA CUDA Toolkit 13.5 按 NVIDIA EULA 安装。保留 `sm_61` 探测、有条件的 `sm_75/86/89`、`compute_75` 和 `/DELAYLOAD:cudart64_13.dll`。CUDA 用于平台桥接。构建机需 Toolkit，目标机驱动和 CPU 后备应在干净环境单独验证。
- EXE、桥接 DLL 和可分发运行库摘要见每次 staging 的 `MANIFEST.sha256`。静态链接 Exiv2、LibRaw 的发布义务和各组件许可、声明及对应源码交付需在分发前核实。当前暂存目录仅用于本地验收。
