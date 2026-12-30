<!--
version: 1.0
author: wilbur
decription: Windows RAW 模式非法时返回请求级参数错误
-->
# [#6 PICKPICK_RAW 配置异常](https://github.com/Cong-Wan/pickpick/issues/6)

## 复现与原因

用相同的 RW2 创建完整预览和无 `0x002E` 预览的副本。新进程设置 `PICKPICK_RAW=bad` 与 `PICKPICK_MATCHER=cpu`，分别显影、单独分析、与正常 JPG 一起分析。`choosePath` 抛出 `invalid_argument`，显示被通用异常分支归入 1。分析的 `prepareFrame` 和 `extractOne` 两处都捕获 `std::exception`，因此配置错误进入照片失败列表，Rust 会接受包含部分结果的码 5。

## 实施

1. Windows 端统一解析 `auto/cpu/cuda`，未设置保留默认行为。仅在需要完整 RAW 显影时启用参数约束，JPG、独立合格预览不受影响。错误消息明确标出 `PICKPICK_RAW`、实际值和允许值，使用 UTF-8，限制异常长度，保证有效字符边界。
2. 显示在通用异常之前捕获参数错误并返回 2，保留入口对像素、尺寸和后端的清空。真实文件损坏、内存不足和设备回退继续按原协议处理。
3. Windows 分析源按请求保存配置错误状态，供并发的特征线程安全访问。核心返回后、结果发布前优先把已触发的非法模式转成码 2，不发布照片、分组或部分失败结果。不得依赖匹配错误文本或把所有来源异常都转成配置错误。核对 Rust 的预览和挑选文案均包含上述三项。

## 验收

| 环境和清单 | 通过条件 |
| --- | --- |
| `bad` 直接显示 | 码 2、指针空、尺寸全零、路径 -1 |
| `bad` 加无预览 RAW，单项及混合清单 | `wait` 和 `result.code` 都为 2，无可读快照，Shell 进入失败页 |
| `bad` 加 JPG 或有效内嵌预览 | 码 0，分别使用 `jpeg` 和 `rawPreview` |
| 正常配置加真实损坏文件 | 保留逐图失败，混合清单仍可发布有效项 |
| `cpu/cuda/auto` 或恢复有效配置 | 无预览原片源 6000×4000、323 个关键点，前次错误不串入新请求 |

增加非 ASCII 无效值和多张强制显影的并发请求。若出现跨请求污染，首先检查错误状态归属和模式读取时机，仅在 Windows 桥接范围内调整。
