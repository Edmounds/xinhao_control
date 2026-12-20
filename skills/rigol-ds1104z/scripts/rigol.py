#!/usr/bin/env python3
"""RIGOL DS1104Z / Plus over USBTMC. CLI output is JSON in SI units."""
import argparse
import csv
from datetime import datetime
import io
import json
import math
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
import usbtmc


def quantity(unit, positive=False):
    """Accept SI numbers or explicit units such as 50ms, 200us and -20mV."""
    def parse(text):
        match = re.fullmatch(r"([+-]?(?:\d+\.?\d*|\.\d+)(?:[Ee][+-]?\d+)?)(?:([mnuµμ]?)"
                             + unit + r")?", text)
        if not match:
            raise argparse.ArgumentTypeError(f"请用 {unit} 或带单位的数值，例如 10m{unit}")
        factor = {"m": 1e-3, "u": 1e-6, "µ": 1e-6, "μ": 1e-6, "n": 1e-9}
        value = float(match[1]) * factor.get(match[2], 1)
        if not math.isfinite(value) or (positive and value <= 0):
            raise argparse.ArgumentTypeError("数值超出范围")
        return value
    return parse


def channel_id(text):
    match = re.fullmatch(r"(?:CH(?:AN)?)?([1-4])", text.upper())
    if not match:
        raise argparse.ArgumentTypeError("通道应为 1–4 或 CH1–CH4")
    return "CHAN" + match[1]


def number(value):
    result = float(value)
    if not math.isfinite(result) or abs(result) >= 1e30:
        raise ValueError(f"无效读数 {value}")
    return result


def decode_waveform(preamble, data):
    fields = [number(v) for v in preamble.split(",")]
    if len(fields) != 10 or fields[:2] != [0, 0] or fields[2] != len(data) or not data:
        raise ValueError(f"波形格式或点数不符，前导信息 {preamble}，实收 {len(data)} B")
    dx, x0, xref, dy, y0, yref = fields[4:]
    if dx <= 0 or dy <= 0:
        raise ValueError("无效的波形增量")
    output = io.StringIO()
    writer = csv.writer(output)
    writer.writerow(["time_s", "voltage_V", "code"])
    for i, code in enumerate(data):
        writer.writerow([f"{(i - xref) * dx + x0:.12g}", f"{(code - yref - y0) * dy:.12g}", code])
    return output.getvalue().encode("ascii"), dx


def screen_image(bmp, suffix):
    # DS1104Z Plus returns an 800 x 480, uncompressed 24-bit BMP.
    if (len(bmp) != 54 + 800 * 480 * 3 or bmp[:2] != b"BM"
            or struct.unpack_from("<I", bmp, 2)[0] != len(bmp)
            or struct.unpack_from("<IIiiHHI", bmp, 10) != (54, 40, 800, 480, 1, 24, 0)):
        raise ValueError("截图不完整或不是预期的 800×480 BMP24")
    if suffix == ".bmp":
        return bmp
    with tempfile.TemporaryDirectory() as folder:
        src, dst = Path(folder) / "screen.bmp", Path(folder) / "screen.png"
        src.write_bytes(bmp)
        subprocess.run(["/usr/bin/sips", "-s", "format", "png", src, "--out", dst],
                       check=True, stdout=subprocess.DEVNULL)
        png = dst.read_bytes()
        if not png.startswith(b"\x89PNG\r\n\x1a\n") or not png.endswith(b"IEND\xaeB\x60\x82"):
            raise ValueError("PNG 转换不完整")
        return png


