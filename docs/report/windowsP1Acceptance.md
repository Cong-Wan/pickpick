# Windows P1 修复验收

版本 1.0。分支 `fix/windows-p1`，基线 `434ed7d`。对应 [修复计划](../plan/windowsP1Repair.md) 与 [审查报告](../codeReview/windowsPortAudit.md) 06–26。样本和验收入口只在本轮新建的 `.tmp/p1-06-orient/`，未加入提交。没有使用真实图库、既有保护索引、测试框架或 Mock。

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

未测：真实相机 RAW；窗口 GPU 帧缓冲回读。显示路径使用的就是上述 JPEG 解码，方向在解码时只应用一次，手动旋转仍属 16。
