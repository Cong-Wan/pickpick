<!--
version: 1.0
author: wilbur
decription: RAW 显示与分析入口共享在途许可
-->
# [#13 RAW 显示与 JPEG 分析并发超额](https://github.com/Cong-Wan/pickpick/issues/13)

## 复现与原因

同一新进程加载同一份 DLL，设置 `PICKPICK_RAW=cpu`、`PICKPICK_MATCHER=cpu`。线程 A 显影 6000×4000 RW2，长边 2048，返回立即释放。线程 B 通过 KPP1 分析 16000×10000、EXIF 6 的顺序式 4∶4∶4 JPEG。先测各自单项与串行，再令 B 延后约 0.6、1.04 秒启动，并交换顺序。

`win_image_source.cpp` 的 JPEG 和 `rawDecode` 已经使用 1280 MiB 额度。`c_api.cpp::pickpick_raw_display_develop` 直接显影，`gRawDevelopMutex` 只保护 RAW 之间的互斥。转置时两份 RGB 与显影临时像素同在，报告峰值增量约 1439 MiB。这里使用顺序式 JPEG，独立于 [#7](issue07.md) 的多扫描系数开销。

## 实施

1. 将桥接中许可实现置于两个翻译单元均可访问的位置，确保同一 DLL 中仅有一个计数器、互斥量和条件变量。小图一次 640 MiB，独占类请求一次 1280 MiB。禁止在头文件匿名命名空间分别生成计数器。
2. 显示与 `rawDecode` 按相同顺序先取解码许可，再取 RAW 互斥。每条路径获取一次，避免在已获许可的显影函数中再次申请。显示持有至结果复制和临时像素销毁，交付后调用方按原 ABI 释放。
3. 成功、提前返回、文件损坏、错误配置、内存异常均通过析构归还许可并唤醒等待者。不得为规避并发峰值把所有顺序 JPEG 都改为单路。保留分析核心的独立 1536 MiB 预算。

## 验收

每种时序使用独立进程，以 `PeakPagefileUsage` 减调用前 `PrivateUsage` 记录峰值增量，设置超时检测死锁。两个次序及同一清单强制 RAW 与 JPEG 均应在 1280 MiB 内完成。显示返回 0、实际 CPU、2048×1365，分析返回 0、`jpeg`、10000×16000。插入无效 RAW、无效配置和超额 JPEG，随后的合法显示和分析仍应成功。检查常规 JPEG 双路和工作线程复用。若有超限，逐一核对许可实例地址、作用域、缓冲销毁与重试顺序。