class Scope:
    def __init__(self, link):
        self.link = link
        parts = [s.strip() for s in link.query("*IDN?").split(",")]
        if (len(parts) != 4 or not parts[0].upper().startswith("RIGOL")
                or parts[1].upper() not in ("DS1104Z", "DS1104Z PLUS")):
            raise ValueError(f"目标仪器不是 DS1104Z / Plus，已停止操作 {parts[:2]}")
        self.identity = dict(zip(("vendor", "model", "serial", "firmware"), parts))

    def get(self, name):
        return self.link.query(":" + name + "?")

    def set_checked(self, name, value):
        """Always read back changes, including the instrument's rounding."""
        desired = f"{value:.12g}" if isinstance(value, float) else str(value)
        self.link.write(f":{name} {desired}")
        time.sleep(0.09)
        actual = self.get(name)
        if isinstance(value, (int, float)):
            ok = math.isclose(number(actual), value, rel_tol=1e-6, abs_tol=1e-14)
        else:
            ok = actual == desired
        if not ok:
            raise ValueError(f"{name} 请求 {desired}，仪器实际返回 {actual}。已停止后续设置，请核对 status。")
        return actual

    def channel(self, ch):
        return {
            "display": self.get(ch + ":DISP") == "1",
            "unit": self.get(ch + ":UNIT"),
            "scale_per_div": number(self.get(ch + ":SCAL")),
            "offset": number(self.get(ch + ":OFFS")),
            "probe_ratio": number(self.get(ch + ":PROB")),
            "coupling": self.get(ch + ":COUP"),
            "bandwidth_limit": self.get(ch + ":BWL"),
        }

    def timebase(self):
        return {"scale_s_div": number(self.get("TIM:SCAL")),
                "offset_s": number(self.get("TIM:OFFS"))}

    def trigger(self):
        info = {"state": self.get("TRIG:STAT"), "mode": self.get("TRIG:MODE"),
                "sweep": self.get("TRIG:SWE")}
        if info["mode"] == "EDGE":
            info["source"] = self.get("TRIG:EDGE:SOUR")
            info["slope"] = self.get("TRIG:EDGE:SLOP")
            if info["source"].startswith("CHAN"):
                info["level"] = number(self.get("TRIG:EDGE:LEV"))
        return info

    def status(self):
        return {"device": self.identity, "trigger": self.trigger(), "timebase": self.timebase(),
                "sample_rate_Sa_s": number(self.get("ACQ:SRAT")),
                "memory_depth": self.get("ACQ:MDEP"),
                "channels": {f"CH{i}": self.channel(f"CHAN{i}") for i in range(1, 5)}}

    def require_voltage(self, ch, visible=True):
        if visible and self.get(ch + ":DISP") != "1":
            raise ValueError(f"{ch} 未显示，未自动开启通道")
        if self.get(ch + ":UNIT") != "VOLT":
            raise ValueError(f"{ch} 当前单位不是伏特")

    def measure(self, channels):
        if not channels:
            channels = [f"CHAN{i}" for i in range(1, 5) if self.get(f"CHAN{i}:DISP") == "1"]
        if not channels:
            raise ValueError("没有打开的模拟通道")
        result = {}
        for ch in channels:
            self.require_voltage(ch)
            values = result[ch] = {}
            for item in ("VMIN", "VMAX", "VPP", "VAVG", "VRMS", "FREQ", "PER"):
                raw = self.link.query(f":MEAS:ITEM? {item},{ch}")
                key = item + {"FREQ": "_Hz", "PER": "_s"}.get(item, "_V")
                try:
                    values[key] = number(raw)
                except ValueError:
                    values[key] = None  # Includes the instrument's 9.9e37 invalid marker.
        return result

    def verify(self):
        name = "DISP:GBR"
        before = int(self.get(name))
        if not 0 <= before <= 100:
            raise ValueError("网格亮度初始值无效")
        target = before + 1 if before < 100 else 99
        try:
            measured = self.set_checked(name, target)
        finally:
            try:
                restored = self.set_checked(name, before)
            except (ValueError, OSError) as exc:
                raise OSError(f"无法确认网格亮度恢复，请检查并恢复为 {before}%。{exc}") from exc
        return {"grid_percent": [before, int(measured), int(restored)]}

    def waveform(self, ch):
        """Read the display trace without stopping or restarting acquisition."""
        self.require_voltage(ch)
        names = ("SOUR", "MODE", "FORM", "STAR", "STOP")

        def read_config():
            return {key: self.get("WAV:" + key) for key in names}

        def configure(target):
            def apply(keys):
                for key in keys:
                    if self.get("WAV:" + key) != target[key]:
                        self.set_checked("WAV:" + key, target[key])

            # Changing mode can reset the range. When restoring a late RAW
            # window, grow STOP before moving STAR beyond the screen range.
            apply(("SOUR", "MODE", "FORM"))
            if int(target["STAR"]) > int(self.get("WAV:STOP")):
                apply(("STOP", "STAR"))
            else:
                apply(("STAR", "STOP"))

        original = read_config()
        target = dict(zip(names, (ch, "NORM", "BYTE", "1", "1200")))
        try:
            if original != target:
                configure(target)
            preamble = self.get("WAV:PRE")
            data = self.link.block(":WAV:DATA?")
            return decode_waveform(preamble, data)
        finally:
            if original != target:
                try:
                    configure(original)
                    if read_config() != original:
                        raise ValueError("参数读回不一致")
                except (OSError, ValueError) as exc:
                    raise OSError(f"波形传输参数未确认恢复，原值 {original}。{exc}") from exc


