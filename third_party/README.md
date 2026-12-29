# 第三方依赖

macOS 的 OpenCV 4.14.0 静态安装树随仓库保留，Windows 通过本地源包和 MSVC 在 `.build/` 下生成独立安装树。两端通过各自的 `OpenCV_DIR` 向核心提供 `OpenCVConfig.cmake`。核心独立配置也需要传该变量。平台安装树不可混用。

- [macOS 归档和核对方法](macOS/README.md)
- [Windows 源包、构建参数和安装清单](windows/README.md)

调研下载临时存放在仓库根 `.tmp/`。本机依赖与构建缓存独立于恢复索引和同卷保护目录。发布前核实第三方许可证、署名和运行库再分发要求。
