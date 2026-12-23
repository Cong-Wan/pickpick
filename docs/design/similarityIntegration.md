<!--
version: 1.0
author: wilbur
decription: pickpick macOS 应用与 similarityCore 的数据契约、桥接设计和联调步骤
-->

# 相似度算法对接文档

## 1. 接入目标与已有接口

`pickpickApp` 通过 `groupingProvider` 获取完整日期分组快照。真实图库由 `similarityGroupingProvider` 通过 Objective-C++ 桥接调用 `pickpick::similarity::analyze`。日期分组用于显式逐张挑选和对照检查，离线示例使用预置分组。三者复用文件清单、分组页面、预览和选片状态机。

`similarityCore` 已完成首版标定，详见[标定报告](../report/20261222_duplicateDetectionCalibration.md)。本轮实施含 §§4–10 的正式接入。本文中按日挑选、联调开关和纯 Swift 构建描述分阶段验证路径。最终构建无参数时对真实图库使用正式核心，核心出错时按 §7.3 报告。应用侧暂按[开发方案 §1.1](../plan/20261222_appFramework.md) 将特征和照片对线程数均显式配置为 2，按实际配置核验全部指纹，保持算法阈值不变。§9.1 的线程回收验证用于恢复自动线程数。

| 位置 | 对接内容 |
| --- | --- |
| `docs/design/duplicateDetection.md` | 日期分区、相似组约束、C++ 层职责与算法设计 |
| `similarityCore/include/similarityCore/photoAsset.h` | `photoAsset`、`sourceFile`、`captureTime`、`PhotoId`、`sourceKind`、`timeSource` |
| `similarityCore/include/similarityCore/imageSource.h` | `imageSource::supports/fetch`、`pixelBuffer`、`pixelFormat`、`sourceError` |
| `similarityCore/include/similarityCore/similarityAnalyzer.h` | `analysisRequest`、`analysisResult`、`analysisProgress`、`cancelToken`、`analysisCancelled`、`analyze`、`rescore` |
| `similarityCore/include/similarityCore/dayResult.h` | `dayResult`、`similarGroup`、`failedPhoto`、`photoSummary` |
| `similarityCore/include/similarityCore/pairRecord.h` | `photoQuality` 的曝光、亮度、活跃单元和锐度字段，以及 `pairRecord`、`pairEvidence`、`pairDecision` |
| `similarityCore/include/similarityCore/analysisConfig.h`、`version.h` | 默认算法配置、配置校验、版本及指纹 |
| `similarityCore/tools/similarityEval/imageIoSource.mm`、`folderScanner.mm` | 离线工具的图像读取与扫描实现，差异见 §6、§10 |
| [应用开发方案](../plan/20261222_appFramework.md) | 本期的数据模型、会话、分组校验和状态机 |

本期实施 Swift 协议、数据模型、三个提供者、快照校验器、Objective-C++ 桥接、图像来源适配、调度和静态链接。首次核心接入只发布 `analyze` 结果，`rescore` 差异见 §8。

## 2. 调用流程与所有权

下图展示已知日期照片进入桥接且成功接管预留后的执行路径。启动前失败和取消的归还责任见 §7.1。全为未知日期时由提供者直接补组，见 §4.2。

```mermaid
sequenceDiagram
    participant A as appStore (MainActor)
    participant M as metadataReader (后台)
    participant P as similarityGroupingProvider
    participant R as resourceCoordinator (进程唯一)
    participant B as similarityBridge (任务句柄)
    participant C as 串行分析队列及核心工作线程
    participant I as imageSource (受限并发)
    participant Q as 独立回调队列
    A->>M: 清单、固定时区、请求标识
    M-->>A: 不可变元数据清单
    A->>P: 原清单比对和整批复核通过，analyze(request, onProgress)
    P->>R: reserveAnalysis(requestId, bytes)
    R-->>P: 一次性 reservationId
    P->>B: startRequest，传 DTO、同一协调器、凭据和两个块
    B->>R: 按 requestId 和 reservationId 接管预留
    B-->>P: 注册可取消句柄
    par 排队与执行
        B->>C: 有界入队，出队再复核版本、配置与峰值预算
        opt 请求仍有效且检查通过
            C->>C: 同步 analyze
            loop 核心工作期间
                C->>I: supports / fetch
                I->>R: 与预览共用解码位和字节额度
                I-->>C: 像素及有效尺寸或错误
                C-)Q: 复制计数、序号，非阻塞投递
                Q-->>P: 合并后的进度
                P--)A: Sendable 进度值
            end
        end
        C-->>B: 返回、抛出异常或未进入核心
    and 任意时刻可取消
        opt 用户取消、切换会话或关闭窗口
            A->>P: 请求失效，Task.cancel()
            P->>B: 锁外直接 cancel()
            B->>B: 标记取消，设置 cancelToken
        end
    end
    B->>R: 归还分析位置与已释放的预算
    B->>Q: 关闭进度通道，提交唯一终态
    alt 失败
        Q-->>P: completion(nil, error)
        P-->>A: 先处理同版本输入变化，再对活动请求显示失败
    else 已取消
        Q-->>P: completion(nil, cancellationError)
        P-->>A: CancellationError，丢弃失效更新
    else 成功
        Q-->>P: completion(result, nil)
        P-->>A: 转换后的完整 Swift 快照
        A->>A: 仅在复核与校验全部通过后原子发布
    end
    Q->>R: 完成回调并归还其余预留
```

- Swift 负责目录访问、配对、稳定 ID、版本复核和拍摄时间。核心直接接收 Swift 清单中已知日期的成员，不再扫描目录。
- `resourceCoordinator` 统一持有进程内的队列和额度。Objective-C++ 负责接管预留、深拷贝、平台 `imageSource`、串行执行、独立回调和异常转换。来源优先级、预处理、特征、评分和聚类由核心控制。
- `analysisResult.days[].pairs`、图像和描述子留在后台。UI 仅接收与照片数成线性关系的分组、计数和必要摘要。整批执行的峰值另按 §7.4 评估。

## 3. Swift 侧固定调用点

```swift
protocol groupingProvider: Sendable {
    func analyze(
        request: groupingRequest,
        onProgress: @escaping @Sendable (groupingProgress) -> Void
    ) async throws -> groupingSnapshot
}
```

| 类型 | 字段与含义 |
| --- | --- |
| `groupingRequest` | `requestId: UUID`（本次分析唯一标识）、`libraryId: String`、`manifestRevision: UUID`（不可变清单版本）、`rootIdentity`（原清单根目录身份，真实图库必填）、`photos: [photoAsset]`（预览顺序，已有拍摄时间和源文件描述） |
| `groupingProgress` | 绑定请求、图库、清单版本，含阶段、阶段内递增序号和日期、照片、照片对的实际计数。计数使用可容纳 `size_t` 的非负整数类型 |
| `groupingSnapshot` | 原 `requestId`、`libraryId`、`manifestRevision`，来源 `dateOnly` / `sample` / `similarity`，`days: [dayGrouping]`，可选核心版本与指纹信息 |
| `dayGrouping` | `dayKey`、正常组（可空）、相似组数组、完整有序当日照片 ID、时间回退数与照片级失败摘要。仅实际核心分析的已知日带 `photoSummaries: [photoAnalysisSummary]?` 和 §8.1 的 `pairSummary` |
| `photoAnalysisSummary` | `Sendable` 值，含 `photoId: String`、`analyzed: Bool`、`usedSource: sourceKind?`、整数 `sourceWidth`、`sourceHeight`、`keypoints`、`weakKeypoints` 和值类型 `quality`。后者含 `Double` 型 `exposureGood`、`medianLuma`、`sharpness` 及整数 `activeCells`。每张一项，空间随照片数线性增长 |
| `reviewGroup` | `groupId`、类型、`memberIds`（固定顺序）。核心相似组另带 `minPairScore`、`minPairFirst`、`minPairSecond`，其余组无此信息 |

输入、进度、快照及错误跨执行上下文时使用独立的 Swift `Sendable` 值。`groupingProvider` 不持有 UI、`appStore` 或选择状态。`analyze` 通过 `async throws` 完成一次，后台回调按 §7 交付进度。MainActor 负责发布、导航、选择和撤回。

调用处在发起请求时绑定预期来源。示例选择 `sampleGroupingProvider`，真实图库默认选择 `similarityGroupingProvider`，显式日期模式选择 `dateOnlyGroupingProvider`。三者共用 §8.2，禁止按返回值自行改选来源。失败显示原因、重试及返回，旧快照仍可用，首次无快照可回预览。分析取消按应用方案 §3.2 回首页，使用绑定 `libraryId`、revision 和一次性 `dialogId` 的当前会话弹窗。选择预览、挑选或关闭都沿用清单及定位。仅输入变化后从失败页「重新导入」或主动打开新图库时创建新候选，取消重新导入恢复原失败页。失败或取消均不自动改发其他提供者的结果。

## 4. 请求数据映射

### 4.1 图库与源文件

| 应用字段 | C++ 字段 | 转换规则 |
| --- | --- | --- |
| `photoAsset.id` | `photoAsset.id` / `PhotoId` | 原样传入稳定 UTF-8 ID。同一请求全局唯一，非空。禁止以文件名下标替代 |
| `libraryId` | `photoAsset.libraryId` | 每张均传入相同图库标识。由标准化根目录生成，确保组 ID 作用域正确 |
| `libraryManifest.rootIdentity` | 桥接任务持有 | 解析符号链接后的规范绝对路径、扫描时的设备号和文件号原样传入 `groupingRequest.rootIdentity` 和 `similarityBridgeRequest.rootIdentity`。核心 `analysisRequest` 无此字段，平台源复核时使用原值 |
| 源文件列表 | `photoAsset.files` | 配对 JPG + RAW 传 2 个完整描述，单源传 1 个，按路径确定性排序 |
| `sourceFile.url.path` | `sourceFile.path` | 绝对路径 UTF-8，保留原文件名和大小写。从 NSString 按字节拷贝，避免借用临时指针 |
| 来源类型 | `sourceFile.raw` | CR2/RW2 为 `true`。JPG/JPEG、PNG、WebP、AVIF、HEIC/HEIF 等普通图像为 `false`，保留已通过首次打开但内容损坏的源 |
| 字节数 | `sourceFile.byteSize` | `UInt64` 对应 `uint64_t`，属性不可用时区分于真实零值，无法验证原文件的来源不提交 |
| 文件版本 | `sourceFile.contentVersion` | 传扫描属性及其可用标记生成的 `uint64_t` 摘要。桥接任务另持完整的只读版本记录，供 §4.1 逐项复核 |
| 文件内容摘要 | `sourceFile.contentDigest` | 首次接入统一传空串。非空相同标记仅适用于已逐字节确认相同的文件。缓存版本与逐字节确认分别处理 |
| 原始尺寸 | `sourceFile.pixelWidth` / `pixelHeight` | `int` 范围内的方向校正前像素宽高，未知为 0 |
| 方向 | `sourceFile.exifOrientation` | EXIF 1–8，未知 0，禁止叠加用户显示旋转 |

