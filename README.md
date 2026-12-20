# xinhao_control · macOS

扫描隧道显微镜（STM）控制软件。Mac 上的 SwiftUI 上位机经 USB CDC 和 STM32H723 通信，H7 负责采样、输出和实时控制。当前工作集中在**自制 H2 板联调**，第一步是确认接线、固件版本和 ADC 数据是否可信。

[首次联调与排错](docs/HANDOFF.md) · [H2 引脚与 USB 协议](docs/PROTOCOL.md) · [STM32 工作流](skills/stm32-workflow/SKILL.md) · [RIGOL 示波器](skills/rigol-ds1104z/SKILL.md)

| 模块 | 当前实现 | 代码入口 |
| --- | --- | --- |
| H7 控制 | STM32H723ZGT6，ADS8685 采样、四路 AD5761R 输出、ULN2003 步进 | [固件](src/stm32h7_self_controller/) · [引脚](src/stm32h7_self_controller/Core/Inc/board_pins.h) |
| 控制逻辑 | 波形、步进、自动逼近、恒流 PID、光栅扫描、I–V | [状态机](src/stm32h7_self_controller/Core/Src/stm_engine.c) |
| macOS GUI | 串口、自检、ADC 监视与记录、单元调试、扫描和 I–V | [Swift 包](src/PandaSTMApp/) · [会话与状态](src/PandaSTMApp/Sources/PandaSTMApp/STMStore.swift) |
| 采集与复核 | 量程切换、底噪、四通道串扰、PA4 前放输入、示波器截图与波形 | [联调脚本](scripts/) · [使用条件](docs/HANDOFF.md) |

上位机沿用 `PandaSTMApp` 包名和旧板型兼容代码。本仓库的固件、启动脚本和联调清单面向 **self / H2 / pinout 2**。扫描、逼近和反馈已在代码中实现，实物上的运动方向、工作行程、前放增益和闭环稳定性仍需逐项验证。

## 在 Mac 上准备环境

1. 安装 [Xcode](https://developer.apple.com/xcode/) 或 [Command Line Tools](https://developer.apple.com/documentation/xcode/installing-the-command-line-tools/)。GUI 部署目标为 macOS 14 及以上，建议用包含 Swift Testing 的 Swift 6 工具链。仅安装命令行工具可运行 `xcode-select --install`。
2. 通过 Homebrew 安装 CMake 3.20 以上、Ninja 和 Python 3.10 以上。Python 脚本使用标准库。
3. 编译 H7 需要 [STM32CubeCLT](https://www.st.com/en/development-tools/stm32cubeclt.html) 中的 Arm GCC 和配套工具。装在默认路径时，脚本会查找 `/opt/ST/STM32CubeCLT_*`。已有工具链也可直接放入 `PATH`。
4. 用 OpenOCD 烧录时额外安装 `brew install open-ocd`。用 RIGOL 时额外安装 `brew install libusb`。仅运行 GUI 无需 ST 工具链、示波器或 Python。

```sh
brew install cmake ninja python
git clone https://github.com/Edmounds/xinhao_control.git
cd xinhao_control
xcode-select -p
swift --version
python3 --version
```

若装有多套 CubeCLT 或自定义安装位置，先指定实际目录，例如 `export CLT_ROOT=/opt/ST/STM32CubeCLT_1.22.0`。更换工具链时使用新的构建目录，避免 CMake 复用旧编译器路径。

## 第一次运行

在仓库根目录执行。**离线检查不需要接板，不会烧录或发出运动命令。**

```sh
./scripts/check.sh
./scripts/gui.sh run
```

第一条命令编译 H7 固件，运行状态机、协议、采集、示波器和 GUI 离线测试。第二条打开 ADC 页面，默认选择 `self`，等待手动连接。只做上位机开发时可直接执行第二条。

| 单项操作 | 命令 |
| --- | --- |
| 仅编译固件 | `./scripts/build.sh` |
| 清理目标并重新编译 | `./scripts/build.sh --clean` |
| 仅编译 GUI | `./scripts/gui.sh build` |
| 仅运行 Swift 测试 | `./scripts/gui.sh test` |
| 模拟 H2 控制器 | `python3 -B src/tests/test_engine.py` |
| 离线检查协议 | `python3 -B src/stm32h7_self_controller/tests/test_protocol.py` |

固件产物位于 `src/stm32h7_self_controller/build/`。在 Xcode 中可直接打开 [Package.swift](src/PandaSTMApp/Package.swift)。本次构建使用 Apple Silicon、macOS 27.2.1、Swift 6.4.2、STM32CubeCLT 1.22.0（Arm GCC 14.3.1）、CMake 4.5.1、Ninja 1.13.2 和 Python 3.15.3，其他组合尚未逐一验证。

> **上板前先看[交接清单](docs/HANDOFF.md)。** 固件上电会初始化四路 DAC。GUI 的 START 默认执行 ADC 自检和 DAC 归零，电机自检会产生实际运动。STOP 通常保留 DAC 末值。先隔离负载，再做 USB 和 ADC 联调。

## 协作

从 `main` 新建分支，按功能提交。修改协议时同步更新两端编解码、测试和 [PROTOCOL.md](docs/PROTOCOL.md)。提交前跑 `./scripts/check.sh`，在 PR 中写清改了什么、离线检查结果和上板验证范围。没有仓库写权限时可从 fork 提交 PR。

两个项目技能放在 [skills/](skills/)，通过 `.agents/skills/` 的相对链接提供给支持项目技能的助手，也可以直接阅读。采集脚本默认把数据放在本地 `captures/`，GUI 导出时可手选目录。请勿提交原始采集、报告、仪器序列号或个人配置。

随工程提供的 [CMSIS](src/stm32h7_self_controller/Drivers/CMSIS/LICENSE.txt)、[H7 设备头文件](src/stm32h7_self_controller/Drivers/CMSIS/Device/ST/STM32H7xx/LICENSE.txt)、[HAL](src/stm32h7_self_controller/Drivers/STM32H7xx_HAL_Driver/LICENSE.txt) 和 [USB Device Library](src/stm32h7_self_controller/Middlewares/ST/STM32_USB_Device_Library/LICENSE.txt) 各自保留原许可及版权声明。仓库只携带当前 GCC 构建需要的驱动和头文件。新增 HAL 外设时需补齐相应的头文件和实现。
