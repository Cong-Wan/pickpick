# Windows 文件操作 P0 修复验收报告

基线为 `win@8d0b54b`，验收对象为当前工作区未提交的 Windows 改动。对应 [Windows 移植审查报告](../codeReview/windowsPortAudit.md) 01–05 和 [修订方案 1.1](../plan/windowsP0Repair.md)。

**结论为本机已测场景通过，正式发布前仍需补测系统异常与桌面交互。** Astra medium 审查了方案，主代理修订后由 Grok 4.7 xhigh 实施。主代理独立构建、审查改动、退回整改并执行最终验收。未使用测试框架或 Mock。文件操作仅针对新建隔离副本。

## 1. 实际行为与使用影响

- 清单默认不勾选。确认凭据绑定操作、清单、图库版本、日期和冻结目标。取消保留勾选并使原凭据失效。复核失败会清除该项选择，保留可见的锁定行。
- 本地固定卷上先创建并验证同卷副本，Shell 回收副本后，才将锁定的原件暂存到 `<卷根>\pickpick-protect\<操作标识>\restore`。执行前需要额外的副本空间。目录权限不满足条件时拒绝操作。已有同名目录只读核验，最终版本不再修改已有目录的访问控制。
- **应用放回取回暂存原件。** 系统回收站还原的是独立副本，目标是副本工作目录。应用放回后回收站副本仍存在。清空系统回收站不会移除保护目录中的原件。该流程不会自动释放原片占用的空间。请保留保护目录和恢复索引，避免把它们作为编译缓存清理。
- 方案 1.1 写明只接受 `S_OK`。本机正常 Shell 操作实际收到 `Pre=0x282`、`Post=0x00270008`。Windows SDK 10.0.26100.0 `um/sherrors.h:23` 将后者定义为 `COPYENGINE_S_DONT_PROCESS_CHILDREN`。验收接受 `PostDeleteItem` 白名单扩展为这两个明确成功码，仍须通过逐项回调、回收标志、未中止、新对象重绑定、文件身份、长度和内容核验。未放宽为任意非负返回码。
- 本机相对目录句柄重命名返回错误 87。实现保留目录锁，按已核验句柄取得的最终路径执行同卷禁止覆盖重命名，完成后复核父目录与原件身份。

## 2. 验收结果

| 问题 | 独立验证 | 结果 |
|---|---|---|
| 01 取消后仍可执行 | 通过生产 `arm_pointer` / `release_pointer` 和键盘入口，检查取消、Esc、再确认、旧 ID、同数量换选、失焦、重复执行 | 未发生过期提交，取消回到清单，原选择保留 |
| 02 回收结果误报 | 运行真实 Shell，核对配对 JPG/RW2 的逐项凭据和保护原件字节，核实旧接口拒绝直接操作原路径 | 正常回收通过。策略禁用、超限和丢失回调仍需专项验证 |
| 03 文件替换 | 第 2 项变成硬链接后整批拒绝，第 1 项未移动。另将实际根目录改名后用同名 NTFS 目录联接指回原目录 | 整批拒绝，联接被识别为重解析点，目标副本内容不变。未在 Shell 回调期间并发替换文件 |
| 04 放回错误对象 | 实际子进程重启放回、同名占位、占位移开后重试、重复放回、根目录替换、同名外部对照文件 | 冲突时无覆盖，换根时拒绝，显式重试成功，未选文件未变化 |
| 05 盲删与清单复核 | 30 张由仓库截图生成的 JPEG，960×640 布局、长中文配对名、坏图、双图错位、槽位失效、复核失败、全文面板和两次 Esc | 30 行均可到达，复核缩略图长边为 160、像素有实际内容且 ID 一致。失败后取消勾选且无法立即重选。真实回收 1 张再放回，30 个文件逐字节一致 |

### 中断与权限

- 独立入口依次停在 `AfterIntent`、`AfterCopied`、`BeforeShell`、`AfterShell`、`BeforeOriginalRename`、`AfterStagedFiles(1)`、`BeforeRestore`，核对日志可见、未自动续删和实际文件内容，显式归位成功。上述检查为程序主动停在指定边界。
- `trash_drill` 用真实副本构造原件重命名已完成、日志仍为 `recycled` 的状态。程序按实际身份发现暂存原件，显式放回成功。正常暂存后的首次放回由独立子进程执行。未做强制断电或所有阶段逐一杀进程。
- 用当前卷可用空间和 `u64::MAX` 请求验证空间不足预检拒绝。没有填满实际磁盘。最终运行前后 `C:\pickpick-protect` 的 SDDL 相同。本机已有该目录且 ACL 仅允许当前用户，未对其他用户的实际目录做权限变更实验。

## 3. 可复核记录

在 Windows x64 VS 2022 Build Tools 的 `vcvars64.bat` 环境、当前 `rust-stable-msvc/bin` 和已安装的原生依赖下执行。以下命令从仓库根运行。两个主代理入口使用 `.tmp/p0Acceptance` 下独立清单与生成的样本，未加入正式工作区。

```text
cargo build --locked --offline --manifest-path windows/Cargo.toml --workspace --message-format short
windows\target\debug\trash_drill.exe
cargo run --locked --offline --manifest-path .tmp/p0Acceptance/Cargo.toml --target-dir windows/target --bin p0Acceptance
cargo run --locked --offline --manifest-path .tmp/p0Acceptance/Cargo.toml --target-dir windows/target --bin interruptCheck
git diff --check
```

工作区 Debug 构建及独立入口均返回 0，最终构建无警告。`git diff --check` 通过，新增的 `windows/crates/pickpick-platform/src/protect.rs` 尚未跟踪，需在日后提交时一并纳入。没有暂存或提交。此次没有执行 Release 打包、macOS 验证或目录迁移。

| 记录 | 本次位置 |
|---|---|
| 真实平台验收 | `C:\Users\wilbur\Documents\third_party\trash-drill\run-17356-1798473866310` 及同一时间戳的对照目录 |
| 独立会话与布局 | `.tmp/p0Acceptance/c470641ee2db44b60bee17453d8a7123/` |
| 中断、空间和目录联接 | `.tmp/p0Acceptance/6467dda3633a9bf278916d107925c712/` |

## 4. 仍需验证及清理边界

1. 在隔离 Windows 环境配置禁用回收、容量超限、操作中止及回调异常，检查原件保留、未计成功、后续停止。真实磁盘复制过程中耗尽空间和日志落盘失败也待测。
2. 文件符号链接创建返回 Windows 错误 1314。另行验证了 NTFS 目录联接，文件级重解析点仍待测。需补充实际并发替换及权限受限用户场景。
3. 会话与布局检查直接调用生产逻辑，未自动操作完整桌面窗口。发布前复核实际 DPI、鼠标命中、滚动、GPU 像素、字体折行与缩略图显示。
4. 隔离样本、`.tmp/` 下的验收入口与辅助脚本、`windows/target` 下验收二进制、`third_party/trash-drill` 下各次专用目录和系统回收站副本均保留。中断验证目录内含联接点。后续清理须逐项区分样本和真实原件，禁止整目录清空 `pickpick-protect`、恢复索引或系统回收站。根目录替换验证特意保留未归位的隔离样本，以便核对拒绝结果。