应用对规范根路径及完整相对文件名集合按应用方案 §3.1 生成长度前缀编码的稳定 ID，核心直接复用。打开选择器或接收拖放时先分配 `importId`。真实候选确认预览或挑选后，先按该 ID 在后台可取消地复核扫描根身份和全部候选源版本，任一失败、取消或关窗均恢复来源。仅成功且当前候选仍有效、非空时一次性消费 ID 并切换会话，生成新的 `manifestRevision`。同一会话的重试使用新 `requestId`。预览切源和补全元数据不修改照片 ID。正常组与示例相似组由应用按 §8.2 生成并校验 ID，核心相似组沿用原始 ID。

记录 `rootIdentity` 和各源的相对文件名、类型、设备号、文件号、大小、修改及状态变更时间（秒、纳秒）与可用标记。按应用方案 §4.1，Swift 与桥接在首次打开、复核和读取源文件时都先 `lstat`，再以 `O_RDONLY | O_NOFOLLOW | O_NONBLOCK` 打开，立即 `fstat`。核对根目录、路径和句柄的类型、设备号、文件号及已有的全部扫描属性，仅从已验证的普通文件句柄读取，读后复核，所有出口释放句柄。无写端的 FIFO 也必须在读取前识别并拒绝。

- `EINTR` 在检查取消和任务标识后重试被中断的查询、打开或读取。`EMFILE`、`ENFILE`、`ENOMEM` 等全局资源错误终止本次扫描、复核或读取，拒绝部分清单和未复核结果，按资源错误处理（桥接 code 4）。保留原 revision 和重试能力。资源错误本身不标记源或根目录失效，并发确认的变化单独处理。
- 确认失权、失踪、链接、类型、身份或版本属性变化时，初次扫描只警告并跳过该源、重新配对，根目录异常终止扫描。候选确认复核拒绝整批，接受后按 §7.3 记录输入变化。其他未能确认变化的 I/O 故障记录底层错误、中止本次操作并允许重试（桥接 code 6）。可打开且版本稳定的损坏源保留，按 §6 处理。

| 复核边界 | 每次复核范围 |
| --- | --- |
| Swift 确认真实候选后、切换会话前 | 复核扫描根目录及全部候选源，结束时再核对根目录，沿用 `importId` |
| Swift 提交提供者前、快照发布前 | 各一次整批复核，覆盖已接受的全部源及根目录，含未知日期。另按 §8.2 对照原始清单 |
| 桥接进入 `analyze` 前、正常返回后 | 各一次整批复核，覆盖已提交的全部已知日期源及根目录 |
| 单次 `fetch` 读取前后 | 只核对根目录及本张逻辑照片的全部源，含未选中的配对侧。缓存命中、回退和分块重取同样执行，不遍历其他照片 |

元数据补全及整批复核遵循应用方案 §3.2，每类在进程内各限一个执行位和一个最新等待项。逐源前后、阻塞调用返回、批间和提交前检查取消。取消等待项及时移出、释放引用并结束一次，正在执行的调用退出后才释放执行位。候选、Swift 和桥接整批复核都使用 §7.1 的同一个 `resourceCoordinator` 及其复核队列，单次 `fetch` 的局部复核由本次工作线程执行。分析所需权限保留至任务退出。跨请求或跨进程复用特征前需可靠的内容版本校验，首版限定在已复核的当前请求内使用。

### 4.2 元数据与日期

从主图索引读取普通图像的像素和元数据，RAW 时间取 ImageIO 主图属性，不借用内嵌 JPEG 的标签。按应用方案 §4.2 的顺序，跳过清单中没有的来源和无效时间。已接受的源失踪按 §7.3 处理。每一行只读同文件同标签的子秒和偏移，预览的 `viewerState` 不参与选择。

| 先后顺序 | 时间与同级文件顺序 | `captureTime.source` | 子秒 / 偏移 |
| --- | --- | --- | --- |
| 1 | RAW `DateTimeOriginal` | `rawCapture` | `SubsecTimeOriginal` / `OffsetTimeOriginal` |
| 2 | JPG/JPEG `DateTimeOriginal` | `jpegCapture` | `SubsecTimeOriginal` / `OffsetTimeOriginal` |
| 3 | 其他普通图像 `DateTimeOriginal` | `otherMetadata` | `SubsecTimeOriginal` / `OffsetTimeOriginal` |
| 4 | `DateTimeDigitized`，依次 RAW、JPG、其他普通图像 | `otherMetadata` | `SubsecTimeDigitized` / `OffsetTimeDigitized` |
| 5 | TIFF `DateTime`，依次 RAW、JPG、其他普通图像 | `otherMetadata` | `SubsecTime` / `OffsetTime` |
| 6 | 文件修改时间，配对先 JPG 再 RAW，单源取自身 | `fileModified` | 导入时固定的本地时区及该时刻的实际偏移 |
| 7 | 均不可用 | `missing` | 日期时间置 0，偏移缺失 |

显式映射 `timeSource` 和 `year, month, day, hour, minute, second`。子秒十进制右补零或截断到 9 位，缺失或无效时 `nanosecond = 0`。有效偏移设置 `hasUtcOffset = true` 和带符号分钟数 `utcOffsetMinutes`，否则为 `false` 和 0。`timeFallbackCount` 只计 `fileModified` 的逻辑照片。

按拍摄地墙上时间分日。`2026:06:18 00:00:01+09:00` 归于 `2026-06-18`。与 `dayPartitioner.cpp` 一致，日内按墙上公历秒数减已知 UTC 偏移排序，未知偏移直接比较墙上秒数，随后按纳秒和稳定 ID 升序比较。

当前核心会为空 `dayKey` 建立批次，跳过特征与照片对计算，并将成员归至正常组。为使进度分母只包含实际计算对象，适配层先分出未知日期照片，按 ID 升序生成唯一正常组。全部已知日期成员合并为一次 `analyze` 输入，核心进度分母仅含该输入。结果转为应用日期降序并在末尾补入未知日。全部未知时提供者仍按预期来源 `similarity` 返回，跳过核心、无算法版本与指纹，界面显示「全部照片日期未知，已跳过相似度分析」。未知日隐藏星期、时分秒和时间范围。`dateOnly` 始终标明尚未接入，仅已知日的示例与 §8.1 校验通过且全部提取及比较成功的结果可使用相似组空态。具体文案见应用方案 §5.2。

## 5. Objective-C++ 桥接接口设计

后续新增 `pickpickApp/bridge/similarityBridge.h`、`similarityBridge.mm` 和 `pickpickApp/services/similarityGroupingProvider.swift`，启用 ARC、C++20。头文件仅暴露 Foundation/Objective-C 类型，两个块用 `NS_SWIFT_SENDABLE` 导入为 `@Sendable`。保留显式任务句柄，Swift 封装负责异步转换。

```objc
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
@class similarityBridgeRequest, similarityBridgeProgress, similarityBridgeResult;

@interface similarityBridgeTask : NSObject
- (void)cancel;
@end

typedef NS_ENUM(NSInteger, similarityBridgeResource) {
    batchVerification, imageDecode, rawFullDecode
};

@protocol similarityBridgeResources <NSObject>
- (BOOL)claimAnalysis:(NSUUID *)reservationId requestId:(NSUUID *)requestId
                 task:(similarityBridgeTask *)task;
- (nullable similarityBridgeTask *)takeReadyAnalysis;
- (BOOL)cancelQueuedAnalysis:(NSUUID *)reservationId;
- (BOOL)reserveExecutionBytes:(uint64_t)bytes reservationId:(NSUUID *)reservationId;
- (void)finishAnalysis:(NSUUID *)reservationId;
- (void)finishCallbacks:(NSUUID *)reservationId;
- (nullable NSUUID *)acquireForRequestId:(NSUUID *)requestId
                                resource:(similarityBridgeResource)resource
                               decodeKey:(nullable NSString *)decodeKey
                                   bytes:(uint64_t)bytes;
- (void)cancelWaitsForRequestId:(NSUUID *)requestId;
- (void)releaseLease:(NSUUID *)leaseId;
@end

@interface similarityBridge : NSObject
+ (nullable similarityBridgeTask *)startRequest:(similarityBridgeRequest *)request
                                     resources:(id<similarityBridgeResources>)resources
                                 reservationId:(NSUUID *)reservationId
                                      progress:(void (NS_SWIFT_SENDABLE ^)(similarityBridgeProgress *event))progress
                                    completion:(void (NS_SWIFT_SENDABLE ^)(similarityBridgeResult * _Nullable result,
                                                                          NSError * _Nullable error))completion
    NS_SWIFT_DISABLE_ASYNC;
@end
NS_ASSUME_NONNULL_END
```

| DTO | 字段约定 |
| --- | --- |
| `similarityBridgeRequest` | 请求 UUID、图库 ID、清单 revision、原 `rootIdentity`（规范绝对路径、扫描设备号和文件号）、不可变的已知日期照片数组和版本化配置标识。正式请求以核心 `analysisConfig{}` 初始化并校验，默认并行启用条件见 §9.1，检查目标的有限变体见 §9.2 |
| `similarityBridgePhoto` | ID、图库 ID、源文件数组和拍摄时间，逐项对应 §4 |
| `similarityBridgeSourceFile` | 绝对路径、相对文件名、来源、字节数、版本、尺寸、方向以及桥接复核所需的扫描属性和可用标记。UInt64 用 `uint64_t` 或无损 `NSNumber` 表示 |
| `similarityBridgeInputChange` | 已确认的输入变化详情，独立于主错误码，含请求/图库/清单标识、作用范围、原根目录身份及源定位字段，见 §7.3 |
| `similarityBridgeCaptureTime` | 整数属性及 `hasUtcOffset`，枚举用 `NS_ENUM` 逐值映射 |
| `similarityBridgeProgress` | 绑定请求、图库、清单版本、阶段与序号。用 `uint64_t` 转存核心 `daysTotal`、`daysDone`、`photosTotal`、`photosDone`、`pairsTotal`、`pairsDone` |
| `similarityBridgeResult` | 请求、图库、清单标识、日期数组及 `algorithmVersion`、`featureFingerprint`、`evidenceFingerprint`、`configFingerprint` |
| `similarityBridgeDay` | `dayKey`、`normalMembers`、相似组数组、失败照片数组、按日内 ID 顺序的 `photoSummaries`、`timeFallbackCount` 和 §8.1 的 `pairSummary` |
| `similarityBridgePhotoSummary` | 只读 `photoId`、`analyzed`、可空 `NSNumber *usedSource`（逐值映射 `sourceKind`）、`sourceWidth`、`sourceHeight`、`keypoints`、`weakKeypoints` 和只读 `quality`。失败项的 `usedSource` 置 `nil` |
| `similarityBridgePhotoQuality` | 只读 `double` 型 `exposureGood`、`medianLuma`、`sharpness` 及整数 `activeCells`，对应 `photoQuality` |
| `similarityBridgeGroup` | `groupId`、`members`、`minPairScore`、`minPairFirst`、`minPairSecond` |

