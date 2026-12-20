# 自制 H2 板联调交接

[项目首页](../README.md) · [引脚、协议和换算](PROTOCOL.md)

第一次接手建议先跑通 **Mac ↔ H7 ↔ ADS8685**。目标是能反复连接、确认固件和量程、读到一段能解释的空闲数据。电机、压电、偏压和闭环控制可以分开验证。

## 1. 确认目标和现场状态

- [ ] 对照 [board_pins.h](../src/stm32h7_self_controller/Core/Inc/board_pins.h) 核对线束方向、H2.2 到 H2.26 的信号、14 和 16 的跳位，特别确认 PB2 接 ADC 片选。固件按 STM32H723ZGT6、25 MHz HSE 配置。不同开发板先核对时钟、供电和引脚。
- [ ] 记录前放是否接入、ADC 输入接法、参考地、量程和仪器探头倍率。按实际 PCB 版本核对 DB9 方向及电源脚。不要只看连接器外形。
- [ ] 在改变接线、烧录或做首次自检前，断电并隔离电机、压电、高压驱动、针尖和样品。上电和复位会初始化 DAC。接入执行器前应能独立切断执行器供电。
- [ ] 区分两条连接。ST-Link 走 SWD，负责下载与调试。GUI 走 H7 的原生 USB CDC 数据口（PA11/PA12）。只接下载器时可能没有目标串口。

## 2. 是否需要烧录

已有匹配固件时先做第 3 节。只有在需要更新固件时才烧录。两个命令都会先编译，随后写入 Flash、校验并复位运行。只连接预期目标，核实 ST-Link、SWDIO、SWCLK、参考电压和地。按探针与板卡说明核对供电，避免不同电源互相馈电。

| 条件 | 在根目录执行一条 |
| --- | --- |
| 使用 STM32CubeProgrammer，NRST 已接好，支持 Under Reset | `./scripts/flash.sh --h2 cli` |
| 使用 OpenOCD，SWD 可连接，采用 400 kHz 且不使用硬复位线 | `./scripts/flash.sh --h2 openocd` |

CLI 使用 `0x08000000` 和 BIN，OpenOCD 按 ELF 地址写入。若连接失败，先查目标型号、接线、供电和调试器占用。若校验失败，停止联调并保存错误信息。构建日志只证明程序生成成功，下载校验也无法确认模拟输出或机械动作。

## 3. 第一次连通

1. 关闭其他串口工具。用下面的 Python 命令比较插拔前后的设备名，再启动上位机。
2. 选 `self` 和对应的 `/dev/cu.usbmodem…`，点「连接」。先看日志中的 PONG 和 ADC 监视页。GUI 主动握手并请求 50 Hz 遥测，连接本身不需要点 START。
3. 确认版本为 **v1.1 · 自制 H2**（pinout 2）。这个值来自编译配置。若与线束不符，断开并核对固件。确认空闲时 `sys_state=0`、`wave_mode=0`，首次冷启动四路 DAC 指令均为 32768。指令值无法证明插座上的实际电压。
4. 若只想检查 ADC，在「硬件自检」只保留 **ADC**，取消「DAC 归零」和「电机往返 4 半步」，再点「开始自检」。核对 `RVS=0/1`、`adc_id_rb=0x000A`、告警及采样码。START 使用当前勾选项，默认还会复位 DAC。
5. 在 ADC 页检查原码、量程、时间间隔和有效标志。先保存一段静态数据，再考虑切档。每次换档均需核对 ACK 之后的新遥测。定时记录按设备时戳分成 5 段，每段 60 秒。暂停图表不暂停写盘。

```sh
python3 -c 'import glob; print(sorted(glob.glob("/dev/cu.usbmodem*")))'
./scripts/gui.sh run
```

无 GUI 时可单独运行协议脚本，设备名替换为本机枚举结果。**带端口参数会打开真实串口，发送 PING 并开启 25 Hz 遥测。** 退出会关闭串口，会话变化可能停止板上任务。不要与 GUI 或其他采集程序共用端口。

```sh
python3 -B src/stm32h7_self_controller/tests/test_protocol.py /dev/cu.usbmodemXXXX
```

## 4. 如何判断数据能否使用

| 现象 | 检查或处理 |
| --- | --- |
| 找不到设备 | 检查 USB 数据线、目标 USB 口、Mac 配件权限、固件枚举和其他程序占用。GUI 可手动刷新 |
| PONG 正常但没有曲线 | 检查开流 ACK、事件 0x82 和 CRC 计数。超过 3 秒无遥测，GUI 会尝试停止并断开 |
| `sys_state=7` | 固件处于 Fault。查看 ADC 初始化、自检、操作故障和供电。保留现场日志，暂不继续运动或作为正常采样分析 |
| `adc_raw=0/65535`、标志异常或量程错误 | 检查输入、参考、接线及寄存器回读。端点码只作异常记录，不能当有效控制量 |
| 均值或噪声异常 | 分开核对直连、接地、悬空和前放输入，记录实际接法。先看原码，再按确认的档位换算。未核实前放极性和跨阻增益时只报告电压 |
| 间断、重复或缺帧 | 50 Hz 名义间隔为 20 ms。检查设备时间戳和主机时间，保留 partial 文件，避免把跨中断的数据连续拼接 |

