<!--
version: 1.0
author: wilbur
decription: PowerShell 依赖目录的字面路径与清单完整性
-->
# [#11 方括号目录误用相邻清单](https://github.com/Cong-Wan/pickpick/issues/11)

## 复现与原因

在全新目录下把已通过核验的 `jpeg`、`libraw`、`exiv2-0.28.5-md`、`opencv-4.14.0-msvc`、`recipe.txt` 和 `installed.sha256` 复制到 `root[1]`。先单独验证，再在旁边建立只含清单的 `root1`，向待验目录添加未登记的 `jpeg\unexpected.h`。原 `Get-Content` 会按通配符读取邻居的文件，`Get-ChildItem` 可能枚举零个文件，逐条摘要验证因缺少反向核对而误通过。

## 实施

1. 检查从 `environment.ps1` 到 `bootstrap.ps1`、`dependencies.ps1` 的所有用户传入路径。已有文件的存在性、解析、读写、散列、复制源和枚举使用字面路径。需要匹配头文件时将目录和 `*.h` 过滤器分开，避免把路径中的 `[]` 当作模式。
2. 生成和核验使用同一批组件及 `recipe.txt`，同一套 [#4](issue04.md) 的目录边界。既核对清单内的文件与摘要，又枚举实际安装找出未登记文件。拒绝缺项、重复和摘要不符，不将 `src` 编译缓存混入安装清单。
3. OpenCV 的源码模块发现和安装后的配置文件发现都会使用 CMake `GLOB`。当 `DependencyRoot` 含方括号时，把解包和编译目录放在无模式字符的 `BuildRoot/deps-staging/` 下，安装前缀仍指向指定目录。安装后核对配置模板，改为精确加载 `OpenCVModules-release.cmake`，随后才生成摘要。任一必要文件或模板缺失应终止安装。
4. 保持 Windows PowerShell 5.1 兼容。拒绝清单内的绝对路径、`.` 或 `..` 路径段及未列入四个组件与配方文件的条目。检查安装根中有空格、方括号或尾分隔符时均能找到正确目标。引导脚本变化后按 [#5](issue05.md) 记录新配方。

## 验收

对 `bootstrap`、`build`、`verify` 依次运行不带邻居的有效副本、带有效或损坏邻居的有效副本。各入口都应只依据实际目标清单成功。在另一副本中保留正确邻居，分别制造目标清单缺一行、缺整个清单、额外文件和摘要错误。每种均须非零退出，提示指向目标文件。再检查方括号与尾斜杠组合，确认未登记 `jpeg\unexpected.h` 被报告。异常均隔离于新副本，不改旧安装。