Swift 提供者向进程内唯一的 `resourceCoordinator` 调用 `reserveAnalysis(requestId, bytes)`，按 §7.1、§7.4 先取得执行或等待位及字节额度，返回与请求绑定的一次性 `reservationId`，再构造不可变 DTO。接入时由该 Swift 实例实现 `similarityBridgeResources`，随凭据传给 `startRequest`。字符串、容器和两个回调块按 `copy` 持有，数组元素及嵌套对象逐层转换为自持有的不可变值，避免浅拷贝遗留可变引用。`startRequest` 返回前固定请求内容和块。出队后在串行分析队列构造 `analysisRequest`。以下片段表示通过复核和峰值预检后的同步调用。

```cpp
pickpick::similarity::analysisRequest request;
request.photos = convertPhotos(input);
request.config = validatedConfig;
request.source = platformImageSource;
request.cancel = ownedCancelToken.get();
request.progress = forwardProgress;
const auto result = pickpick::similarity::analyze(request);
```

`platformImageSource` 是实现 `imageSource` 的 `std::shared_ptr`。任务持有 `ownedCancelToken`、平台源、权限、进度通道和回调，覆盖排队、同步分析、工作线程退出和结果拷贝。核心只借用令牌指针。工作队列在 C++ 结果存活时拷贝必要字段到独立 DTO，随后释放大型结果。禁止异步借用 C++ 引用、临时字符指针或图像内存。

进度和完成块在独立的后台串行回调队列异步调用。`startRequest` 接管成功返回非空句柄，恰有一次 `completion`，排队取消同样交付。接管前拒绝返回 `nil`，无回调，由 Swift 本地收尾。成功仅有 result，失败或取消仅有 error。异常传播的兼容性条件见 §9.1。Swift 在块内同步提取数字、字符串、数组元素、错误码、任意错误附带的 `inputChanges` 及 code 5 的 `pairFailures`，转换成独立的 `Sendable` 进度、结果或错误值，才可投递给 MainActor 或恢复 continuation。块不捕获 UI、非隔离的可变状态或裸任务句柄，不跨隔离域传递 Objective-C DTO、`NSError.userInfo` 或可变 Foundation 容器。Swift 调用方只通过 §7.1 的受锁槽访问返回的句柄。

## 6. 图像来源适配

实现 `imageSource.h` 的两个虚函数。

```cpp
bool supports(const photoAsset& asset, sourceKind kind) const override;
pixelBuffer fetch(const photoAsset& asset, sourceKind kind,
                  int maxLongEdge, int& sourceWidth, int& sourceHeight) override;
```

| `sourceKind` | 适配行为 | 当前最低来源长边规则 |
| --- | --- | --- |
| `jpeg` | `raw == false` 的普通图像，含非 JPEG。元数据和像素同取 `CGImageSourceGetPrimaryImageIndex`，按主图降采样及方向校正 | 受 `minSourceLongEdge` 限制 |
| `rawPreview` | 从 RAW 取得可验证的真实内嵌预览，测量预览自身的有效尺寸。无法确认预览时报告该来源不可用 | 受 `minSourceLongEdge` 限制 |
| `rawDecode` | 系统 ImageIO 或 Core Image 实际解码 RAW，方向校正后按需缩小。记录 RAW 解码图的有效尺寸 | `imagePreprocessor.cpp` 对此来源豁免最低长边检查 |

`supports` 根据清单做无副作用的来源预判。`fetch` 在 §4.1 规定的本张复核范围内读取、解码并复查。核心默认按 `jpeg`、`rawPreview`、`rawDecode` 顺序尝试，`minSourceLongEdge` 为 1600，传入的 `maxLongEdge` 来自 `detailLongEdge`，默认 1280。`sourceWidth`、`sourceHeight` 必须是该种来源方向校正后的缩小前有效宽高。无法确认时报告来源不可用。

传输图必须保留完整画面及长宽比，长边达到 `min(max(sourceWidth, sourceHeight), maxLongEdge)`，允许整数取整带来的至多 1 像素误差，禁止超出目标或放大低分辨率源。例如原图长边 6000、请求 1280 时需交付约 1280 像素。320 像素缩略图会损失核心细节特征，禁止以原图尺寸为其标注后复用。预算不足时等待额度或按 §7.3 报告资源错误。

`rawPreview` 沿用应用方案 §4.3 的容器读取路径。只从核验后的句柄按 RW2 的 `0x002E` 或 CR2 明确记录的独立 JPEG 区间读取，核验目录、偏移、长度、JPEG 边界与图像类型，从该 JPEG 取实际尺寸和方向，记录校正前后宽高并按目标降采样。无法确认时按 `sourceError` 继续回退。`rawDecode` 独立核对真实 RAW 解码和方向。显示侧可保留小预览或使用系统生成图，分析侧不接受这些图冒充合格内嵌预览。

普通图像沿用应用方案 §4.3 的句柄读取与后台解码流程。用已核验句柄支持的 `CGDataProvider` 或受预算限制的自有数据创建 ImageIO 源。后台绘入独立的 §6.1 位图，计入输入、临时图与转换副本的峰值。释放 ImageIO 源与文件提供者、等待读取结束，读后复核并关闭句柄后才交付像素。后续核心复制像素无需访问文件。

SDK `CGImageSource.h` 中 `kCGImageSourceCreateThumbnailFromImageAlways` 明确从完整图生成。离线 `similarityEval/imageIoSource.mm` 对普通图和 RAW 预览共用这一选项，单凭返回尺寸无法确认内嵌来源。对已独立提取的 JPEG 使用该选项时，完整图指该 JPEG 本身。

### 6.1 像素格式和内存

| 字段 | 契约 |
| --- | --- |
| `pixelBuffer.storage` | 持有整个像素内存的 `std::shared_ptr<const void>`，最后一个读取者退出时释放。所有 `data` 的可读内存在该生命周期内有效 |
| `data` | 指向缓冲首行首像素。首行为图像视觉顶部，按从左到右、从上到下顺序 |
| `width`, `height` | 正整数，EXIF 方向已校正。90°/270° 方向对应有效宽高交换 |
| `rowBytes` | 每行连续存储字节数，可包含对齐填充，至少 `width * channelCount()`。检查乘法和 `int` 转换，缓冲总长度至少为 `rowBytes * height` |
| `format` | 首版固定 `pixelFormat::rgbx8`，sRGB、8 bit，RGB 三个颜色通道并有 1 字节不使用的填充。按约定处理透明普通图像（在固定黑色背景合成） |

可使用 sRGB `CGColorSpace` 与 `kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big` 的位图上下文，确保与约定的字节排列一致。图像有效方向、色彩空间与长宽比适配在平台侧执行一次。用户旋转、预览缩放、示例帧变换和显示校色不进入核心分析图像。用带已知角落色块的非正方形图校验行序、EXIF 方向和分量顺序。

`fetch` 可从多个特征工作线程并发进入。每次解码使用独立局部状态、ImageIO 源、CGContext 和 `@autoreleasepool`。缓存复用必须核对同一文件及版本、实际 `sourceKind`、方向、完整画面、有效源尺寸、实际缓冲尺寸和 sRGB 字节格式。复用的像素须与无缓存时的解码、方向及缩放流程一致。不同处理路径生成的预览图应重新按分析要求解码。共享数据只读且持有实际存储所有权。预览与分析共用的解码资源按 §7.4 限制并发和字节数。

版本稳定的单源损坏、内嵌预览缺失、格式不支持、单图尺寸或色彩无效才按 `sourceError` 允许尝试下一来源。扫描后的输入变化、全局资源不足和取消按 §7.3 记录在任务自身，避免核心捕获单次 `fetch` 异常后误发成功。

## 7. 线程、进度、取消和错误

### 7.1 执行模型和任务所有权

`analyze` 同步阻塞，执行期间通过 `openCvThreadGuard` 调整进程级 OpenCV 线程数。应用启动时创建一个独立于 MainActor 的线程安全 `resourceCoordinator`，注入扫描、元数据、图像和分组服务。Swift 方法与 §5 的 Objective-C 协议使用同一把调度锁、同一组计数器和各类资源各自的等待队列。桥接只在串行分析队列执行核心。分析在全进程最多一个执行项和一个最新等待项，包含预留后尚在构造 DTO 的位置。只有失效的等待项可撤销，仍被有效请求占用或额度不足时，预留直接按 code 4 失败。

| 阶段 | 所有权与归还责任 |
| --- | --- |
| 预留至启动前 | Swift 按 `requestId` 预留，记录 `reservationId`。构造失败、启动前取消或 `startRequest` 返回 `nil` 时，由 Swift 在释放临时对象后按凭据调用 `releaseReservation`，归还位置与字节并本地完成一次。无凭据时无额度可退 |
| 接管 | `startRequest` 先固定请求、块和任务，再用 `claimAnalysis` 在调度锁内核对请求 ID、凭据及未消费状态，原子登记任务并转交归还责任。凭据不匹配或已消费时返回 `nil`，不登记也不回调。Swift 本地按取消或无效请求处理，`releaseReservation` 仅释放自身尚未转交的预留。接管成功后即使提前完成也返回句柄，Swift 不再归还。启动期间取消按下表处理 |
| 排队取消 | `cancelQueuedAnalysis` 与 `takeReadyAnalysis` 互斥。成功摘出时解除协调器对任务的引用，桥接封闭进度，在锁外释放清单、DTO 和进度块，用 `finishAnalysis` 归还位置与可释放的字节，立即投递一次取消，无需等前项退出。已出队时由执行路径收尾 |
| 执行及退出 | 串行队列至多挂起一次取任务操作，`takeReadyAnalysis` 只取已接管且可执行的任务，移除队列强引用。出队与进入核心前检查取消及请求标识，按 §7.4 用 `reserveExecutionBytes` 预留峰值增量。预检失败、异常、取消或正常返回均在文件调用、解码、工作线程和结果转换实际退出、释放局部资源后由桥接调用一次 `finishAnalysis`，归还执行位及已释放的字节，再唤醒下一项 |
| 回调结束 | `finishAnalysis` 保留结果、错误详情和回调占用。独立回调队列执行唯一完成块并释放最后的块和 DTO 引用后调用一次 `finishCallbacks`，归还余量。转入 Swift 快照的存储由应用继续计入常驻量 |