自制板冷启动为 B 档。四档正常标志依次为 B ±12.288 V / `0x01`、C ±10.240 V / `0x09`、D ±6.144 V / `0x11`、E ±5.120 V / `0x19`。断开再连接可能保留上一档。详细规则见 [协议第 4、5 节](PROTOCOL.md)。

## 5. 按需做台架验证

以下脚本都需要独占串口。先用 `--help` 查看参数。确认隔离条件后按单项执行。采集结果默认放在 `captures/`，分析脚本会生成或更新派生表。

| 任务 | 采集和检查 | 对设备的影响 |
| --- | --- | --- |
| ADS8685 底噪 | [record_adc_noise.py](../scripts/record_adc_noise.py) · [analyze_adc_noise.py](../scripts/analyze_adc_noise.py) | 仅 ADC 自检、开关流和换档。按实际输入选择 `--setup`，默认 direct 表示 PREAMP+ 接 AGND。正常结束恢复原档，异常中断后重新核实 |
| 160 Hz 串扰 | [record_h2_crosstalk.py](../scripts/record_h2_crosstalk.py) · [verify_h2_crosstalk.py](../scripts/verify_h2_crosstalk.py) · [analyze_h2_crosstalk.py](../scripts/analyze_h2_crosstalk.py) | 要求断开前放输出、PREAMP+ 接 AGND、隔离所有执行器和样品。依次驱动 X、Y、Z、Bias，标称 1 Vpp。单次采集期间不要发送额外串口命令 |
| PA4 前放输入 | [record_pa4_preamp.py](../scripts/record_pa4_preamp.py) · [analyze_pa4_preamp.py](../scripts/analyze_pa4_preamp.py) | 从 PA4 输出有限周期 5 Hz 锯齿。先核对外部注入网络和允许范围。显式指定量程后保留该档 |
| DAC 到 ADC 回环 | [h2_loopback.py](../src/stm32h7_self_controller/tests/h2_loopback.py) | 会复位、写四路 DAC 并逐路施加正负电压。默认幅值 2 V，需显式选择端口并确认隔离。按接线选择幅值，禁止把它当成连通性检查 |
| 示波器 | [RIGOL 使用说明](../skills/rigol-ds1104z/SKILL.md) | 使用背面 USB DEVICE Type-B。先用 `./scripts/rigol idn` 和 `./scripts/rigol status`。截图和各通道波形按顺序读取，运行中可能跨帧 |

**控制边界**

- GUI 的 `--live-wave`、`--live-iv` 是历史自动联调入口，会尝试连接和输出。日常只用 `./scripts/gui.sh run`。
- STOP 停动作并释放步进线圈，常规波形停在末值，I–V 恢复原 Bias。停止后仍需核对真实输出。软件 STOP 和拔 USB 都不能替代独立断电。
- 电机位置为相对半步计数，清零不执行机械寻零。先在隔离条件下验证方向、行程、停止和失步，再联调自动逼近。运动命令超时不要直接重发。
- 扫描和 I–V 的 ACK 仅表示命令受理。核对片段偏移、数据量和结束帧后再判定完成。上位机自检通过不代表压电位移、样品偏压或 PID 稳定性已验证。

## 6. 后续修改和交接记录

- 改主控逻辑从 [stm_engine.c](../src/stm32h7_self_controller/Core/Src/stm_engine.c) 入手。改协议同时看 [proto_usb.c](../src/stm32h7_self_controller/Core/Src/proto_usb.c)、[ProtocolCodec.swift](../src/PandaSTMApp/Sources/PandaSTMCore/ProtocolCodec.swift) 和 [STMTypes.swift](../src/PandaSTMApp/Sources/PandaSTMCore/STMTypes.swift)。
- 当前工具链下 `RAM_D1` 链接占用 **312,080 / 327,680 B（95.24%）**。[crosstalk.c](../src/stm32h7_self_controller/Core/Src/crosstalk.c) 的静态记录占 288,064 B（64 字节头和 18,000 个 16 字节点）。改采样点数前检查链接输出、栈需求和主机解码长度。链接余量不能代替运行时栈测量。
- 找不到 Arm 编译器时先运行 `source scripts/env.sh` 和 `command -v arm-none-eabi-gcc`。更换工具链后可将旧 `build` 目录移到仓库外再构建。若 Swift 报缺少 SwiftUIMacros 或 Testing，先查 `xcode-select -p`。本机独立 CLT 27.2 配有 macOS 26 SDK，脚本对此做了兼容处理。也可使用完整 Xcode，临时指定 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./scripts/gui.sh test`。
- 每次交接记录 Git 提交号、板卡版本、固件来源、实际接线、输入和负载、量程、采样率、关键状态与异常、已测范围及下一项待测内容。用 `git rev-parse --short HEAD` 取本地版本。原始文件单独留存，公开 Issue 或 PR 前移除机器路径和仪器标识。
