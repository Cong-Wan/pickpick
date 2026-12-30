<!--
version: 1.0
author: wilbur
decription: 统一 Windows CUDA 诊断的 UTF-8 编码
-->
# [#12 CUDA 诊断混入本地代码页](https://github.com/Cong-Wan/pickpick/issues/12)

## 复现与原因

在系统 ANSI 代码页 936、控制台 65001 的机器，新进程加载 DLL 前设置 `CUDA_VISIBLE_DEVICES=-1`。分别令 `PICKPICK_MATCHER=auto/cuda/bad`，从 `pickpick_matcher_probe` 读取原始 `failure_reason`。同时以二进制方式捕获 `folderCheck`，在有设备进程直接传 127 列描述子。原设备枚举消息偏移 5 起含 GBK 字节，命令行同一行混合两种编码。

`cuda_neighbor_matcher.cu` 的普通窄字符串使用通用字符名，nvcc 13.5 仍会按本地执行字符集产生字节。宿主编译器的 `/utf-8` 无法修正已经生成的常量。C ABI 和命令行原样复制了这些字节。

## 实施

1. 统一 CUDA 诊断的生成点。实测 nvcc 13.5 会对 `u8` 通用字符名二次编码，因此 CUDA 单元直接声明 UTF-8 字节常量，附原文便于核对。覆盖设备探测、选择、启动、输入验证、流、分配、上传、执行、回读及异常回退，包含拼接用短语。
2. 保留 CUDA 运行时错误说明与已有提示语义。固定容量输出须以零结尾，避免截断半个 UTF-8 字符。不得依赖用户更改控制台代码页，也不在消费端猜测错误来源。
3. 通过 `GetEnvironmentVariableW` 读取选项，转换到 UTF-8，再做 ASCII 空白裁剪和大小写折叠。超长值保留完整的 CPU 回退说明，未知中文值及 emoji 仍按 UTF-8 交付。保留 `auto/cuda` 回退 CPU 的行为、可见设备实际选择与 [#8](issue08.md) 的输入错误语义。

## 验收

分别在隐藏和可见设备的新进程中核对 ABI 原始字节和命令行标准输出、错误输出，按严格 UTF-8 解码，不使用替换字符。隐藏设备时 `auto/cuda` 回退且说明可读，非法配置仍有明确提示，两张相同 JPG 应组成 1 组。可见设备时实际选择 RTX 4060 Ti，检查错误描述子、容量错误、恢复后的有效发射次数及分组。复核 Release DLL、静态库与暂存包，避免只测宿主 C++ 消息。