**共用复核与解码额度**

- Swift 服务使用协调器的异步申请入口，桥接工作线程通过 `acquireForRequestId` 进入同一队列，成功返回一次性 `leaseId`。Swift 等待挂起，原生同步等待只在后台工作线程上发生，等待期间释放调度锁。`batchVerification` 传 `decodeKey = nil`、`bytes = 0`，共用应用方案 §3.2 的一个执行位及一个最新等待项。提交请求前的 Swift 复核结束即归还。桥接在核心调用前后各调用一次 `platformImageSource::verifyBatch()`，由该方法内部申请并归还复核位。桥接调用方重复申请会占住唯一执行位。Swift 发布复核再单独申请。候选确认用 `importId` 进入同一队列。单张局部核对不占整批位置。
- `imageDecode`、`rawFullDecode` 与 Swift 图像请求共用应用方案 §4.4 的等待队列（最多 32 个不同键）。`decodeKey` 按 §4.4 的文件、版本、源种类和尺寸等字段及 §6.1 的像素格式与处理路径生成，`requestId` 仅标识申请所属的请求。预览与分析合计至多 2 个解码、其中至多 1 个 RAW 全解码，在途额度共 384 MiB。一次授予通用位、所需 RAW 位和字节。排队满时按应用方案 §4.4 清理过期项和低优先级预取，原生请求仍无法获准时报告 code 4。不得挤掉已执行的工作或静默降低分析分辨率。
- `cancel` 可从任意线程幂等调用，直接置用户取消标志和原子 `cancelToken`，用 `cancelWaitsForRequestId` 撤销并唤醒本请求的等待。致命错误置令牌时同样撤销等待。申请和唤醒均检查取消，返回 `nil` 时按取消、已有致命原因或资源不足处理。等待分析位置时不得持有复核或解码额度。实际调用退出后由取得者按 `leaseId` 调用 `releaseLease`，取消不提前归还。分析像素交付核心后由本次 `pixelBuffer.storage` 的最后持有者释放相应额度，缓存仅保留独立的像素引用，失败时由 `fetch` 释放。UI 可立即结束等待。所有归还按凭据核对归属，旧请求无权释放新请求的额度。

Swift 通过 `withTaskCancellationHandler` 和 `withCheckedThrowingContinuation` 适配桥接。每次请求使用一个可安全跨线程的任务槽。槽内同一把锁保护状态、强持有的句柄、continuation 和终态标志。使用带同步保证的 `Sendable` 封装，若 Swift 6 需要 `@unchecked Sendable`，仅限已审核所有访问路径的槽。取消处理块与完成块只捕获该槽和独立值。

| 槽状态 | 操作与转换 |
| --- | --- |
| 未注册 | 保存 continuation 后预留。若取消已先到且尚未启动，按上表释放预留并完成取消。若 `startRequest` 已发出，记录取消，等返回句柄、拒绝接管或回调 |
| 运行 | 注册句柄后可排队或执行。取消时在锁内改为已取消并取出句柄，锁外调用 `cancel()` |
| 已取消 | 迟到的句柄在锁外立即取消。已接管请求仍由唯一 completion 收尾，屏蔽进度并保留 §7.3 的失效处理。未接管请求由 Swift 本地收尾一次 |
| 已完成 | 已锁定唯一终态，清空句柄、continuation 及回调引用。若 completion 早于句柄注册，随后返回的句柄直接释放。忽略重复完成或取消 |

所有终态在锁内一次性取走 continuation、转入已完成，在锁外 `resume`。禁止持锁调用桥接、用户闭包或恢复 continuation。桥接任务自身在核心及回调结束后解除请求与块的强引用，打断持有环。Swift 返回或按 Task 取消状态转换错误前先交付 §7.3 的输入变化，MainActor 发布时再查请求有效性。

### 7.2 进度

| `analysisProgress` | 展示含义 |
| --- | --- |
| `photosTotal` / `photosDone` | 核心接收的逻辑照片数和已完成首次特征准备的张数，含首次提取失败 |
| `pairsTotal` / `pairsDone` | 已知日期内无序照片对总数与完成数，总数为各日 `n(n−1)/2` 之和 |
| `daysTotal` / `daysDone` | 提交核心的非空日期数和已完成分组的日期数 |

`similarityAnalyzer.cpp` 会在调用线程报告初始和逐日进度，`pairScheduler.cpp` 的工作线程还会持有 `progressReporter` 的锁调用进度函数。该函数只复制六个数值、关联请求与阶段、分配单调递增序号，非阻塞地写入独立的合并通道，立即返回。不得等待主线程、重新进入核心或把进度排到运行 `analyze` 的队列。采用有界的最新值缓冲，每个请求至多挂起一次排空调度，保留最大序号的值。独立回调队列负责 DTO 构造及限频交付，例如每秒 10–20 次。

元数据准备、核心计算、结果校验分阶段处理。核心内特征与照片对计算交替，使用同一阶段的三维实际计数。未知分母用不定进度，零分母不做除法，计数应在 `0...total` 内且同阶段不回退。回调队列和 MainActor 均按请求 ID、图库、清单版本、阶段、序号和未结束状态过滤，拒绝旧阶段、重复及乱序事件。取消或确定终态时封闭该请求的进度通道，丢弃待发值，完成块与已发进度在回调队列串行。即使最后计数先到，仍等快照正式发布才切换页面。

### 7.3 终态与错误映射

`imagePreprocessor.cpp` 会捕获 `fetch` 的 `std::exception` 并尝试下一来源，`pairScheduler.cpp` 也会捕获特征提取异常。`std::bad_alloc` 和 `analysisCancelled` 均可能被这些路径捕获。任务分别保存用户取消标志、首个致命原因和所有已确认的输入变化，三者独立于核心返回值。

- 桥接的版本验证、内存预检、解码与转换边界发现输入变化、全局资源失败或阻止复核的其他 I/O 错误时，以短锁记录首个致命错误码，同步设置令牌。对根目录和每个源按原清单预留变化标记，内存失败时先记固定错误码。并发复核每次确认变化都设置对应标记，已有首因、取消或令牌置位均不跳过已返回的复核结果。其余 `fetch` 在进入、等待额度及返回时检查令牌，停止后续工作。用户取消只置取消标志和令牌并唤醒等待项。
- 分析队列统一收集正常返回与实际传播至桥接边界的 C++ 异常。`std::terminate` 导致进程退出，桥接无法捕获，默认并行调用先通过 §9.1 的兼容性检查。桥接终态按首个致命原因、用户取消或 `analysisCancelled`、其余异常或映射失败、成功的顺序裁定一次。即使另一来源可读或返回完整结果，存在致命原因时仍拒绝结果。令牌因致命原因置位时保留原错误码。
- 桥接使用 `Wilbur.pickpick.similarity` 错误域及 `NSLocalizedDescriptionKey`。Swift 对取消或失效的请求不发布结果或错误提示，已记录的致命原因保留供诊断。应用层文件复核或快照校验失败走同一错误展示路径，不再调用桥接 completion。

| 原因 | 桥接结果 | 应用处理 |
| --- | --- | --- |
| 有效完整 `analysisResult` | `completion(result, nil)` | 校验后一次性发布 |
| 用户取消或无致命原因的 `analysisCancelled` | code 1，`CancellationError` | 按应用方案 §3.2 恢复，不接收旧更新 |
| 配置或清单无效、`std::invalid_argument` | code 2 | 显示输入或配置原因和返回、重试入口 |
| 已接受的源确认失权、消失、被替换、链接、类型或版本属性变化，或根目录失权、消失、身份变化 | code 3，附 `inputChanges` | 按作用范围隔离，提示重新导入，保留原会话 |
| 预算拒绝、文件描述符耗尽等全局资源错误、桥接发现的分配失败或向外传播的 `std::bad_alloc` | code 4 | 保留旧快照或返回预览，提示资源原因和重试 |
| `pairReason::computeFailed` 或其他向外传播的 `std::exception` | code 5，计算失败附 §8.1 的计数与有限诊断 | 拒绝新结果，显示算法失败原因及重试入口 |
| 无效结果、转换失败、其他未确认输入变化的 I/O 故障或未知异常 | code 6 | 拒绝新快照并记录原因，允许重试 |
| 未变化源的单侧损坏或局部不可解码 | `sourceError` 可回退，全部来源失败时核对 `dayResult.failures` | 另一侧成功则正常处理，首次完全失败的照片可逐张挑选 |

**输入变化的定位与隔离**

在全部工作线程退出后按根目录和源分别去重，任何已确认变化均随唯一错误终态放入 `NSError.userInfo["inputChanges"]`。code 3 必须有非空数组。若首因是资源失败，随后另一个已开始复核的 `fetch` 确认源变化，主码保持 code 4，仍携带该变化。纯资源错误不产生失效记录。

每个 `similarityBridgeInputChange` 携带 `requestId`、`libraryId`、`manifestRevision`、原 `rootIdentity` 及 `scope`。`source` 还须传 `photoId`、完整相对文件名和扫描时的 `contentVersion`，对应某个确切源。`root` 覆盖该 revision 全部源，无单源字段。仅在确认根目录变化时按 `root` 处理。禁止解析本地化说明推断范围。

Swift 在完成块中先将数组逐项转换成独立 `Sendable` 值，通过任务槽交给应用的串行状态入口。即使请求已取消或同一 revision 已重进，也先核对当前图库、revision、原根身份和源的扫描记录，登记匹配的失效项并清除引用。单源仅清除对应侧的缓存、画布和在途订阅，根目录变化隔离整批。旧 revision 的记录丢弃。再按活动 `requestId`、取消和页面状态决定是否改变路由、忙碌或错误提示。失效交付不依赖 Swift 调用方接收最终错误，禁止因先抛出 `CancellationError` 而丢失记录。

缓存写入、画布赋图、元数据和快照发布在最终提交时均核对所涉失效记录，拦截已通过复核但尚未投递的旧值。记录保留到该 revision 结束。Swift 自行复核得到的变化也按应用方案 §4.1 处理。

核心内部已转成照片级失败且未向桥接暴露类型的异常只按 §8.1 的摘要与失败记录处理。保留诊断原因，若需精确区分此类内部资源异常，由核心任务提供类型化信息，应用不按错误文本猜测异常类型。

### 7.4 排队与进入核心前的内存预算

