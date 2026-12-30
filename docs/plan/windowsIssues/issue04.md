<!--
version: 1.0
author: wilbur
decription: 统一 Windows 依赖根的目录边界
-->
# [#4 依赖根末尾分隔符](https://github.com/Cong-Wan/pickpick/issues/4)

## 复现与原因

在 Windows PowerShell 5.1 对同一份完整依赖安装，分别传入无尾分隔符、以 `\` 结尾、以 `/` 结尾的 `-DependencyRoot`。`environment.ps1` 获得的绝对路径可能保留最后一个分隔符。`bootstrap.ps1` 和 `dependencies.ps1` 都用根长度再加一来截取，已有分隔符时相对名 `opencv-4.14.0-msvc\LICENSE` 被截为 `pencv-4.14.0-msvc\LICENSE`。

## 实施

1. 在三个命令共用的 `environment.ps1` 中先按当前 PowerShell 工作目录解析为绝对文件系统路径。统一分隔符，保留卷根 `C:\`、UNC 共享边界和未创建目录的语义，不依赖目录已经存在。
2. 生成和核验清单共用一个以单个分隔符结尾的目录前缀或相对路径函数。按 Windows 路径规则确认枚举文件确在根下，按前缀实际长度截取。避免使用会把同名前缀相邻目录当子目录的字符串替换。
3. 继续校验每条实际摘要、重复项、清单覆盖范围和配方身份。与 [#11](issue11.md) 同时检验字面路径，与 [#5](issue05.md) 同步记录脚本变化后的新配方。

## 验收

- 在全新构建根离线安装。对同一安装分别运行 `bootstrap.ps1 -Offline`、`build.ps1 -Configuration Release`、`verify.ps1 -Configuration Release`，三个命令分别带三种路径，全部成功并复用同一清单。额外检查相对目录、重复分隔符和包含空格的路径。
- 对卷根与 UNC 共享根用相同的路径处理函数核对 `jpeg\jconfig.h` 完整保留。没有网络共享时单列字符串级结果。
- 在独立副本中写入缺一条记录的清单，三种路径均应明确拒绝并指出完整相对名。不得改写原安装。修正路径规则时同步修改生成端和校验端，保留旧安装用于回退。
