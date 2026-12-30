# pickpick

pickpick 在本机扫描照片文件夹，按拍摄日期整理 JPG 和 RAW，自动分组相似照片，支持双图对比、保留、喜欢和待删除标记。

| 平台 | 构建入口 | 实现与版本 |
| --- | --- | --- |
| [macOS](apps/macOS/README.md) | `sh scripts/macOS/build.sh Release` | Apple Silicon、SwiftUI、Objective-C++、Metal。应用 2.3，构建号 4 |
| [Windows](apps/windows/README.md) | `powershell.exe -NoProfile -File scripts/windows/build.ps1 -Configuration Release` | x64、Rust、Win32、wgpu、CUDA。应用 V1.0（包版本 1.0.0） |

两端使用 [C++20 相似度核心](core/similarityCore)，各自维护应用标识、构建、签名和版本。首次构建见[离线依赖](third_party/README.md)。输出位于 `.build/`。Windows 文件保护目录和恢复索引须单独保留，详见 [P0 验收](docs/report/windowsP0Acceptance.md)。

## 单平台开发

布局合入后，在独立的新克隆中选择一条命令。Git cone 模式保留根文件，仅限制工作区内容。

```sh
git sparse-checkout set --cone apps/windows core/similarityCore third_party/windows scripts/windows scripts/shared docs
git sparse-checkout set --cone apps/macOS core/similarityCore third_party/macOS scripts/macOS scripts/shared docs
```

从 `master` 建短期分支。平台目录、对应脚本和依赖变动验证该平台。共享核心、`scripts/shared` 和根构建配置变动验证两端。文档变动检查链接和命令。使用 `git sparse-checkout disable` 恢复完整检出。平台发布前分别完成干净安装验证，标签各用 `macos-v` 和 `windows-v` 前缀。

[迁移方案](docs/plan/crossPlatformMigration.md) · [迁移验收和未测项](docs/report/crossPlatformMigration.md) · [平台差异审查](docs/codeReview/windowsPortAudit.md)
