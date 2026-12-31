# pickpick

pickpick 是一款面向 macOS 和 Windows 的照片初筛工具，帮助摄影者在拍摄后从大量照片中快速选出值得保留的照片。

## 图像分析

在 macOS 上充分利用 Apple M 系列芯片的算力，通过 Metal 加速曝光分析、虚焦检测等任务，缩短批量分析照片时的等待时间。

两端共享 `core/similarityCore`。Windows 的 Rust 工作区、C ABI、CUDA 和 RAW 桥接位于 `apps/windows`，macOS 工程位于 `apps/macOS`。平台入口见各自的 README。构建产物位于 `.build/`。文件保护目录和恢复索引须独立保留。

## 调研资料

调研过程中下载的文件统一暂存于项目根目录下的 `.tmp/` 文件夹，后续集中清理。

## 版本号

macOS 与 Windows 面向用户的版本号都使用主版本和次版本两段数字，不写第三段补丁号，也不在版本号后追加 `-verified`、`-final`、`-beta` 等后缀或构建标记。macOS 使用两段版本号（例如 `2.3`），构建号作为独立字段维护；Windows 使用带 `V` 前缀的两段版本号（例如 `V1.2`）。应用界面、安装向导、安装目录、快捷方式、安装包文件名和发布目录均使用对应两段版本号；Windows 暂存与发布目录使用不含 `V` 的两段版本号，例如 `stage/1.2`、`release/1.2`。Cargo 包版本与 Windows PE 文件版本资源只保留平台要求的内部字段，不作为对外版本号。