Swift 提供者在构造桥接 DTO、复制请求和持有回调前，按实际照片数、源数、路径及字符串长度通过 §7.1 的 `reserveAnalysis` 预留新增常驻量，含 Swift 输入保留、DTO 深拷贝、转换期间临时副本、任务槽、块、输入变化标记和回调滞留量。将等待项、执行项及未释放的回调合并核算，已共享的存储只计一次。入队时核对额度，超出或运算溢出时在创建大对象前按 code 4 的资源错误本地收尾，不调用 `startRequest`。等待取消时立即归还已释放部分，剩余随最后引用释放。

在串行队列出队后、调用 `analyze` 前，重新按当前占用、本次配置和已知日期清单估算峰值，计入并发等待项预留及本次原生转换副本。记录本次可用的分析预算（字节）、进程基线、现有快照与预览服务已占或预留的空间、系统余量。进程中已计入基线的内存只计算一次。`execution.memoryBudgetBytes` 默认 1536 MiB，仅参与特征缓存和分块调度。`featureThreads` 和 `pairThreads` 缺省为 0，实际各按 `max(1, hardware_concurrency − 2)` 与本批任务数取小值。

对每个已知日期 d 计算照片数 `n_d`、照片对数 `p_d = n_d × (n_d − 1) / 2`，全批 `P = Σ p_d`。单张为 0 对。用检查溢出的整数运算验证核心原始乘积、逐日求和、`n_d × n_d`、容器容量和所有字节乘加。按目标架构实测 `sizeof(pairRecord)`，另算 `first`、`second`、`evidenceFingerprint`、失败原因等字符串的动态容量和分配开销，按实际 ID 长度及保守的失败记录估算留量。令 `R_d` 为当日整个照片对数组的估算字节数，`B_d` 为此前日期保留的结果、全批清单副本、索引与摘要等常驻开销。

| 阶段 | 当前实现的主要增量与峰值估算 |
| --- | --- |
| 特征与比较 | `B_d + R_d` 加上特征缓存、当前块持有的特征及重取副本、块内照片对索引、并发特征和匹配临时区、在途解码及转换缓冲。特征被工作线程持有时，缓存淘汰后仍占用内存 |
| 聚类 | `B_d + R_d + n_d × n_d × (sizeof(double) + sizeof(char))`，另计簇成员向量与索引容量。两张表见 `completeLinkage.cpp` |
| 当日组装 | `B_d + 2 × R_d` 加上分组及摘要副本。`groupAssembler.cpp` 将 `pairs` 复制到 `dayResult`，最大日的整份副本必须计入 |
| 最终转换 | 仍保留 `Σ R_d` 与全部日结果，计入同时存活的请求、原生摘要和桥接 DTO，转换完释放原生结果 |

按日和阶段取最大值并给分配器、解码器临时内存留余量。图像解码沿用应用方案 §4.4 的共享并发和字节预留，RAW 全解码至多 1 个，同时计入核心复制像素及特征线程的临时开销。`reserveExecutionBytes` 只追加未计入现有预留的峰值增量。预估的解码空间在实际申请时按同一预算记账一次，预估本身不占解码位或整批复核位。等候解码额度时响应取消。运算溢出、无法安全分配或预计超出可用分析预算时，在进入核心前以 code 4 拒绝本次分析，保留选择和旧快照，提供返回或重试。无旧快照时回预览。禁止静默拆日发布、降低分析分辨率或截断照片对。

## 8. 结果映射及一致性校验

### 8.1 `analyze` 结果映射

| C++ 字段 | 应用数据与规则 |
| --- | --- |
| `analysisResult.days` | 核心按已知日期升序返回。先校验原始顺序，再按日期降序转换到应用，末尾补未知日 |
| `dayResult.dayKey` | 原样保留 `YYYY-MM-DD`。适配层补组用空串，显示「日期未知」 |
| `dayResult.normalMembers` | 非空时创建正常组，使用应用稳定组 ID，保留原成员顺序 |
| `dayResult.similarGroups[].groupId`、`members` | 原样保留核心组 ID、组序与成员顺序，只按日内组序生成显示编号 |
| `minPairScore`、`minPairFirst`、`minPairSecond` | 按下述规则核对原始最低分和照片对。写入 `reviewGroup` 时仅处理下述上界舍入值，两个 ID 按原值传递 |
| `dayResult.photos` | 逐项复制首次提取摘要到 `similarityBridgeDay.photoSummaries`，再写入 `dayGrouping.photoSummaries`。`photoId` 与日内有序 ID 一一同序，失败项也占一项。`analyzed = false` 时将核心默认 `jpeg` 映射为 `nil`，其余字段按原值传递，失败项不展示来源和质量 |
| `dayResult.failures` | 逐个关联当日 `photoId` 和原因，按不同照片计数。首次提取失败与分块重取失败分开处理 |
| `dayResult.timeFallbackCount` | 与请求中当日 `fileModified` 的逻辑照片数逐日核对 |
| `dayResult.pairs` | 释放前逐对核验 ID、证据指纹、分值、判定、原因和同组约束，汇总 `pairSummary`。不向 UI 传整份数组 |
| `algorithmVersion`、`featureFingerprint`、`evidenceFingerprint`、`configFingerprint` | 与实际链接的核心版本、请求配置生成的三个指纹核对后写入快照 |

首次桥接 `contentDigest` 为空。已知日期照片若首次完全无法提取特征，预期 `analyzed = false`、有失败原因且进入正常组。若首次成功后特征被淘汰，分块重取失败可能同时产生 `analyzed = true` 和失败记录，先前有效的相似对仍在。首版将此组合记为重取失败，记录日期、照片 ID 与原因并拒绝本次新快照，保留旧结果。禁止擅自改写核心分组或将所有出现过失败的照片强制移至正常组。

**照片对与相似组的一致性**

桥接在释放原生 `pairs` 前完成下列核验，只新增按照片和组计的线性存储。记录结构错误供最终裁定，扫描完所有可读记录后优先处理 `computeFailed`，避免组内不可用对先被判为普通结构错误。除 §7.3 已记录的致命原因或取消外，计算失败按 code 5 拒绝，其余不一致按 code 6 拒绝。

1. 逐日核对 `photos`、组成员与输入。用日内下标建立 `photoId` 到所属组的映射，对缺失、重复或越界的成员记录错误，禁止使用无效索引。每个相似组单独维护已核对对数和最低分记录。
2. 核对 `pairs.size() = n(n−1)/2`。按 `dayResult.h` 的日内下标上三角顺序（外层 i 升序，内层 j 从 i+1 升序）核对每条记录。两个 ID 对应第 i、j 张，记录内按字典序 `first < second`。每对的 `evidenceFingerprint` 都须与 `analysisResult.evidenceFingerprint` 及本次配置生成值一致。`decision.score` 须为 `[0,1]` 内的有限值，另接受下述唯一的上界舍入值。核对 `decision.verdict` 和 `decision.reason` 并汇总下述计数。
3. 同一相似组内每一对的 `verdict` 必须为 `similar`。按 `groupAssembler.cpp`，首对初始化最低分，仅在新分值严格更小时替换，并列保留上三角遍历中最先遇到的记录。每个 m 张组须核对 `m(m−1)/2` 对。将最低记录的原始 `decision.score`、`first`、`second` 逐项与 `minPairScore`、`minPairFirst`、`minPairSecond` 精确比较。保留记录内 ID 的字典序。正常组及跨组照片对不施加组内判定条件。

4. 核心对各通道加权求和后相除。实测 `P1004755` 与 `P1004756` 返回 `1.0000000000000002`，即 `std::nextafter(1.0, 2.0)`。桥接接受这一个紧邻 1 的双精度值。第 3 项的最低分、并列顺序和对应照片对均按原始值核验。仅在构造桥接输出 DTO 时将恰好等于该值的 `minPairScore` 写为 `1.0`。更大值、负值及非有限分数按 code 6 拒绝。核心判定、阈值、成员和其他质量指标的校验范围保持原状。

**照片对可用性**

按 `pairRecord.h` 逐日生成 `pairSummary`，含 `totalPairs`、`sourceUnavailableCount`、`computeFailedCount`。后两项只统计 `pairVerdict::unavailable`，按 `pairReason::sourceUnavailable` 和 `pairReason::computeFailed` 分开计数。每类每天最多保留前 8 对的两个 ID、原因枚举和 `evidence.failureReason`（按完整 UTF-8 字符截至 256 字节）。未知组合按无效结果拒绝。`uncertain` 属于已完成比较。

- `pairEvaluator.cpp` 可将匹配或配准中的异常记为证据不可用，`decisionPolicy.cpp` 将准备阶段成功的此类记录判为 `computeFailed`。任一天 `computeFailedCount` 非零均按 code 5 拒绝本批新快照。`NSError.userInfo["pairFailures"]` 携带失败日期和各自的 `pairSummary`，保留旧结果并显示「相似度计算失败，N 对未能完成计算」，N 取全批 `computeFailedCount` 之和。即使两张首次摘要成功、`failures` 为空且对数正确也执行该检查。
- 首次提取失败允许发布正常组及其余有效分组。排除重取失败后，`sourceUnavailable` 必须关联至少一张首次失败照片，且涉及首次失败照片的每一对都应归入此类。设当日共 n 张、首次失败 f 张，核对不可用对数为 `n(n−1)/2 − (n−f)(n−f−1)/2`，不足两张按零对计算。按应用方案 §5.2 同时提示未分析张数、未比较对数，全部失败时显示「当天全部照片均未能分析，仅逐张挑选」。有待比较的照片对而全部不可用时标明「当天没有完成任何照片对比较」。上述不完整日期不显示分析完成或无相似照片的结论。

`rescore(photos, records, config)` 只返回 `std::vector<dayResult>`，不读取图像，缺失照片对按 `unavailable` 处理。当前 `assembleDay` 接收空摘要、空失败数组，返回值不含外层版本与指纹，也没有取消令牌或进度回调参数。首版发布路径不接受 `rescore`，后续另行约定输入记录、摘要恢复和执行语义。

### 8.2 发布前校验

