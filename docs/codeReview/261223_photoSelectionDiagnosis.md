<!--
version: 1.0
author: wilbur
decription: pickpick 1.0 安装版导入、相似度分析、RAW 显示、删除标记与选片界面问题的原因及复测记录
-->

# pickpick 1.0 选片问题调查报告

2026-12-23 · `dev` 分支 `5317ad0` · Apple M4 · macOS 27

## 调查结论

本次查到 7 项问题，按影响程度排列，编号沿用用户反馈。高影响 4 项涉及耗时、显示清晰度与按钮遮挡，中影响 3 项涉及操作流程和界面布局。调查期间保留了应用源码、安装包、当前选片会话和图库原文件。

| 编号 | 影响 | 现象 | 直接原因 |
| --- | --- | --- | --- |
| 1 | 高 | 目录很快载入，随后长时间看不到进度 | 本机读取拍摄信息时，ImageIO 读遍了 272 个文件。分析核心在整批特征提取完后才首次增加照片计数。现场约一分钟的等待尚缺分段计时 |
| 2 | 高 | 分析耗时长，GPU 活动低 | 同日照片两两比较，OpenCV 在 CPU 上双向穷举匹配特征，每个阶段只用两个执行线程 |
| 3 | 高 | JPG 与 RAW 观感接近，继续放大还可能变模糊 | 普通倍率优先显示 RW2 内嵌 JPEG。高倍率请求超过内存预算时，已显示的高清图会被低分辨率预览替换 |
| 5 | 高 | 放大的照片遮住按钮 | 主图画布缺少边界裁剪，放大后的绘制区域侵入相邻控件 |
| 4 | 中 | 选完一两个组后无法实际删除 | 删除只更新当前会话的标记，右上角是当日统计，应用缺少确认与文件处理流程 |
| 6.1 | 中 | 正常组右侧大面积空白 | 正常组给缩略图分配 44% 或 48% 的卡宽，封面最多取三张，文字与操作独占其余宽度 |
| 6.2 | 中 | 一行分析状态占满窗口底部 | 状态栏位于两栏之外，紧凑窗口隐藏只读提示后仍保留整行 |

## 1. 目录载入后长时间看不到进度

**目录扫描、读取拍摄信息、提取特征和比较照片是四段不同的工作。** 截图中的图库名为 `lumix261220`。本次使用本机同名目录 `../lumix261220`，照片数、日期、正常组张数和相似组数均与截图吻合。目录中 136 张逻辑照片各对应一个 JPG 和一个 RW2。扫描完成时只建立了文件清单及配对关系，尚未取得拍摄时间和分析用像素。

### 进入分析之前

在同一图库上，通过 Swift 标准输入直接调用工程的 `folderScanner`、`metadataReader` 和 `verifiedFile`。下表为一次本机只读测量，排除了用户选择模式的时间。

| 阶段 | 工作量 | 实测耗时 |
| --- | --- | ---: |
| 目录扫描与配对 | 272 个源文件，136 对 | 0.030 秒 |
| 确认打开方式后复核 | 272 个源文件 | 0.003 秒 |
| 读取拍摄时间、尺寸和方向 | 逐张串行，配对两侧都读 | 3.02 秒 |
| 提交分析前复核 | 272 个源文件 | 0.003 秒 |

第二次测量在内存中的 `verifiedFile.copyBytes` 回调记录偏移和返回字节数。**272 个文件各发生一次从偏移 0 到文件末尾的读取**，与独立统计的文件大小逐类吻合。JPG 合计 1,436,410,368 字节，RW2 合计 4,077,989,888 字节，共 5,514,400,256 字节，约 5.51 GB。该轮元数据处理用时 2.931 秒，其中 RW2 属性读取约 2.19 秒。136 张照片的拍摄时间最终都取自 RAW。

`metadataReader` 只请求 ImageIO 主图属性，底层通过覆盖整个文件的 `CGDataProvider` 和 `pread` 取数。关闭图像缓存仍出现了整文件读取。这里统计的是应用交给 ImageIO 的字节量，物理磁盘读取量受系统文件缓存影响。该路径使准备时间对存储速度和缓存状态敏感。这批数据若在 60 秒内全部从存储设备读入，所需平均吞吐量约为 92 MB/s。原会话的存储吞吐量和缓存命中情况未知。文件版本复核主要核对身份与属性，本次耗时为毫秒级。

