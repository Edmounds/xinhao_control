---
name: rigol-ds1104z
description: 在本项目的 Mac 上通过 USB 控制 RIGOL DS1104Z / DS1104Z Plus 示波器。适用于识别仪器、读取测量值、截图、导出屏幕波形 CSV、设置通道与时基、边沿触发、启停采集及排查 USBTMC 通信。
---

# RIGOL DS1104Z 示波器

从项目根目录运行 `./scripts/rigol`，它指向本 Skill 的 [scripts/rigol.py](scripts/rigol.py)。优先复用命令，输出是 JSON。直接执行默认读取状态，`./scripts/rigol --help` 和各子命令的 `--help` 可查参数。

## 读取与留档

| 目的 | 命令 |
| --- | --- |
| 验证连接与型号 | `./scripts/rigol idn` |
| 查询时基、采样率、触发、四路通道及探头倍率 | `./scripts/rigol status` |
| 一次保存状态、测量值、截图和全部已显示的模拟通道波形 | `./scripts/rigol capture` |
| 只保存 CH1 和 CH2 到指定新目录 | `./scripts/rigol capture 1 2 -o captures/rigol/run-01` |
| 读取峰峰值、均值、有效值、极值、频率和周期 | `./scripts/rigol measure 1 2` |
| 保存屏幕截图 | `./scripts/rigol screen scope.png` |
| 导出 CH1 屏幕波形 | `./scripts/rigol wave 1 ch1.csv` |

- `capture`、`screen`、`wave` 可省略路径，默认在当前目录按时间命名。已有目录或文件不会被覆盖。`capture` 在最后写入 `record.json`，其中有读取起止时间、仪器状态、测量值、波形间隔和各文件名。对外分享前留意其中的仪器序列号。
- 各项按顺序读取，运行时可能跨帧。要比较同一次触发的通道，使用已停止的波形，或按用户要求执行单次采集，待 `trigger` 的 `state` 为 `STOP` 再导出。查询、截图和导出不会自动启停采集或打开通道。
- CSV 列为 `time_s,voltage_V,code`。`wave` 使用 NORM/BYTE 屏幕数据，通常 1,200 点，临时切换下载参数后恢复并读回。做时间或频率分析用 `interval_s` 和 `display_rate_Hz`。例如主时基 100 ms/格时，实测屏幕点间隔 1 ms，即使采集率是 5 MSa/s。全存储深度 RAW 下载不在此命令范围内。
- `null` 表示仪器未提供有效测量值，不能按零处理。探头倍率是面板设置，实际探头开关、地夹和被测节点要按实验记录确认。

## 调整和验证

只在任务需要时运行写操作。读取单项用 `timebase`、`ch 2`、`trigger`，不带设置参数。下面每一行都是独立示例，按需选择。

```bash
./scripts/rigol timebase 100ms --offset=0s
./scripts/rigol ch 2 --display on --scale 10mV --offset=-400uV
./scripts/rigol ch 2 --coupling DC --bw 20M
./scripts/rigol ch 1 --probe 10
./scripts/rigol trigger --source 1 --slope rising --level=-24mV --sweep auto
./scripts/rigol single
./scripts/rigol stop
./scripts/rigol run
./scripts/rigol verify
```

- 通道可写 `1`、`CH1` 或 `CHAN1`。时间和电压裸数分别按秒、伏处理。负数带单位用等号。主时基按 1、2、5 选档。量程受实际设置的探头倍率和微调模式影响。
- 设触发源、斜率或电平会切到边沿触发。设置项逐条写入并读回。若仪器取整或拒绝，脚本报出请求值与实收值，已应用的前项会保留，先用 `status` 核对。启停和单次触发返回即时状态。
- `verify` 专用于验证写控制。读取网格亮度，临时改变 1 个百分点并读回，随后恢复原值并复核。遇到断线等恢复失败时，按报错中的原值检查面板。只需确认联通时用 `idn`。

## 连接与故障定位

1. 示波器背面网口上方的方形 **USB DEVICE（Type-B）** 接 Mac。前面板 USB HOST 用于外设。在示波器选择 **Utility → 接口设置 → USB 设备 → 计算机**，在远程接口检查 TMC 已打开。Mac 出现配件提示时允许连接。
2. `ioreg -p IOUSB -w0` 应能看到 `DS1000Z Series`。若只看到 STM32，检查示波器开机状态、数据线和转接器。两台设备可以同时连接，脚本不访问 STM32 串口。
3. 使用 Python 3.9+、libusb 1.0 和 macOS 自带的 `sips`。缺 libusb 时用 `brew install libusb`。若系统已看到仪器，沙盒内却枚举不到，按当前环境的 USB 权限流程重试。占用冲突先检查其他仪器控制程序。
4. 脚本只连接单台 `1ab1:04ce`、接口类 `fe/03` 的设备，并用 `*IDN?` 核对型号。实测 DS1104Z Plus 固件 `00.04.05.SP2`。排查通信看 [scripts/usbtmc.py](scripts/usbtmc.py)。保留短包拼接、空包处理、二进制块长度校验和读取前等待。实测过早请求数据时，500 字节首帧可能伴随假尖峰。脚本读完后重试一次，再异常就停止。截图先取 BMP24，再按需转 PNG。

参考 [RIGOL 中文用户手册，后面板和第 15–16 章](https://www.rigol.com/dam/global/downloads/brochures/zh/user-manual/oscillosopes/DS1000Z_UserGuide_CN.pdf#page=28) 与 [DS1000Z 编程手册，SCPI 命令](https://www.rigol.com/dam/global/downloads/brochures/en/program-guide/oscilloscopes/DS1000Z_ProgrammingGuide_EN.pdf)。
