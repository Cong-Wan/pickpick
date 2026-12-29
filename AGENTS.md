# pickpick

pickpick 是一款面向 macOS 和 Windows 的照片初筛工具，帮助摄影者在拍摄后从大量照片中快速选出值得保留的照片。

## 图像分析

在 macOS 上充分利用 Apple M 系列芯片的算力，通过 Metal 加速曝光分析、虚焦检测等任务，缩短批量分析照片时的等待时间。

两端共享 `core/similarityCore`。Windows 的 Rust 工作区、C ABI、CUDA 和 RAW 桥接位于 `apps/windows`，macOS 工程位于 `apps/macOS`。平台入口见各自的 README。构建产物位于 `.build/`。文件保护目录和恢复索引须独立保留。

## 调研资料

调研过程中下载的文件统一暂存于项目根目录下的 `.tmp/` 文件夹，后续集中清理。