1. 调用方绑定预期来源和 `requestId`、`libraryId`、`manifestRevision`，核对返回值及当前任务状态。进入提供者前及发布时都按应用方案 §7 将补全请求与已接受的原始清单逐项比较，含 `rootIdentity`、照片数、预览顺序、非空且唯一的 ID、所属图库、显示名、源数量、相对文件名、路径、类型、扫描属性、可用标记和 `contentVersion`。只允许补全真实照片的 `captureTime`、原始宽高和 EXIF 方向。核对通过后才按日期分出核心输入，原生日期须恰好按升序覆盖提交的已知日期，逐日 `photos` 的 ID 序列与输入排序结果完全相同。
2. 应用层共用 [开发方案](../plan/20261222_appFramework.md) §7 校验。对照清单检查日期集合、日期降序与未知日末位、每日完整有序 ID、回退数、失败照片归属。禁止空日、重复日期和额外成员。
3. 组 ID 非空且全局唯一。每天至多一个非空 `normal`，每个 `similar` 至少两张。逐个核对成员 ID 非空、属于当日、在日内序列中的下标严格递增。相似组按首张下标递增。逐项统计归属，恰好覆盖输入一次，拒绝跨日、重复或遗漏。所有正常组及示例相似组均复用应用方案 §3.1 的 `stableGroupId`，按 `normal` 或 `sampleSimilar` 命名空间、图库、日期和升序成员 ID 重算并比对。核心相似组 ID 与原生值核对，原样传递。
4. `dateOnly` 每日和任何来源的未知日必须只有一个覆盖全日的正常组。`sample` 再与预置场景逐项核对。`dateOnly`、`sample` 和未知日均要求 `photoSummaries = nil`、`pairSummary = nil`、无最低分信息、核心失败列表为空。完全跳过核心时，包括 `similarity` 全部未知日期，快照中的 `algorithmVersion`、`featureFingerprint`、`evidenceFingerprint`、`configFingerprint` 必须逐项缺失。
5. 执行核心时核对版本及三个指纹。每个已知日均须有与当日 ID 等长同序的 `photoSummaries` 和 `pairSummary`，单张日期也须有零对汇总。按 §8.1 核对对数、失败计数、首次摘要及失败记录，要求 `computeFailedCount = 0` 且无重取失败。`analyzed = true` 的来源须存在、枚举合法且匹配源类型，`sourceWidth`、`sourceHeight` 为校正后缩小前的正尺寸。失败项必须无实际来源且有对应失败记录。`keypoints`、`weakKeypoints` 非负，`quality` 中 `exposureGood`、`medianLuma`、`sharpness` 为 `[0,1]` 内的有限数，`activeCells` 为 `0...64`。每个核心相似组均有通过原生核验的最低分和对应照片对，转换后仍须是 `[0,1]` 内的有限值和两个不同的组内 ID。
6. 发布前后台复核所有源的轻量版本，MainActor 在最终提交时核对任务、会话、清单版本、根目录及全清单失效记录。有效结果整批提交。先按 §7.3 处理同版本输入变化，再丢弃迟到请求的业务结果。当前请求的非法清单或结果记录具体失败项、结束忙碌并显示失败，保持原快照、选择、定位和历史。

例如本地图库 `libraryId = L1` 有以下五名成员，拍摄时间顺序已显示。未知日期成员由适配层直接组织，其余交给核心。

| `photoId` | `dayKey` | 拍摄时间 |
| --- | --- | --- |
| p1 | 2026-06-18 | 06:14:00 |
| p2 | 2026-06-18 | 06:14:01 |
| p3 | 2026-06-18 | 07:20:00 |
| p4 | 2026-06-17 | 11:11:00 |
| p5 | 空 | 日期未知 |

核心对 p1、p2 判为相似时，以下 JSON 仅列出应用的成员视图。ID 为示意值，省略版本、摘要及其他校验字段。

```json
{
  "source": "similarity",
  "requestId": "<当前请求 UUID>",
  "libraryId": "L1",
  "manifestRevision": "<当前清单 UUID>",
  "days": [
    {"dayKey": "2026-06-18", "normalMembers": ["p3"], "similarGroups": [{"groupId": "g1", "members": ["p1", "p2"]}]},
    {"dayKey": "2026-06-17", "normalMembers": ["p4"], "similarGroups": []},
    {"dayKey": "", "normalMembers": ["p5"], "similarGroups": []}
  ]
}
```

本期日期提供者对同一清单返回 6 月 18 日的正常成员 `[p1,p2,p3]`、6 月 17 日的 `[p4]` 和未知日 `[p5]`，来源为 `dateOnly`。两种快照切换时通过相同的校验与组卡片构造逻辑。

### 8.3 与选片会话的关系

- 普通 App 在图库会话内复用已有快照。独立检查程序通过应用方案 §9.1 的 `appStore.reanalyzeForCheck` 在同一 revision 重新分析，原快照与历史保留到新快照成功发布。按稳定 `photoId` 保留 `photoReviewState`（包括 `liked`、`likeRevision` 和显示偏好）。按新组顺序筛出 `pending`。仅组 ID、类型和完整有序成员都相同的组沿用历史和模板，变化组清空历史与模板。
- 卡片状态和组内进度由 `disposition` 与待选数推导。全部待选显示开始，部分待选显示继续，待选为零显示已完成并可进缓冲页。撤回按钮、`⌘Z` 和缓冲页撤回提示仅在当前组有历史时可用。历史为空的完成页只提供返回。
- 重组后仅剩一名待选的相似组使用单图决定。发布新快照不产生用户事务。首次新事务只撤回本步，保留重组前的照片决定。预览筛选定位按应用方案 §3.3 执行。
- 双图事务先保存原模板，按应用方案 §6 记录本步弹窗选择并处理当前操作。出队后只剩一张时用它覆盖模板并在同一步自动保留，直接清空队列时沿用原模板。仅有 `autoKept` 且处理三张才显示自动提示。撤回恢复事务开始前的模板。应用方案 E06 两条路径的最终封面依次为 4141、4140，第二条首次撤回后为 4139。
- 成功接受重新导入的清单或更换图库才产生新的会话。未来增加磁盘持久化时按图库及照片稳定 ID 独立保存状态，并核对文件清单与数据版本。

## 9. 接入构建与实施步骤

当前 `similarityCore/CMakeLists.txt` 建立静态目标 `similarityCore`，通过 `PUBLIC` 传递 OpenCV 依赖。`PICKPICK_OPENCV_DIR` 只追加搜索前缀。静态归档本身不包含供独立 Xcode 工程直接使用的传递链接清单。后续接入在应用侧消费现有目标，保持 `similarityCore/` 和 `3rdPart/` 只读。

### 9.1 接入前兼容性检查与应用侧消费目标

接入前由并行核心任务核对 `similarityCore/src/parallelFor.h`。当前实现先在循环中构造多个 `std::thread`，循环结束后才逐一 `join`。已有线程启动后若下一次构造抛出 `std::system_error` 或分配异常，栈展开销毁仍可 `join` 的线程会触发 `std::terminate`。应用内桥接只能转换实际传播到边界的异常。

启用进程内默认并行调用前，须由核心任务确认修复并提供对应版本与独立进程的失败路径记录。在至少一个工作线程启动后触发后续线程创建失败，分别覆盖系统资源和分配失败，核对停止派发、回收全部已启动线程、异常正常传播、进程存活及下一次调用可执行。桥接联调再核对传播的 `std::system_error` 和 `std::bad_alloc` 分别按 §7.3 交付一次 code 5 和 code 4，保留旧会话。确认前不启用默认并行分析，应用主体仍可独立使用日期及示例提供者。此项由核心任务处理，应用工程不修改核心。

在应用侧 `pickpickApp/bridge/` 建立 CMake 包装工程。`photoFeatures::memoryBytes()` 对空的弱纹理描述子调用 `cv::Mat::elemSize()`，在本机预编译 OpenCV 4.14.0 的 Debug 头文件检查中触发 `res != 0` 断言。包装工程仅为 `similarityCore` 静态库的 Debug 配置私有定义 `NDEBUG`，保留调试符号。桥接、检查工具和应用本身沿用各自的调试配置。核心对空描述子显式处理后可移除该定义并复测。通过 `add_subdirectory("${coreRoot}" "${CMAKE_CURRENT_BINARY_DIR}/core" EXCLUDE_FROM_ALL)` 引用核心。建立实际调用桥接和核心版本接口的可执行目标 `similarityLinkCheck`，用 `target_link_libraries(similarityLinkCheck PRIVATE similarityCore)` 消费依赖，启用 Objective-C++、ARC、C++20 和所需系统框架。用 CMake File API 请求该目标的 `codemodel-v2`。接入时在项目根目录执行以下命令。

```bash
set -eu
buildRoot="$PWD/.tmp/appFramework/$(uuidgen)/similarityBuild"
opencvRoot="$PWD/3rdPart/opencv"
for configuration in Debug Release
do
  buildDir="$buildRoot/$configuration"
  mkdir -p "$buildDir/.cmake/api/v1/query"
  touch "$buildDir/.cmake/api/v1/query/codemodel-v2"
  cmake -S pickpickApp/bridge -B "$buildDir" -G 'Unix Makefiles' \
    -DcoreRoot:PATH="$PWD/similarityCore" -DCMAKE_BUILD_TYPE="$configuration" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
    -DPICKPICK_OPENCV_DIR:PATH="$opencvRoot" \
    -DOpenCV_DIR:PATH="$opencvRoot/lib/cmake/opencv4"
  cmake --build "$buildDir" --target similarityLinkCheck --parallel --verbose
  "$buildDir/similarityLinkCheck"
done
```

1. 包装工程核对缓存和实际解析的 `OpenCV_DIR` 规范路径、`OpenCVConfig.cmake`、版本（本机为 4.14.0）及导入目标归档的绝对路径。记录配置、核心来源版本和归档 SHA-256。核对 `core`、`imgproc`、`imgcodecs`、`features2d`、`calib3d`、`flann`，包括 `OpenCVModules.cmake` 引入的图像编解码、加速等静态依赖。
2. 从 `.cmake/api/v1/reply/` 的索引、codemodel 和对应配置的 `similarityLinkCheck` 目标读取 `link.commandFragments`。按原顺序保留库、搜索路径、框架及相关链接选项，将相对归档路径转换为绝对路径，保留重复项和引号。核对 `--verbose` 的真实链接行和 C++ 驱动隐式链接的 `libc++`，应用侧显式加入 `-lc++`。按配置生成 `$buildDir/similarity.rsp`，排除检查程序自身对象和输出路径。Xcode 将 `PICKPICK_LINK_DIR` 指向本轮 `buildRoot`，通过 `OTHER_LDFLAGS = $(inherited) "@$(PICKPICK_LINK_DIR)/$(CONFIGURATION)/similarity.rsp"` 引入。桥接实现由应用目标另编译一次，配置 bridging header 和 `similarityCore/include`。
3. 对最终清单的每个静态归档（含核心及所有传递依赖）执行 `xcrun lipo -archs` 及 `xcrun otool -arch arm64 -l`，逐成员核对 macOS 平台与 `LC_BUILD_VERSION` 的 `minos` 或 `LC_VERSION_MIN_MACOSX` 的 `version`，要求包含 arm64、最低版本不高于 14.0。记录缺失或不兼容的成员。Xcode 设置 `LD_GENERATE_MAP_FILE=YES` 并保存两套配置的链接映射、最终链接行和 `otool -L` 动态依赖，核对实际选入的静态库和对象。依赖不匹配时交由对应任务处理。
4. 核对 `version.h` 的 `kAlgorithmVersion`、`kFeatureVersion` 和经 `validate()` 的版本化 `analysisConfig`。在消费目标与 App 运行时对照算法版本、`featureFingerprint`、`evidenceFingerprint`、`configFingerprint`，确认应用收到本次链接与配置的结果。初次接入使用核心默认配置，Swift 不复制算法阈值。

