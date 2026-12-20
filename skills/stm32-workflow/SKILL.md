---
name: stm32-workflow
description: 在 macOS 上构建本仓库 STM32H723 自制板 H2 固件和 SwiftUI 上位机，检查 USB CDC 握手、ADC 数据和采样脚本，按需协助 ST-Link 烧录及联调排错。
---

# H2 固件和上位机

从项目根目录操作。先读 [README](../../README.md)、[交接清单](../../docs/HANDOFF.md) 和 [协议](../../docs/PROTOCOL.md)。只用 `src/stm32h7_self_controller` 作为 H2 固件入口。GUI 包名为 PandaSTMApp，启动用 self。

## 先做离线检查

- 先看 `git status --short`，保留工作区改动。用 `./scripts/build.sh` 构建固件，`./scripts/gui.sh build` 编译 GUI。
- `./scripts/check.sh` 构建固件并运行主机状态机、协议、合成采集、示波器和 Swift 测试。单独检查协议可运行 `python3 -B src/stm32h7_self_controller/tests/test_protocol.py`，不传设备参数。
- 修改协议时同时检查 C 的 proto_usb 和 stm_engine、Swift 的 STMTypes 和 ProtocolCodec、Python 解码器、模拟测试和协议表。调整采样长度时检查链接输出 RAM_D1、记录头及离线解码器。
- 使用 `./scripts/gui.sh run` 进入 ADC 页。排查编译不需要打开 GUI。不要用 `--live-wave` 或 `--live-iv` 做启动检查。

## 上板操作

- 先区分目标。查串口名可以用 `python3 -c 'import glob; print(sorted(glob.glob("/dev/cu.usbmodem*")))'`。打开串口会改变 CDC 会话，先确认没有其他采集任务。连接后核对 PONG v1.1、pinout 2 和真实线束。
- 烧录会覆盖 Flash、复位并初始化 DAC。仅在操作者要求烧录且已确认目标、接线与负载隔离后，按交接清单选用 CLI 或 OpenOCD。不要把复位、暂停内核、启动波形或运动当作读状态。
- 只核对 ADC 时，用自检掩码 0x01。GUI 默认还勾选 DAC 归零。电机自检有真实往返动作。故障、端点、错误档位或时戳异常要保留并报告。禁止在超时后直接重发运动。
- 如需示波器，参考同级 [rigol-ds1104z](../rigol-ds1104z/SKILL.md)。读取时保留采集状态，区分串口和 USBTMC。
- 回报时列出构建、离线测试、实际烧录、握手、外部测量各自的结果及尚未验证的项目。只提交源文件和必要文档。采集数据、设备标识、日志、报告和二进制留在本地。