### 进入分析之后

核心进入 `analyze` 后先按拍摄日分组，统计照片数和照片对数，随后上报初始计数。默认分块上限为 512 张，本例 136 张在同一天、同一块。核心先读取分析图、缩放、计算梯度和质量指标、提取 SIFT 特征。所有工作线程返回且特征整理完成后才调用一次 `addPhotos(136)`。因此界面可在“正在分析相似照片”下持续显示 `照片 0 / 136` 和 `照片对 0 / 9180`，接着一次跳到 `136 / 136`。照片对比较阶段每完成 64 对上报一次，最后 28 对单独上报。

界面把一张照片与一对照片按相同权重相加。全部特征提取完时，进度仅为 `136 ÷ (136 + 9,180) ≈ 1.46%`，界面四舍五入显示 **1%**。文件进度约 100 毫秒、原生进度约 50 毫秒的发送间隔只限制已有事件的发送频率。

| 同一图库历史请求 | 初始回调至特征计数更新 | 再到首批 64 对完成 | 特征计数更新至核心退出 | 核心总耗时 |
| --- | ---: | ---: | ---: | ---: |
| `E72A2935…` | 11.89 秒 | 0.74 秒 | 106.43 秒 | 118.33 秒 |
| `65A13A7A…` | 20.35 秒 | 1.07 秒 | 119.40 秒 | 139.75 秒 |

两次历史记录来自相同配置的检查构建。核心进入后分别只过了 4.07 毫秒和 0.58 毫秒就发出了初始回调。特征计数更新后，两次请求又各有 144 条进度回调，平均间隔分别为 0.74 秒和 0.83 秒。**进度长时间不变主要发生在提取特征时。** 比较阶段每 64 对只推进约 0.69 个百分点，整数百分比有时连续两次相同。表中第四列包含首批比较、后续比较、聚类和当日结果组装。另一次 408 张同日记录中，前两次进度回调相隔 35.45 秒。

### 约一分钟的等待能定位到哪一步

安装版进程的系统日志在 `13:20:59.511` 至 `13:21:11.221` 间记录了 136 条 `CMPhotoDecompressionContainer+JFIF` 事件，分布在两个线程上，跨度 11.71 秒。正式版未编入请求级阶段计时，系统事件也没有界面进度值。**这次复测没有重现完整 60 秒，原操作各段的准确时长仍缺同次请求的时间戳。**

| 画面 | 后台工作 |
| --- | --- |
| “正在准备分析”或“正在读取拍摄时间” | 选择挑选模式后立即进入准备页。每张逻辑照片的两个源文件都读完属性后，照片进度才增加一次。存储较慢时，这段等待会增加 |
| 分析页“正在复核图库文件”已到 100% | 当前复核计数已结束。分析请求还要经过参数校验、资源调度与原生复核，收到第一条分析回调才换标题 |
| “正在分析相似照片”且照片计数为零 | 核心已开始工作，在整块特征提取完成前没有新的计数可显示 |

**代码位置**