### 9.2 正式桥接下的 Swift 集成检查

应用方案 §9.1 的纯 Swift 命令适用于本期。后续在 `pickpick.xcodeproj` 增加 macOS 命令行目标和共享 scheme `appFlowCheck`。编入与 App 相同的生产 Swift 文件（含 `similarityGroupingProvider.swift`、`appStore`、校验及选片实现）和 `pickpickApp/bridge/similarityBridge.mm`。排除 `pickpickApp.swift` 和 `similarityLinkCheck` 的入口，唯一的 `@main` 来自 `pickpickAppChecks/appFlowCheck.swift`。

- 两个 Xcode 目标共用导入 `similarityBridge.h` 的 `SWIFT_OBJC_BRIDGING_HEADER`、`similarityCore/include` 搜索路径、ARC、C++20、arm64、macOS 14.0 部署设置和 Swift 6 完整并发检查。各自编译一次 Objective-C++ 源，按 §9.1 引入对应配置的 `similarity.rsp`、`libc++` 及所需系统框架，包括 Foundation、ImageIO、CoreGraphics、AppKit 和 SwiftUI，使用 Core Image 时同时链接 CoreImage。
- 仅检查目标启用 `appFlowCheck` 编译条件。Swift 条件见下方命令，检查目标的 `GCC_PREPROCESSOR_DEFINITIONS` 加入 `$(inherited) appFlowCheck=1`。该目标保留应用方案 §9.1 的 `appStore.reanalyzeForCheck`，可对同一已接受清单绑定 `dateOnly` 或 `similarity` 发起新的生产请求。检查目标按 `requestId` 登记输出位置和下表的配置标识，工作队列在同一次 `analyze` 正常返回后、转换任何结果 DTO 前，直接从原生结果按 §10.1 写出 `--output` 下的 `native/<requestId>.json`，再沿用正式转换和发布路径。写入失败时报告错误并非零退出。普通 App 和联调 App 均不编入这些检查入口。
- 仅实际 App 的联调构建启用 Swift 条件 `similarityIntegration`。在 §9.1 兼容性检查通过后，以 `--similarityIntegration` 启动此构建，真实图库显式装配 `similarityGroupingProvider`，示例仍用 `sampleGroupingProvider`。验收前无该参数时真实图库使用 `dateOnlyGroupingProvider`。缺少编译条件时启动参数无效。记录配置、启动参数、实际提供者、请求 ID 与发布来源，按这些记录确认走到目标路径。

检查程序运行 §10 时按场景逐次选择下表标识。Objective-C++ 从 `analysisConfig{}` 构造变体，统一调用生产 `validate()`、预算检查和错误映射。记录有效配置的三个指纹，Swift 仅选择标识。正式与联调 App 均使用 `coreDefault`。

| 标识 | Objective-C++ 的处理 |
| --- | --- |
| `coreDefault` | 采用核心默认算法参数，执行线程数按 §1 指定的 2 配置。其他检查配置也沿用此执行限制 |
| `jpegOnly`、`rawPreviewOnly`、`rawDecodeOnly` | `preprocess.sourceOrder` 分别只含 `sourceKind::jpeg`、`sourceKind::rawPreview`、`sourceKind::rawDecode` |
| `rawHighMinimum` | 只保留 `rawDecode`，将 `preprocess.minSourceLongEdge` 设为 6001，高于 §10.2 样本的有效长边 6000 |
| `emptySourceOrder` | 清空 `preprocess.sourceOrder`，由 `validate()` 抛出 `std::invalid_argument`，映射 code 2，拒绝进入核心 |

完成 §9.1 两套配置的响应文件和兼容性检查后，在同一 shell 和项目根目录执行以下步骤。

```bash
set -eu
for configuration in Debug Release
do
  test -s "$buildRoot/$configuration/similarity.rsp"
  for scheme in pickpick appFlowCheck
  do
    if test "$scheme" = pickpick
    then
      condition=similarityIntegration
    else
      condition=appFlowCheck
    fi
    xcodebuild -project pickpick.xcodeproj -scheme "$scheme" -configuration "$configuration" \
      -destination 'platform=macOS,arch=arm64' -derivedDataPath "$buildRoot/derivedData" \
      PICKPICK_LINK_DIR="$buildRoot" CODE_SIGN_IDENTITY=- LD_GENERATE_MAP_FILE=YES \
      SWIFT_ACTIVE_COMPILATION_CONDITIONS="\$(inherited) $condition" \
      SWIFT_VERSION=6 SWIFT_STRICT_CONCURRENCY=complete build
  done
  products="$buildRoot/derivedData/Build/Products/$configuration"
  checkRoot="$buildRoot/$configuration/checks"
  mkdir -p "$checkRoot/native"
  "$products/appFlowCheck" --app "$products/pickpick.app" \
    --input /Users/wilbur/project/lumix261220 --output "$checkRoot"
  xcrun otool -L "$products/appFlowCheck"
  xcrun otool -L "$products/pickpick.app/Contents/MacOS/pickpick"
  open -n "$products/pickpick.app"
  open -n "$products/pickpick.app" --args --similarityIntegration
done
```

### 9.3 接入顺序

按 §5 建立 DTO 与任务适配，按 §6 实现平台图像源，按 §7 接入独立回调、取消及预算检查，最后由 `similarityGroupingProvider` 补齐未知日期并通过 §8 校验。先通过 §9.1，再按 §9.2 在联调构建显式启用真实相似分组并运行 §10。验收通过后才将面向用户的真实图库默认提供者切换为 `similarityGroupingProvider`，以无联调条件、无启动参数的构建复查实际提供者、分组及比较入口。示例继续使用预置分组。Metal 优化归核心算子和平台像素适配边界。

## 10. 联调验收矩阵

后续联调沿用应用方案 §9 的独立检查程序、运行目录、真实文件和实际 App，按本文 §9.2 编译并链接正式桥接。不使用任何测试框架或 Mock。每轮保存构建命令、原始输入来源、清单及版本、日期顺序、配置、日志和未执行条件。真实 CR2、特定 RAW 内嵌预览、设备或权限未具备时分别记录具体缺项。

### 10.1 同一输入的结果对照

1. 应用侧检查程序只扫描一次。保留原始清单及生产 Swift 补全请求的 `requestId`、`libraryId`、`manifestRevision`、`rootIdentity`、`photoId`、完整源列表与版本、拍摄时间和预期日内顺序，记录提交的配置及平台图像源。分出未知日，对其余输入走正式桥接调用。
2. 通过 §9.2 的检查入口从这一次 `analyze` 返回的 `analysisResult` 写出 `native/<requestId>.json`。包含三个请求标识、原生日期顺序、逐日 `photos` 的 ID 顺序与首次摘要全部字段、`normalMembers`、各相似组的原始 ID、有序成员、最低分及对应照片对、失败及回退数、`pairSummary`、版本和三个指纹。浮点值按可往返还原的精度输出。直接遍历原生记录，不复制整批 `pairs`，不再次分析。
3. 对照实际发布到 `appStore` 的 Swift 快照，按 §8 核对日期从升序到降序的转换，逐日逐组逐项比对，禁止先对两端成员重新排序。`native` 文件保留原始 `minPairScore`。原值恰为 `Double(1).nextUp` 时，断言 Swift 值为 `1.0` 并记录转换，其他分数精确比对。逐张比对 `photoSummaries` 的 `photoId`、`analyzed`、`usedSource`、有效宽高、两项关键点数和四项质量值，失败项检查原生默认来源在 Swift 为 `nil`。正常组 ID 按应用规则另验。未知日期补组、全未知跳过、摘要与版本字段的缺失及进度分母单独核对。

`clusteringCheck`、`pipelineCheck`、`similarityEval` 可作独立核心检查。现有 `similarityEval` 直接扫描 JPEG 和其支持的一组 RAW 扩展名，按 stem 归并并用作照片 ID，图库 ID 为传入的文件夹路径，`--ids` 仅筛选已有 ID。它的配对、时间和平台来源规则与应用有差异，直接传入同一目录不能用于 S03 的组 ID 或顺序对照。

### 10.2 场景与通过条件

**来源与摘要**

S04 使用应用方案 §9.2 的独立文件。以 `P1004658.RW2` 在禁用全解码时按容器记录取得 JPEG，核对偏移 6144、长度 540013、1920×1280、方向 8、校正后 1280×1920，默认分析目标长边 1280，交付约 853×1280。再按 E03 开放全解码额度，观察显示长边升级到 2560。另以 `rawDecodeOnly` 单独验证 6000×4000 主图校正后为 4000×6000。运行 `rawHighMinimum`，记录单独指纹，核对 `rawDecode` 的豁免，正式配置保持不变。真实低于 1600 的内嵌预览单列实物检查。

`times/f.HEIC` 两帧为 800×600、1440×1200，读回主图索引 1、长边 1440。该单源在默认门槛下首次提取失败，进入正常组。另用 `lowPair/small.JPG`（长边 1200）和同名 RW2，默认次序先因长边不足跳过普通图，再成功使用 `rawPreview`。从 `appStore` 已发布的 `photoSummaries` 按 §10.1 逐字段比对。`f.HEIC` 的 `analyzed = false` 且 `usedSource = nil`，`small` 的 `analyzed = true`、`usedSource = rawPreview`，有效尺寸为 1280×1920。

**同一清单上的重新分析**

S05–S08 中验证旧结果保留或重组的每个场景都先独立接受一份清单，成功发布日期快照，进入组内至少提交一次真实保留操作，记录原 revision、快照、定位、选择和非空历史。然后用 §9.2 的 `appStore.reanalyzeForCheck` 绑定 `similarity`，在同一 revision 上发起新 `requestId`。取消、复核失败、非法结果及预算拒绝后，核对原状态并在原组实际撤回。成功重组按 §8.3 分别核对变化组和不变组。验证核心相似组沿用历史时，先在成功发布的相似组提交决策，再用同一配置重新分析并实际撤回。

**取消、资源与输入变化**

S05 和 S06 使用 136 对真实文件的独立副本，记录分析队列、回调队列和 MainActor 三处的单调时钟时间。仅检查目标可在生产操作的指定阶段暂停和继续。

