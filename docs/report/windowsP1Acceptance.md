# Windows P1 修复验收

版本 1.0。分支 `fix/windows-p1`，基线 `434ed7d`。对应 [修复计划](../plan/windowsP1Repair.md) 与 [审查报告](../codeReview/windowsPortAudit.md) 06–26。样本和验收入口只在本轮新建的隔离目录，未加入提交：`.tmp/p1-06-orient/`、`.tmp/p1-16-session/`、`.tmp/p1-11-scan/`、`.tmp/p1-10-identity/`、`.tmp/p1-26-start/`。没有使用真实图库、既有保护索引、测试框架或 Mock。

## 06　JPEG 方向

状态：通过。界面 JPEG 解码与原生 `winImageSource::fetch` 共用 `jpeg_orientation.h`。5–8 先转置一次，水平翻转 `{2,3,6,7}`，垂直翻转 `{3,4,7,8}`。内嵌 JPEG 已有 EXIF 时不再叠容器方向。

样本是 48×32、四角色块不同的 JPEG。期望由存储像素按 EXIF 定义单独映射，不调用生产翻转函数。方向 1–4 保持 48×32，5–8 为 32×48。方向 6 的左上角来自原图左下，不再上下颠倒。

| 入口 | 结果 |
|---|---|
| 界面 `decode_jpeg_bytes`（`jpeg_decode.c`）方向 1–8 及大端 6 | 与公式逐像素一致，并与原生 JPEG 转储一致 |
| Release `winImageSource` JPEG | 方向 1–8 逐像素一致 |
| RW2 / CR2 内嵌，EXIF 1–8、容器方向 1 | 与同一 JPEG 一致 |
| RW2 仅容器方向 1–8 | 与对应 JPEG 一致 |
| RW2 同时带 JPEG 方向 6 与容器方向 3 | 只得到方向 6 |

Release 复跑样本目录 `.tmp/p1-06-orient/samples-20261229023328`。`scripts/windows/build.ps1 -Configuration Release` 与 `verify.ps1 -Configuration Release` 返回成功。`abiCheck` 打印「全部通过」，`folderCheck` 将两张副本分成一组。

未测：真实相机 RAW；窗口 GPU 帧缓冲回读。显示路径使用的就是上述 JPEG 解码，方向在解码时只应用一次，手动旋转见 16。提交 `92128c5`。

## 16、17　旋转与空收藏

状态：通过。换照片或对比组时，画布角度改从该照片或当前对比组的记录读取。预览定位只使用筛选后的列表；空收藏不再回填全库第一张，纹理清空，喜欢、旋转、翻页和切源不再绘制。

隔离索引 `.tmp/p1-16-session/index`。示例图库 `alpineTrip`：第一张转到 90°，下一张为 0°，返回后仍是 90°，绘制指令同为该角度。两个相似组各自保持角度，撤回后第一组仍是 90°。`tokyoStreet`：取消唯一喜欢后没有当前照片、没有像素、也没有新的喜欢；再点喜欢、旋转和翻页不改变目标。回首页再进入仍为空，显示全部后恢复图库且没有喜欢标记。

本批只改 Rust。`cargo build --workspace --release --locked --offline` 通过。原生 `verify.ps1` 未因本批重跑。未测真实窗口里的指针点击，命中列表来自生产 `present`。提交 `321b720`。

## 11　扫描不再留住整库字节

状态：通过。枚举只保留身份和元数据。时间和尺寸由 4 路读取，字节在 `read_source_clock` 后立即释放。配对和组装按文件名索引，首次出现顺序不变。

隔离副本为 256 KiB 的同内容文件。生产 `scan_directory` 各跑两次：

| 张数 | 第一次 | 第二次 | 峰值工作集 | 顺序、时间、配对数 |
|---|---|---|---|---|
| 100 | 15 ms | 15 ms | 6 MiB | 一致，100 张 |
| 500 | 60 ms | 55 ms | 7 MiB | 一致，500 张 |
| 1000 | 120 ms | 111 ms | 8 MiB | 一致，1000 张 |

另用 `Rose.JPG` 与 `rose.RW2` 加两张独立文件，两次扫描都是 1 对加 2 张。峰值不随张数线性涨到整库体积。未测 30 MiB 原片和真实图库。Release Cargo 工作区构建通过。提交 `3aec6af`。

## 10　文件身份变化后不再沿用旧结果

状态：通过。接受真实图库、开始分析、发布分组之前都调用 `verify_library`。预览再次打开 JPEG 前核对追踪身份、尺寸和时间，不一致则不读像素。失败文案以「输入已变化」开头，清空分组和像素，分析页画出重新导入。原生分析在读图前核对清单字节数，对不上则返回错误码 3 且 `has_input_changes` 为 1。

隔离目录 `.tmp/p1-10-identity/`，索引 `.tmp/p1-10-identity/index`。两张副本 JPEG：

| 时机 | 改动 | 结果 |
|---|---|---|
| 选择预览之前追加 `b.jpg` | 不接受图库 | 文案点名 `b.jpg`，有重新导入 |
| 预览已显示后追加当前 JPEG | 像素和分组清空 | 文案点名该文件，有重新导入 |
| 进入分析后、第一次泵送前追加 `a.jpg` | 不发布分组 | 文案点名 `a.jpg`，有重新导入 |

Release `scripts/windows/build.ps1 -Configuration Release` 通过，`c_api.cpp` 已链进 `pickpick_bridge.dll`。未测：分析线程已经开始读像素之后才改文件；原生字节数预检没有单独驱动，因为上述分析在启动前就被拒绝。提交 `b1951ed`。

## 26　分析启动失败不泄漏句柄

状态：通过。`pickpick_analyze_start` 用 `unique_ptr` 持有句柄。线程构造成功后才 `release`。`bad_alloc` 和 `system_error` 返回空指针，其它异常在线程已启动时先取消并汇合。空指针在 Rust 里是「分析没有启动」，与结果里的取消不是同一句。

隔离目录 `.tmp/p1-26-start/`。空清单结果是「照片清单为空」，不是取消，也不是启动失败。取消后可以再次启动。预热后连续 8 次启动再释放，工作集保持 121 MiB，增加 0 MiB。未测真实线程资源耗尽。Release `build.ps1` 通过。