def parse_args(argv=None):
    parser = argparse.ArgumentParser(prog="rigol", description="通过 USB 操作 DS1104Z / Plus，默认读取状态。输出 JSON。")
    commands = parser.add_subparsers(dest="cmd", metavar="命令")

    def command(name, help_text, aliases=()):
        return commands.add_parser(name, help=help_text, description=help_text, aliases=aliases)

    command("idn", "读取型号、序列号和固件版本")
    command("status", "读取通道、时基、采样率和触发状态")
    capture = command("capture", "一次保存状态、测量值、截图和各路屏幕波形，默认新建时间戳目录")
    capture.add_argument("channels", nargs="*", type=channel_id, metavar="CH", help="默认全部显示中的模拟通道")
    capture.add_argument("-o", "--out", type=Path, help="指定一个新目录")
    measure = command("measure", "读取 Vpp、均值、有效值、最大最小值、频率和周期")
    measure.add_argument("channels", nargs="*", type=channel_id, metavar="CH", help="默认所有已显示通道，例如 1 2")
    shot = command("screenshot", "保存屏幕截图，默认按时间命名", ["screen"])
    shot.add_argument("path", nargs="?", type=Path, help="目标 .png 或 .bmp 文件")
    wave = command("waveform", "导出一个通道的屏幕波形 CSV，保留运行状态", ["wave"])
    wave.add_argument("channel", type=channel_id, metavar="CH")
    wave.add_argument("path", nargs="?", type=Path, help="目标 .csv 文件，默认按时间命名")
    tb = command("timebase", "读取或设置主时基，例如 timebase 100ms --offset=0s")
    tb.add_argument("scale", nargs="?", type=quantity("s", True), help="每格时间，支持 s、ms、us、ns")
    tb.add_argument("--offset", type=quantity("s"), help="水平偏移，如 --offset=-1ms")
    ch = command("channel", "读取或设置单个通道，例如 channel 2 --scale 10mV", ["ch"])
    ch.add_argument("channel", type=channel_id, metavar="CH")
    ch.add_argument("--display", choices=("on", "off"))
    ch.add_argument("--scale", type=quantity("V", True), help="每格电压，例如 500mV")
    ch.add_argument("--offset", type=quantity("V"), help="垂直偏移，例如 --offset=-20mV")
    ch.add_argument("--probe", type=int, choices=(1, 10, 100, 1000), help="示波器探头倍率，须与实物一致")
    ch.add_argument("--coupling", type=str.upper, choices=("DC", "AC", "GND"))
    ch.add_argument("--bw", type=str.upper, choices=("20M", "OFF"), help="20 MHz 带宽限制")
    trig = command("trigger", "读取触发状态，指定源、斜率或电平时使用边沿触发")
    trig.add_argument("--source", metavar="CH", type=channel_id)
    trig.add_argument("--slope", choices=("rising", "falling", "both"))
    trig.add_argument("--level", type=quantity("V"), help="模拟通道触发电平，如 --level=-10mV")
    trig.add_argument("--sweep", choices=("auto", "normal", "single"))
    command("run", "开始或继续采集")
    command("stop", "停止采集，保留当前波形")
    command("single", "启动一次单次触发并返回即时状态")
    command("verify", "临时改变网格亮度 1 个百分点，读回并恢复，验证写控制")
    args = parser.parse_args(argv)
    if args.cmd is None:
        args.cmd = "status"
    if args.cmd == "capture":
        args.out = args.out or Path(datetime.now().strftime("rigol-%Y%m%d-%H%M%S-%f"))
        if args.out.exists():
            parser.error(f"输出目录已存在，未覆盖 {args.out}")
    if args.cmd in ("screen", "screenshot", "wave", "waveform"):
        trace = args.cmd in ("wave", "waveform")
        suffixes = (".csv",) if trace else (".png", ".bmp")
        stamp = datetime.now().strftime("%Y%m%d-%H%M%S-%f")
        prefix = f"rigol-{args.channel}" if trace else "rigol-screen"
        args.path = args.path or Path(f"{prefix}-{stamp}{suffixes[0]}")
        if args.path.suffix.lower() not in suffixes:
            parser.error("请选择文件格式 " + " / ".join(suffixes))
        if args.path.exists():
            parser.error(f"文件已存在，未覆盖 {args.path}")
    if args.cmd == "timebase" and args.scale is not None:
        steps = (base * 10**exp for exp in range(-9, 2) for base in (1, 2, 5))
        if not 5e-9 <= args.scale <= 50 or not any(math.isclose(args.scale, v) for v in steps):
            parser.error("主时基须在 5ns–50s 范围内，按 1/2/5 选择档位")
    return args


def save(path, data, **info):
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("xb") as output:
        output.write(data)
    return {"file": str(path.resolve()), **info}