- S05 在 `rawDecodeOnly` 已进入 RAW 全解码且尚未释放额度时取消，立即经当前会话弹窗返回预览，请求需全解码的高分辨率 RAW，随后再次发起分析。必要时在旧调用返回后、归还额度前暂停，观察预览已入队再放行。按全进程记录 `reservationId`、`leaseId`、申请、接管、释放、队列长度和字节峰值。旧调用持有额度期间不得授予第二个 RAW 全解码位。核对 Swift 与原生共用的复核执行和等待各至多 1，合计解码至多 2、RAW 全解码至多 1、在途至多 384 MiB、等待至多 32 个不同键，最终只发布最新请求。另覆盖构造 DTO 中途失败、启动前取消、接管拒绝、排队取消及回调滞留，逐项核对 §7.1 的归还责任和最终余额。
- S06 各变化类型和阶段分别新建副本与会话，计算期间变化以真实非终态进度触发，并确认变化早于 `analyze` 退出。另在本张 `fetch` 读取后复核前、核心返回后整批复核前、Swift 发布复核前分别触发，记录首次检测位置。沿用应用方案 E02，在桥接整批复核、`fetch` 的 `lstat` 与 `open` 间替换无写端 FIFO，确认拒绝、退出及下一请求可执行。独立进程再按 E02 临时限制描述符，分别触发纯 `EMFILE`，核对 code 4、无新增失效记录，恢复后原 revision 重试成功。
- S06 在有两个并发 `fetch` 的独立进程中，让其中一个对已替换的配对侧完成系统查询，暂缓登记。另一个先在打开时遇到 `EMFILE`，记录主因 code 4，恢复额度后放行前者登记变化。核对唯一终态仍为 code 4，`inputChanges` 含正确的根身份、源和版本。另在旧终态交付前取消并在同一 revision 重进。确认旧记录清除该侧缓存、画布和订阅，已复核的迟到图像无法写回，新请求的路由、忙碌和提示不被旧回调改写。换新 revision 后再投递旧记录，确认不影响新会话。

**结果拒绝与负载**

S06 扫描前损坏的样本仅保留指定源的前 8 字节。

S06 另取同日两张可读的真实照片，用独立活动请求取得两个 `analyzed = true`、`failures` 为空、仅有一对的原生结果。仅在检查程序的异常用例中，于正式转换前从该真实记录派生唯一照片对不可用的输入，保持两张摘要、对数及失败数组不变，按 §8.1 设置 `evidence.available = false`、准备完成、匹配失败、失败原因及 `decision` 的 `unavailable`、`computeFailed`。用生产结果校验和错误映射检查拒绝路径，单独记录为派生输入，S03 的原生对照保持原样。全部来源失败则使用同日两张均只含损坏源的实物，另取一张损坏和两张成功的同日实物核对部分失败。将损坏副本的修改时间固定在可读照片的拍摄日，核对按导入时区解析后确属同一天。

S06 在同日两张照片的真实相似组上，分别将唯一照片对及组内最低分同时派生为 `1.0`、`Double(1).nextUp`、`Double(1).nextUp.nextUp`、负值、NaN 和无穷值。前两项通过且 Swift 最低分均为 `1.0`，后四项按 code 6 拒绝。保留原生结果文件，单独记录派生值和校验结论。

S06 再以同一张有纹理的真实 JPG 制作三个不同名称的同日副本。先确认核心实际返回至少三名成员的相似组，记录组内各对和并列最低分的首对。保留原生对照，每轮以独立活动请求在正式转换前单独派生一项变化。将一个组内判定改为 `different` 或 `uncertain`，只改最低分为另一合法数值，只改最低分照片对为另一组内对（含并列时的后续对），只改一对的 `evidenceFingerprint`，或使一对分值非有限。各轮都需命中对应校验并按 code 6 拒绝。另将组内一对按上段改为 `computeFailed`，核对优先返回 code 5。对发布前的 Swift 结果再覆盖摘要漏项、错序、失败项带来源和质量值越界。

S07 用同日三个有纹理的同源副本，先确认实际分析能生成三张相似组。每轮从独立日期快照开始，在正常组依次保留三张或只保留前两张，再对原清单发起真实分析，核对变化组有零张或一张待选。相同组的撤回另用同日四张副本，先在日期组保留首张，进入实际生成且仍有三张待选的相似组，留右侧后重新分析，核对原组保留历史并实际撤回。

S08 的负载以 136 个真实 JPG 按原名排序循环取用，文件名前缀保留轮次。单日用 2026 年 6 月 18 日，多日按轮次分别用 16、17、18 日。按上述同一清单路径检查成功或预算失败后的状态。

| 编号 | 数据和操作 | 验收要求 |
| --- | --- | --- |
| S01 | 扫描应用方案 `scan/`、`access/`、`formatsA/`、`formatsB/`、实际 JPG/RW2、可用 CR2 和 `names/` 中的中文名文件，逐项转换 DTO | 根目录规范路径与扫描身份、照片数、ID、UTF-8 路径、相对文件名、配对、源类型、版本、字节数、尺寸、方向和拍摄时间均对应原清单。按 E02 核对大小写配对、同一路径重导入和不同根目录的 ID。初始无权成员只警告并跳过，可用侧独立提交 |
| S02 | 使用 `times/` 和 `pairedTimes/`，对每组配对分别显示 JPG 和 RAW 后进入首次挑选，再运行混合与全部未知日期派生输入 | 时间来源、墙上日期、子秒、偏移、回退数、同纳秒 ID 序与无效日期回退均符合应用方案 §9.2。未知日期仅在末尾正常组，无核心摘要。全部未知时核心调用为零，无算法版本、指纹和算法完成提示 |
| S03 | 使用本机 136 对 JPG/RW2 的同日连拍和含不同场景的独立副本，执行 §9.2、§10.1 | 将本次 `native/<requestId>.json` 与正式 `appStore` 发布结果逐项比对，核对日期、全部 `photoSummaries` 字段、组 ID、组序、成员、最低分及照片对、失败、照片对统计和指纹。用显式启用相似分组的联调 App 完成真实组内左右对比 |
| S04 | 按 §9.2 依次运行 `jpegOnly`、`rawPreviewOnly`、`rawDecodeOnly`、`rawHighMinimum`、`coreDefault`。用带角落色块的非方图、EXIF 1–8、`f.HEIC`、`formatsA/`、`lowPair/`、不同分辨率内嵌预览与真实 RAW。分别冷缓存、仅有 320 像素缩略图及已有合格图像时读取 | 对照 `appStore` 已发布的全部 `photoSummaries` 字段。记录每次读取路径、有效源校正前后尺寸、目标及实际像素尺寸、方向、通道和实际来源。核对 §6 尺寸公式、HEIC 单源失败、低分辨率 JPG 回退到 `rawPreview`、小预览回退和 `rawDecode` 豁免，缓存冷热所得同源分析像素和结果一致 |
| S05 | 记录进入与退出 `analyze`、进度送达和终态时刻。在启动前、句柄注册前、排队中、计算期间和结果返回前后取消。用长批次占用执行位，确认新请求已排队后取消并立即重进，至少连续三次，最后一次放行。另将排队预算调低至无法容纳一个 DTO，执行上述旧 RAW 调用与预览、再次分析的交叉检查 | 计算期间主线程收到有实际完成量的非终态进度。分析执行与等待峰值各 1，记录排队字节及全进程复核、解码峰值。等待取消在前项退出前完成且不进入核心，清单、DTO、句柄、块及预留均释放。超预算在构造 DTO 前拒绝。每个接管成功的请求有一次 completion，未接管的无回调，每个 continuation 恢复一次。旧进度、乱序及终态后回调无效，最终仅最新请求发布 |
| S06 | 扫描前分别损坏配对一侧、两侧及部分或全部照片。执行上述照片对、组和摘要拒绝检查，覆盖应用方案 E02 变化矩阵、未选用配对侧失权、根目录替换及资源失败与输入变化交错。使用 `emptySourceOrder` 和 E04 的活动请求错误，另从真实结果派生首次成功却有失败记录的组合 | 初始单源损坏可回退。部分失败 1 张、2 对未比较，全部失败 2 张、1 对未比较，按 §8.1 提示且可逐张挑选。唯一对 `computeFailedCount = 1` 返回 code 5，拒绝新结果。桥接以输入变化为首因返回 code 3，资源失败先到时 code 4 仍携带后续确认的变化。Swift 检测按同结构处理。精确核对变化侧和版本，仅清除该源，另一侧可看。根目录变化隔离整批，迟到图像不得回写。非法配置 code 2。重取失败、非法清单或快照均拒绝，保留原快照、历史和选择 |
| S07 | 通过 `reanalyzeForCheck` 对同一清单再次分析。相同核心组先实际提交再重算并撤回。另从日期快照分别处理全部或留一张待选，调用真实分析形成变化组 | 相同组保留历史。变化组历史清空，照片状态不变。零待选显示完成，缓冲页顶栏可返回、撤回禁用且隐藏帮助。一张待选显示继续和原进度，单图明确决策后仅能撤回这一步 |
| S08 | 取 `load/` 的 408 张独立副本，用 ImageIO 保留真实图像并写入同日或三日各 136 张的 Original 时间。再以 1000 张同日独立副本及低于预估值的应用分析预算验证超限 | 分别核对单日 83028 对、多日每天 9180 对合计 27540 对、超限预估 499500 对。记录各日对数、预算、估算及实测进程峰值、各阶段耗时、并发、取消至 UI 恢复及核心退出延迟。按 §4.1 分别记录 Swift 整批、桥接整批、逐次 `fetch` 的调用数、复核源数和耗时，单源每次 `fetch` 前后合计核对 2 次源，配对 4 次，重取另计。超限在进入核心前拒绝且旧快照可恢复、原组可实际撤回 |
| S09 | 反复切换 JPG/RAW、旋转、缩放、喜欢筛选和预览模式，再查看同一快照 | 切源和显示操作不改变拍摄日期、组 ID 或固定成员。喜欢定位及撤回按应用方案执行 |
| S10 | 按 §9.1 先核验线程部分创建失败的回收及异常传播记录，再按 §9.2 以 Swift 6 完整并发检查、arm64 Debug / Release 构建，分别带与不带联调参数启动 App 并运行 `appFlowCheck` | 核对两次启动的实际提供者、发布来源和示例分组。检查进程存活、唯一失败终态及后续请求可执行，检查两个块的 `@Sendable` 导入和隔离边界。核对 OpenCV 解析目录及版本、全部静态归档架构与最低系统版本、两个目标的响应文件、链接映射、动态依赖、运行时版本与指纹，确认 bundle 资源可读 |
