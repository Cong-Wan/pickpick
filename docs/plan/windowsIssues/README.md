<!--
version: 1.0
author: wilbur
decription: Windows 13 项缺陷的修复范围、并行分工和独立验收方法
-->
# Windows 缺陷修复与验收安排

范围为 [Cong-Wan/pickpick 的开放问题](https://github.com/Cong-Wan/pickpick/issues) #1 至 #13。复现基准为 `fix/windows-lumix-raw-similarity` 的 `567d2d1a3a3cff57181fa15e6056d361e46704f4`。下表各项链接指向对应的复现、改动和通过条件。

| 工作树 | 问题与决策 | 独立修改范围 | 交付前检查 |
| --- | --- | --- | --- |
| `raw` | [#1 条带](issue01.md)、[#3 裁切](issue03.md)、[#10 白平衡](issue10.md) | `raw_develop_cpu.cpp` 的拆包和裁切、`raw_develop.h` 的系数校验 | 同一份 Bayer 数据在 CPU、CUDA 及强制完整显影时的结果 |
| `image` | [#2 截断 JPEG](issue02.md)、[#9 CR2 预览](issue09.md) | `win_image_source.cpp` 的 JPEG 错误处理和预览枚举、`jpeg_decode.c` 的解码错误处理 | 真实 CR2、截断 JPG 和预览的来源、界面与分组 |
| `memory` | [#7 JPEG 系数](issue07.md)、[#13 共享额度](issue13.md) | 两个 JPEG 入口的内存估算、桥接解码许可及 RAW 显示入口 | 单路、双路、异类调用、失败恢复和峰值 |
| `config` | [#6 RAW 参数](issue06.md) | `raw_develop_cpu.cpp` 的模式解析、Windows 配置错误传播及显示错误码 | 混合清单不得发布部分结果，正常来源保持可用 |
| `cuda` | [#8 少行输入](issue08.md)、[#12 UTF-8](issue12.md) | `cuda_neighbor_matcher.cu` 的请求校验与诊断 | 设备可见和隐藏、非法输入、空匹配和实例复用 |
| `deps` | [#4 目录边界](issue04.md)、[#11 字面路径](issue11.md)、[#5 配方归属](issue05.md) | Windows 引导和依赖校验脚本、历史验收记录 | 冷构建、路径变体、异常清单、旧配方和复跑 |

六个独立工作树均从同一提交检出，目录为仓库下的 `.tmp/issueReview/<工作树>`。各执行者仅修改本工作树内指定逻辑，交付工作树差异和实测记录。主会话复核每个差异，按函数合并 JPEG 警告与预算、RAW 元数据与配置、显示错误码与额度。发现可复现的不符合项时交回原执行者，复验关联入口后再接收。分工只涉及本地代码、文档和检查，不含提交、推送或变更 issue 状态。

只在隔离副本中修改样本。保留既有安装目录、暂存包、原片、保护目录和恢复索引。使用 Windows x64、PowerShell 5.1、离线依赖、原生独立检查程序和生产 ABI、Rust Shell 做集成检查。验收记录见 [独立复验](../../report/windowsIssueAcceptance.md)。
