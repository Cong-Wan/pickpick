<!--
version: 1.0
author: wilbur
decription: CR2 内嵌 JPEG 候选的定位与重试
-->
# [#9 CR2 误选无损 RAW 数据段](https://github.com/Cong-Wan/pickpick/issues/9)

## 复现与原因

从 [rawpy 固定提交](https://github.com/letmaik/rawpy/tree/728a5aaee1e01a6e65cbc14885fc0e9d4fc47986/test) 获取原样本，按下表核对长度及 `git hash-object --no-filters`，仅在 `.tmp/` 留存。单张导入，不配 JPG。Canon 40D IFD0 的 481778 字节 JPEG 可直接解码，IFD3 的 5324885 字节 SOF3 是传感器数据。两个区间都存在 SOI 和 EOI。`locateCr2` 只保留字节最多的区间，导致 40D sRAW 无预览可用，后续完整显影也因缺少 Bayer 而失败。

| 原文件 | 字节数 | Git 对象 ID | 预期预览尺寸 |
| --- | ---: | --- | --- |
| `RAW_CANON_40D_SRAW_V103.CR2` | 6800865 | `b8594dda24cdcc904fe2dab4c5c6916676870d21` | 1936×1288 |
| `RAW_CANON_5DMARK2_PREPROD.CR2` | 26374329 | `63fee4e4b520dd293e122e7a61dbca06f61d2bd9` | 5616×3744 |
| `M0054341_01_00005.cr2` | 8996956 | `16b43f33ab83d8e80e49cc236361b7a9cf36ec7b` | 1936×1288 |

## 实施

1. 校验 TIFF 字节序与 CR2 头，读取偏移 12 的 RAW IFD 指针。遍历上限沿用 8 层，防止自引用和环路，跳过 RAW 目录本身并保留其他目录。候选仅接受有效范围内的 JPEGInterchangeFormat 和单条 JPEG 压缩区间，消除重复项。
2. 有界读取 JPEG 头，区分标准 8 位预览和无损 SOF3，按照帧的实际尺寸排序，优先满足长边要求的预览。保持容器方向和局部 EXIF 的优先级。避免一次把多个整段读入内存。合格图像的最小长边仍由 `prepareFrame` 判断，原生 `fetch` 的 40×20 直接读取用例保留。
3. 用 [#2](issue02.md) 的完整解码和 [#7](issue07.md) 的额度规则逐个尝试。某一候选损坏或超额后继续；内存分配等非来源异常不得被吞掉。全部失败则让核心试 `rawDecode`。显示原图仍须真实 Bayer 显影。

## 验收

三份未修改原件分别经 CPU、CUDA 及生产 Shell 挑选，要求来源 `rawPreview`、0 失败，尺寸如表，特征点 1200。单独提取 40D IFD0 与预览的质量摘要对照。准备大候选损坏、小候选完整的容器验证重试，再测有配对 JPG、仅缩略图、目录循环及相位方向。40D sRAW 和损坏的第三份 RAW 直接显影应保持失败。若候选排序发生回归，只调整预览查找与重试逻辑，保持原图规则。
