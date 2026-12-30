<!--
version: 1.0
author: wilbur
decription: 区分历史安装、问题提交和修复配方的验证记录
-->
# [#5 验收记录中的依赖配方](https://github.com/Cong-Wan/pickpick/issues/5)

## 复现与原因

在 `567d2d1` 执行 `git ls-files --eol scripts/windows/bootstrap.ps1 third_party/windows/sources.sha256`，两者均为 `i/lf w/lf`。按 `environment.ps1` 的计算式取源包清单 SHA-256 的前 12 位及引导脚本的前 8 位。实算 `6A505A35B598` 加 `5EF77CAB`，原报告第 2、9 节留存安装为 `6A505A35B5987B089A3A`。按旧路径明确复用会被 `Dependency recipe mismatch` 拒绝。

## 实施

1. 保留原 DLL 的摘要、时间、性能、原始安装名及样本数量，标明它们归属历史验收。给原报告及关联方案补充复现指引，单列问题提交和修复版，避免将耗时或像素结果换算到另一套产物。
2. 在实施 [#4](issue04.md) 和 [#11](issue11.md) 后再次按脚本真实字节计算配方。使用全新构建根，按离线源包重建，保留 `recipe.txt` 的配方与 NASM 版本、清单行数和桥接 DLL 摘要。任何引导脚本字节变化都重新计算，写入文档不能影响脚本身份。
3. 文档提供从仓库根可执行的冷构建和重复核验命令。默认依赖根由工具链版本和当次摘要推导。显式复用时，核对计算值、安装首行、清单中 `recipe.txt` 的摘要和生成头标志。保留既有严格校验流程。

## 验收

分别用问题提交及最终脚本执行 `bootstrap.ps1 -Offline -BuildRoot <新目录>` 两次，再执行同根的 `build.ps1 -Configuration Release -Stage` 与 `verify.ps1 -Configuration Release`。四项独立检查均须成功。核对暂存清单、原生 DLL 与应用副本摘要，再显式指定记录的安装复跑。旧配方必须拒绝，旧报告中的全部结论仍可追溯到历史产物。问题提交实测与最终复验分行写入[验收记录](../../report/windowsIssueAcceptance.md)。