def screenshot(scope, path):
    bmp = scope.link.block(":DISP:DATA? ON,OFF,BMP24")
    return save(path, screen_image(bmp, path.suffix.lower()), width=800, height=480)


def save_trace(scope, ch, path):
    data, dx = scope.waveform(ch)
    return save(path, data, channel=ch, mode="NORM", points=data.count(b"\n") - 1,
                interval_s=dx, display_rate_Hz=1 / dx)


def capture(scope, channels, folder):
    # No implicit STOP/RUN. The different reads can refer to successive sweeps.
    started = datetime.now().astimezone().isoformat()
    status = scope.status()
    measurements = scope.measure(channels)
    folder.mkdir(parents=True, exist_ok=False)
    screenshot(scope, folder / "screen.png")
    traces = {}
    for ch in measurements:
        trace = save_trace(scope, ch, folder / f"CH{ch[-1]}.csv")
        trace["file"] = Path(trace["file"]).name
        traces[ch] = trace
    record = {"started": started, "finished": datetime.now().astimezone().isoformat(),
              "readout": "sequential", "status": status, "measurements": measurements,
              "screen": "screen.png", "traces": traces}
    # Write this last, so a missing record.json identifies an interrupted capture.
    data = json.dumps(record, indent=2, ensure_ascii=False, allow_nan=False) + "\n"
    return save(folder / "record.json", data.encode("utf-8"), traces=traces)


def execute(scope, args):
    cmd = args.cmd
    if cmd == "idn":
        return scope.identity
    if cmd == "status":
        return scope.status()
    if cmd == "measure":
        return scope.measure(args.channels)
    if cmd == "verify":
        return scope.verify()
    if cmd == "capture":
        return capture(scope, args.channels, args.out)
    if cmd in ("screen", "screenshot"):
        return screenshot(scope, args.path)
    if cmd in ("wave", "waveform"):
        return save_trace(scope, args.channel, args.path)
    if cmd == "timebase":
        if args.scale is not None:
            scope.set_checked("TIM:SCAL", args.scale)
        if args.offset is not None:
            scope.set_checked("TIM:OFFS", args.offset)
        return scope.timebase()
    if cmd in ("channel", "ch"):
        ch = args.channel
        if args.scale is not None or args.offset is not None:
            scope.require_voltage(ch, visible=False)
        if args.scale is not None:
            ratio = args.probe or number(scope.get(ch + ":PROB"))
            if not 0.001 * ratio <= args.scale <= 10 * ratio:
                raise ValueError(f"{ratio:g}× 探头的量程为 {0.001*ratio:g}–{10*ratio:g} V/div")
        changes = {"PROB": args.probe, "COUP": args.coupling, "BWL": args.bw,
                   "SCAL": args.scale, "OFFS": args.offset,
                   "DISP": {"on": 1, "off": 0}.get(args.display)}
        for field, value in changes.items():
            if value is not None:
                scope.set_checked(ch + ":" + field, value)
        return {ch: scope.channel(ch)}
    if cmd == "trigger":
        if args.level is not None:
            source = args.source
            if source is None and scope.get("TRIG:MODE") == "EDGE":
                source = scope.get("TRIG:EDGE:SOUR")
            if not source or not re.fullmatch("CHAN[1-4]", source):
                raise ValueError("请用 --source 指定边沿触发的模拟通道")
            scope.require_voltage(source, visible=False)
        if args.source or args.slope or args.level is not None:
            if scope.get("TRIG:MODE") != "EDGE":
                scope.set_checked("TRIG:MODE", "EDGE")
            if args.source:
                scope.set_checked("TRIG:EDGE:SOUR", args.source)
            if args.slope:
                scope.set_checked("TRIG:EDGE:SLOP", {"rising": "POS", "falling": "NEG", "both": "RFAL"}[args.slope])
            if args.level is not None:
                scope.set_checked("TRIG:EDGE:LEV", args.level)
        if args.sweep:
            scope.set_checked("TRIG:SWE", {"auto": "AUTO", "normal": "NORM", "single": "SING"}[args.sweep])
        return scope.trigger()
    if cmd in ("run", "stop", "single"):
        scope.link.write({"run": ":RUN", "stop": ":STOP", "single": ":SING"}[cmd])
        time.sleep(0.1)
        return scope.trigger()
    raise ValueError(f"未知操作 {cmd}")


def main():
    args = parse_args()
    try:
        with usbtmc.connect() as link:
            result = execute(Scope(link), args)
        print(json.dumps(result, indent=2, ensure_ascii=False, allow_nan=False))
    except (ValueError, OSError, subprocess.CalledProcessError) as exc:
        print(f"rigol: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