- [扫描与配对](../../pickpickApp/services/folderScanner.swift#L36)、[确认与接受图库](../../pickpickApp/app/appStore.swift#L385)、[分析顺序](../../pickpickApp/app/appStore.swift#L480)、[分析任务调度](../../pickpickApp/services/similarityGroupingProvider.swift#L258)、[原生复核](../../pickpickApp/bridge/similarityBridge.mm#L2317)、[逐文件读取属性](../../pickpickApp/services/metadataReader.swift#L52)、[数据提供者](../../pickpickApp/services/verifiedFile.swift#L245)、[读取回调](../../pickpickApp/services/verifiedFile.swift#L445)。
- [核心初始进度](../../similarityCore/src/similarityAnalyzer.cpp#L66)、[分块提取](../../similarityCore/src/pairScheduler.cpp#L240)、[照片计数](../../similarityCore/src/pairScheduler.cpp#L277)、[照片对计数](../../similarityCore/src/pairScheduler.cpp#L303)、[桥接进度与计时条件](../../pickpickApp/bridge/similarityBridge.mm#L790)、[进度计算](../../pickpickApp/app/appStore.swift#L589)、[百分比显示](../../pickpickApp/views/analysisView.swift#L66)。

## 2. 相似度计算使用 CPU，主要耗时在照片对匹配

[算法设计](../design/duplicateDetection.md#L197) 将 OpenCV 的 CPU 实现作为基准，Metal 加速列为后续工作。现有核心以 `cv::Mat` 处理像素，调用 OpenCV SIFT、`BFMatcher`、RANSAC 和结构相似度计算。项目内 OpenCV [构建配置](../../3rdPart/opencv/include/opencv4/opencv2/cvconfig.h#L96) 关闭了 OpenCL。核心与桥接没有提交 Metal 或 MPS 计算任务。系统界面、ImageIO 是否在某个时刻使用 GPU 与这条匹配路径分开判断。

同一天的 `n` 张照片产生 **`n × (n − 1) / 2` 对**，跨日不比较。136 张产生 9,180 对。历史原生结果中，135 张各保留 1,200 个关键点，另一张保留 1,121 个。SIFT 先提取全部描述子，再排序截断。比较时两个方向各调用一次 `knnMatch`，先计算全局布局也不会跳过局部匹配。按上述关键点数估算，双向穷举涉及约 264 亿次描述子距离比较。桥接将 `contentDigest` 置空，核心中依据内容摘要跳过相同源比较的分支也不会命中。

### CPU 采样结果

使用安装构建目录已有的 `similarityLinkCheck` 只读分析同一目录的 36 张照片，630 对，失败 0，配置指纹 `f8c2e924c5d30b21`。对这个独立进程以 3 毫秒间隔采样 7 秒，最频繁的计算栈顶为 `cv::hal::normL2Sqr_`，共 3,489 个样本。调用来自 `evaluatePair → evaluateLocal → BFMatcher::knnMatchImpl → batchDistance`。该工具使用独立 JPEG 读取器，采样用于定位核心计算热点。按两次核心调用的时长计算，特征计数更新后至退出占核心时间约 85% 至 90%。仅加速缩放、曝光和梯度仍会保留主要的匹配成本。

### 并发与规模的连带影响

桥接固定 `featureThreads = 2`、`pairThreads = 2`，两阶段先后执行，OpenCV 内部并行度设为 1。每阶段由调用线程和一条新线程执行。[原实施方案](../plan/20261222_appFramework.md#L17) 记录了限制原因。`parallelFor` 在创建多个工作线程中途失败时，已有线程可能未经 `join` 就被析构并触发进程终止。直接提高线程数会重新暴露该风险。另有解码总并发 2、RAW 主图并发 1 的独立限制。

[历史压力记录](../report/20261222_appFramework.md#L217) 中，同样 408 张照片，分三天得到 27,540 对，约 405 秒。集中一天得到 83,028 对，约 1,051 秒。单日 1,000 张达到 499,500 对，估算超过 1,536 MiB 分析预算，进入核心前被拒绝。分块限制单次调度规模，仍需为整天的照片对保留记录。已发布的分组可在同一会话内复用，重新导入会重新建立清单并计算特征。

**代码位置**

- [正式线程配置](../../pickpickApp/bridge/similarityBridge.mm#L604)、[线程创建与回收](../../similarityCore/src/parallelFor.h#L54)、[OpenCV 线程控制](../../similarityCore/src/similarityAnalyzer.cpp#L27)、[整日照片对分配](../../similarityCore/src/pairScheduler.cpp#L194)、[执行前预算](../../pickpickApp/bridge/similarityBridge.mm#L1009)。
- [特征提取](../../similarityCore/src/featureExtractor.cpp#L181)、[双向匹配](../../similarityCore/src/pairEvaluator.cpp#L100)、[照片对判定路径](../../similarityCore/src/pairEvaluator.cpp#L398)、[内容摘要赋值](../../pickpickApp/bridge/similarityBridge.mm#L403)、[相同源条件](../../similarityCore/src/decisionPolicy.cpp#L64)。

## 3. RAW 切换的实际来源与高倍率回退

**开关确实切换了源文件。** `setSource` 更新显示偏好，画布据此重新请求图像。选择 RAW 后，应用先从 RW2 的 `0x002E` 目录项读取相机内嵌 JPEG。它能满足请求尺寸时直接显示。预览缺失或尺寸不足且预算允许时，应用才从 RAW 主图请求 ImageIO 生成图像。命中缓存时复用已有像素。

在默认预算下，按单图显示顺序调用工程的 `photoImageService` 读取 `P1004658.JPG` 与 `P1004658.RW2`，保留上一帧至下一帧交付。该 RW2 主图校正方向后为 `4000 × 6000`，内嵌 JPEG 从文件偏移 6,144 字节处开始，长度 540,013 字节，校正后为 `1280 × 1920`。

| 显示请求 | 尺寸档 | 实际读取路径 | 交付像素 | 结果 |
| --- | ---: | --- | --- | --- |
| JPG 1280 | 1280 | JPG 主图 | 853 × 1280 | 普通显示 |
| RAW 1280 | 1280 | RW2 内嵌 JPEG | 853 × 1280 | 无来源提示 |
| RAW 1920 | 1920 | RW2 内嵌 JPEG | 1280 × 1920 | 无来源提示 |
| RAW 1921 | 2560 | RW2 主图经 ImageIO 生成 | 1707 × 2560 | 首次升级 |
| RAW 2560 | 2560 | 缓存 | 1707 × 2560 | 复用上次结果 |
| RAW 3840 | 3840 | RW2 主图经 ImageIO 生成 | 2560 × 3840 | 再次升级 |
| RAW 5120 | 5120 | RW2 内嵌 JPEG | 1280 × 1920 | 预算不足，分辨率下降 |
| RAW 6000 | 6400，受原图尺寸限制 | RW2 内嵌 JPEG | 1280 × 1920 | 仍为低分辨率预览 |

### 两种来源的画面为何接近

对这张照片的两份 `853 × 1280` 输出逐像素比较，RGB 各通道绝对差的平均值为 1.23，通道范围为 0 到 255。配对时 `displayName` 固定取 JPG 文件名，切换到 RAW 后标题仍可显示 `.JPG`。开关只展示期望来源，正常交付时没有显示实际是内嵌预览、主图还是缓存。双图共用开关，只有单一来源的一侧继续使用自身文件。胶卷和组卡片默认请求 JPG。

### 切换时的解码与 GPU 活动

内嵌 JPEG 与缓存都可直接满足常规请求。应用把主图路径统一记为 `systemRawDecode` 并增加 `rawFullDecodes`。内部先调用 `CGImageSourceCreateThumbnailAtIndex`，设置从主图生成，失败才调用 `CGImageSourceCreateImageAtIndex`。本次 2560 和 3840 档在前一步就已取得图像，中间图每通道 16 位，应用最后绘成每通道 8 位的 sRGB 位图。这个计数记录主图路径的成功次数，系统内部的显影步骤和 GPU 调度没有单独记录。样本 RW2 大小为 29,413,376 字节。普通预览未命中缓存时，探测主图属性就触发了一次整文件读取。升级到主图时再次建立图像源，两次合计读取 58,826,752 字节。

### 放大后分辨率下降的触发条件

在途解码预算为 384 MiB。当前估算为原始像素数乘 8 字节，加上内嵌预览占用和三份行对齐的输出缓冲。样本在 3840 档约需 304.98 MiB，在 5120 档约需 392.64 MiB，在原尺寸约需 467.14 MiB。后两档即使没有其他解码任务也会被拒绝。`produceRaw` 直接返回低分辨率预览，画布将它视为一次成功交付并替换高清图，绕过了 `resolutionLimited` 的旧图保留逻辑。

连续缩放复测使用 `800 × 500 pt` 画布和 2 倍显示比例，按应用的 0.5 倍步长调用 `canvasLongEdge` 和图像服务。3.5 倍时交付长边 3840 像素，4、4.5、5 倍时均请求 5120 档，三次均重新读取内嵌预览并交付 1920 像素。缩回 3.5 倍又从缓存恢复 3840 像素。原因是[缓存命中条件](../../pickpickApp/services/photoImageService.swift#L586)会拒绝低于请求档位且主图仍有更高分辨率的条目，当前请求也不会主动选用缓存中的 3840 档图像。

### 单图和双图的对照结果

用同一配对样本分别模拟单图和双图中的一侧，保留上一帧，依次请求长边 3840、5120、6000 像素。各轮使用独立清单版本，没有其他可见图。表中数字是图像服务的实际交付长边。

| 显示模式与来源 | 请求 3840 | 请求 5120 | 请求 6000 |
| --- | ---: | ---: | ---: |
| 单图 JPG | 3840 | 5120 | 6000 |
| 双图一侧 JPG | 3840 | 5120 | 触发分辨率限制，保留 5120 |
| 单图 RAW | 3840 | 1920 | 1920 |
| 双图一侧 RAW | 3840 | 1920 | 1920 |

两种提示对应不同的内存限制。

- **“仅能显示低分辨率预览”** 对应本例的 RAW 解码预算不足。5120 档需要 411,709,440 字节，超过 384 MiB。服务返回内嵌 JPEG，画布接受这张较小的图。[历史 E03 记录](../report/20261222_appFramework.md#L163)中放宽解码额度后，主图可达 `4000 × 6000`。
- **“分辨率受限，已保留当前图像”** 对应本例双图 JPG 的可见图预算不足。总预算 256 MiB，双图每侧最多 128 MiB。保留 5120 图时再申请 6000 图，两份像素合计约 158.27 MiB，服务抛出 `resolutionLimited`，画布保留上一帧。

**显示开关只影响看图。** 分析独立按 JPG、RAW 内嵌预览、RAW 主图的顺序选源。该图库历史结果中 136 张均使用 JPG 分析，读取 RAW 拍摄时间与使用 JPG 分析可同时发生。

**代码位置**

- [配对显示名](../../pickpickApp/services/folderScanner.swift#L255)、[双图来源开关](../../pickpickApp/views/reviewView.swift#L276)、[显示源切换](../../pickpickApp/app/appStore.swift#L907)、[画布请求尺寸](../../pickpickApp/views/photoCanvas.swift#L129)、[缩略图默认来源](../../pickpickApp/views/designSystem.swift#L47)、[内嵌预览定位](../../pickpickApp/services/rawPreviewReader.swift#L62)。
- [尺寸档](../../pickpickApp/services/photoImageService.swift#L92)、[文件选择与缓存](../../pickpickApp/services/photoImageService.swift#L514)、[RAW 预览及升级](../../pickpickApp/services/photoImageService.swift#L889)、[字节估算](../../pickpickApp/services/photoImageService.swift#L971)、[预算](../../pickpickApp/services/resourceCoordinator.swift#L11)、[ImageIO 路径](../../pickpickApp/services/photoImageService.swift#L1101)、[可见图预算分配](../../pickpickApp/services/photoImageService.swift#L279)、[升级判断](../../pickpickApp/services/photoImageService.swift#L522)、[画布交付](../../pickpickApp/views/photoCanvas.swift#L85)。
- [分析选源顺序](../../similarityCore/include/similarityCore/analysisConfig.h#L26)、[分析源回退](../../similarityCore/src/imagePreprocessor.cpp#L97)、[分析侧 RAW 主图读取](../../pickpickApp/bridge/platformImageSource.mm#L1490)。

## 5. 放大后照片遮挡按钮

**已复现画布绘制越界。** 应用在同一个主窗口中嵌入 AppKit 的 `canvasImageView`。缩放操作将适应画布的比例乘以 1 到 5 倍的倍率，并限制平移距离。SwiftUI 的 `.frame` 只约束布局，`canvasDraw` 在平移、旋转和缩放前没有裁剪绘图上下文，`canvasImageView` 也未开启边界裁剪。macOS 14 起一般 `NSView` 的 `clipsToBounds` 默认关闭，本机查询为 `false`。

离屏复测使用工程中的 `canvasImageView`、`canvasPlacement` 和 `canvasDraw`，在 `NSHostingView` 中为 `160 × 100 pt` 的画布四周放置 32 pt 宽的纯色区域。按上下左右中心点与画布中心取样。

| 条件 | 观察结果 |
| --- | --- |
| 适应窗口 | 四周均保持原色 |
| 放大到 1.5、2、5 倍 | 上侧与左侧取样点被图像覆盖。右侧和下侧在此次绘制顺序中保持原色 |
| 同一离屏视图仅开启边界裁剪，放大到 2 倍 | 四周恢复原色 |

放大没有创建新的浮动窗口。预览、正常组单图、相似组双图都复用此画布，均存在越界条件。覆盖方向与相邻视图的绘制顺序有关，双图还可能互相遮挡。该复测验证了视觉覆盖，未测受遮挡按钮的点击命中情况。

**代码位置**　[主窗口](../../pickpickApp/pickpickApp.swift#L59)、[画布布局](../../pickpickApp/views/photoCanvas.swift#L35)、[缩放和绘制](../../pickpickApp/views/photoCanvas.swift#L147)、[原生视图](../../pickpickApp/views/photoCanvas.swift#L192)、[预览](../../pickpickApp/views/previewView.swift#L147)、[单图](../../pickpickApp/views/reviewView.swift#L200)、[双图](../../pickpickApp/views/reviewView.swift#L381)。

## 4. 删除标记与文件操作之间缺少确认流程

[原实施方案](../plan/20261222_appFramework.md#L38) 将删除定义为当前会话内可撤回的标记，导入目录按只读方式访问。相似组左侧垃圾桶发出 `keepRight`，右侧发出 `keepLeft`。`reviewEngine` 修改 `reviewBook` 中的 `disposition`、喜欢状态和历史。剩余一张时自动保留，组内待选数清零后进入完成页。完成页只处理统计、撤回和返回。**即使挑完整个图库，也没有执行磁盘删除的步骤。**

右上角的“删除 1”由图标和文本组成，没有按钮行为。它根据 `day.orderedIds` 汇总**当前拍摄日**的所有组。左侧“图库进度”汇总全图库。应用动作、弹窗类型和文件服务中均没有提交删除、确认文件清单或移入废纸篓的入口。

正常组有“只添加状态标记”的常驻文字。相似组单侧垃圾桶的提示只写“删除左侧照片”或“删除右侧照片”，完成页也写“删除”。紧凑窗口还会隐藏底栏的原片保护提示。这几处文案叠加，容易让人把组内完成理解为文件已删除。

复测时取[既有分组结果](../report/lumix261220/groups.json)中第一组的两张照片，在独立内存状态中执行“保留右侧”。结果为保留 1、删除标记 1、待选 0。全部预览仍有 136 张，组封面仍含已标记照片。对该照片再次标喜欢后，喜欢与删除标记可同时存在。撤回后恢复两张待选。复核 272 个源文件的身份与版本均通过。

**连带影响与反馈范围**

- 返回分组或切换模式会保留标记，接受新图库、重新导入同一目录或退出进程会结束旧会话。当前撤回只恢复应用内状态。
- 截图中“删除 1”按逻辑照片计数，本例对应一份 JPG 和一份 RW2。右上角也会计入同一拍摄日内其他组的删除标记。该数字无法单独表达用户想处理的组、文件数量和配对范围。
- 用户提出在分组页将删除计数改为按钮，处理一两个组后即可打开确认弹窗。此处记录为待满足的操作需求。确认范围涉及当日或指定组、配对两侧和重新标喜欢的照片。文件变化还会影响现有清单、缓存、封面和撤回历史。此次未选定实际删除策略，未移动或删除任何源文件。

**代码位置**　[单侧删除动作](../../pickpickApp/views/reviewView.swift#L363)、[决策与撤回](../../pickpickApp/review/reviewEngine.swift#L15)、[完成页切换](../../pickpickApp/app/appStore.swift#L1012)、[当日计数](../../pickpickApp/views/libraryView.swift#L171)、[预览与操作类型](../../pickpickApp/app/appRoute.swift#L15)、[封面和计数](../../pickpickApp/models/reviewModels.swift#L54)、[新会话重置](../../pickpickApp/app/appStore.swift#L412)。

## 6. 分组页空间分配

截图尺寸为 `930 × 849` 像素。当前页为 12 月 20 日，共 136 张、28 个分组，其中正常照片 71 张、相似组 27 个。[原日期分组方案](../plan/20261222_appFramework.md#L361)分别规定了正常组横向卡片、相似组网格与独立底栏。当前界面沿用了这三项布局。

### 6.1 正常照片卡片右侧留白

相似组使用纵向布局，拼图占卡片全宽，信息排在下方。正常组单独使用横向布局，窄窗口给拼图 44% 宽度，宽窗口给 48%。截图中正常卡片约宽 701 像素，缩略图区域约宽 308 像素，余下约 393 像素给标题、时间和操作文字。`info` 中的 `Spacer` 把操作推到最右侧，形成中间空白。

`coverIds` 最多返回三张封面，即便正常组有 71 张也只取三张。用户期望整行显示缩略图、文字统一置于下方。该需求同时涉及卡片排列和封面数量，若仍只取三张并维持原卡片高度，`scaledToFill` 会裁去更多竖图的上下内容。

**代码位置**　[紧凑窗口条件](../../pickpickApp/views/designSystem.swift#L26)、[卡片宽度](../../pickpickApp/views/libraryView.swift#L225)、[两种布局](../../pickpickApp/views/groupCardView.swift#L34)、[信息间距](../../pickpickApp/views/groupCardView.swift#L109)、[封面数量](../../pickpickApp/models/reviewModels.swift#L58)。

### 6.2 底部白条占用分组区域

`libraryView` 把顶部栏、左右两栏、`statusBar` 依次纵向排列。状态栏位于左右两栏之外，白色背景横跨整个窗口，最小高度 38 pt。窗口宽度不超过 960 pt 时，右侧只读提示隐藏，整行高度仍保留。当前拍摄日没有失败或时间回退，因此只显示“相似度分析已完成”。

用户期望将分析状态放入左侧栏，让右侧分组卡片使用底部空间。现有状态文字还负责显示未知日期、跳过分析、比较不完整、失败数量和使用文件修改时间的数量。状态随所选日期变化，左栏的“图库进度”则随选片决策变化。截图中的“分析已完成”和“已处理 2 / 136 张”分别描述这两项进度。

**代码位置**　[页面层级](../../pickpickApp/views/libraryView.swift#L27)、[侧栏图库进度](../../pickpickApp/views/libraryView.swift#L131)、[底栏高度与隐藏条件](../../pickpickApp/views/libraryView.swift#L291)、[状态文案](../../pickpickApp/views/libraryView.swift#L433)。

## 证据与复核顺序

- 安装版为 `/Applications/pickpick.app` 1.0（1）。可执行文件 SHA-256 为 `1e38442e2fa6aea23b4b85aa9df7aa7b471b7a092ee0b66efd2e9cf74b53838c`，与[安装记录](../report/20261222_appFramework.md#L18)一致。`.tmp/installBuild-C9843AD2-5CB4-46DE-AC9A-269ECBD918E5/source.sha256` 列出的 79 个文件全部通过复核。
- 历史时间来自 `.tmp/appFramework/parentChecks/` 下的 `fullPublish-2F384907-993A-4B0A-8314-09FBE000B6A2/`、`final-1AD87230-86C9-421D-9FA8-916D3B1C0DAE/` 和 `stress-A9BAE541-3068-4C7F-AC93-A1BE896E76E4/` 中的 `scenarios/logs/production-trace.log`。用请求 ID 对应 `scenarios/native/` 内同次结果，取 `enter`、进度序号 1、2、3 及 `exit` 的纳秒差。计时、文件读取量、CPU 采样和离屏绘制来自不同运行，分别列示。
- 后续优先复核原操作中从确认到首批比较的分段耗时、RAW 放大时交付分辨率下降、画布越界对选片控件的影响。删除按钮涉及实际文件操作，需将计数范围、文件范围和撤回边界一并纳入确认流程。
