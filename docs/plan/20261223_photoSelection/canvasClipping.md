<!--
version: 1.0
author: wilbur
decription: 选片问题 5 的画布裁剪、命中区域与缩放验收方案
-->

# 5. 将放大图像限制在各自的画布中

[调查记录](../../codeReview/261223_photoSelectionDiagnosis.md) · [审核结论](../../codeReview/261223_photoSelectionSolutions.md) · [原图显示](rawDisplay.md)

## 决策

在创建 AppKit 视图时明确开启边界裁剪，绘图函数在变换前裁剪到本地边界。所有主图入口共用此规则。照片完整解码后，画布只绘制当前可见部分。裁剪不修改图像数据、解码尺寸或最大放大倍率。

## 实施位置

1. 在 [canvasSurface.makeNSView](../../../pickpickApp/views/photoCanvas.swift#L192) 创建 `canvasImageView` 时设置 `clipsToBounds = true`。本机 AppKit SDK 的 `NSView.h` 第 283–285 行注明该属性自 macOS 10.9 可用，一般视图从 macOS 14 起默认关闭。工程[最低部署版本](../../../pickpick.xcodeproj/project.pbxproj#L334)已是 14.0，无需版本判断或另建图层。
2. 在 [canvasDraw](../../../pickpickApp/views/photoCanvas.swift#L170) 的 `saveGState` 之后、平移旋转缩放之前，把当前裁剪区域与本地 `bounds` 求交。保留原有脏区，退出时恢复绘图状态。边界使用视图坐标，以点为单位。显示比例由上下文处理。`frame`、图片原生像素和变换后的图片矩形均不参与边界计算。
3. 沿用 [canvasPlacement](../../../pickpickApp/views/photoCanvas.swift#L147) 的适应比例、旋转尺寸和各轴平移限制。保持原有 [拖动与双击](../../../pickpickApp/views/photoCanvas.swift#L239) 以及 [inputRouter](../../../pickpickApp/app/inputRouter.swift#L337) 的输入分派。双图共享倍率和平移意图，分别按各自视图和照片宽高限制平移。工具条、分隔线及来源提示不随图像变换。

## 验收

| 场景 | 检查结果要求 |
| --- | --- |
| 离屏取样 | 重用调查中的 160 × 100 pt 画布和外围 32 pt 色带。适应、1.5、2、5 倍及向四边拖动时，画布外的四边和四角保持原色。画布内中心仍可见图像，避免整张被裁空 |
| [预览](../../../pickpickApp/views/previewView.swift#L147)与[单图挑选](../../../pickpickApp/views/reviewView.swift#L200) | 在 1×、2× 屏幕比例下覆盖横竖图、90° 至 270° 旋转、连续调窗、切换 JPG/RAW、从 5 倍返回适应。工具条、侧边箭头和决策按钮周围无越界像素或残影 |
| [相似组双图](../../../pickpickApp/views/reviewView.swift#L265) | 同时放大一横一竖两幅原图，拖到各轴极限。每幅图仅在自身画布内，中央 1 pt 间隔、对侧标题和按钮保持可见。测试中不引入独立缩放功能 |
| 输入 | 逐一点击工具条、单侧标记按钮和下方决策按钮，各产生一次正确动作。拖动从画布内开始并越过边缘释放时不触发按钮。预览双击触发喜欢，单图挑选双击触发喜欢并保留，双图双击保持原行为 |

调查已经复现绘制覆盖，点击命中需单独记录真实事件和动作次数。若出现合成问题，分别验证视图裁剪与绘图上下文裁剪，保留通过边界检查的路径。若点击仍异常，独立排查宿主命中区域和输入路由，保持原图解码策略不变。
