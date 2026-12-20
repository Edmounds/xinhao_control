#!/usr/bin/env python3
"""Standalone USB CDC live hardware diagnostic & DAC->ADC loopback test for STM32H723 + H2."""

import argparse
import array
from collections import deque
import csv
import fcntl
import math
import os
import select
import struct
import sys
import termios
import time

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, SCRIPT_DIR)
import test_protocol as proto  # noqa: E402

CHANNELS = [(0, "DACX"), (1, "DACY"), (2, "DACZ"), (3, "Bias")]


def v_to_dac(volts: float) -> int:
    code = int(round((volts + 10.0) / 20.0 * 65536.0))
    return max(0, min(65535, code))


def adc_to_v(raw: float, scale: float) -> float:
    return (raw - 32768.0) * (scale / 32768.0)


def iv_chunk(payload, expected_offset):
    if len(payload) < 3:
        raise ValueError("Truncated I-V chunk")
    offset, count = struct.unpack_from("<HB", payload)
    if offset != expected_offset or count > 32 or len(payload) != 3 + count * 4:
        raise ValueError(f"Invalid I-V chunk at {offset}, expected {expected_offset} (count={count})")
    return list(struct.iter_unpack("<HH", payload[3:]))


class STMClient:
    def __init__(self, port: str, board: int):
        self.port = port
        self.board = board
        self.dec = proto.Decoder()
        self.pending = deque()
        self.scale = None
        self.seq = 1
        self.fd = os.open(port, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
        try:
            attrs = termios.tcgetattr(self.fd)
            attrs[0] = attrs[1] = attrs[3] = 0
            attrs[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
            attrs[4] = attrs[5] = termios.B115200
            attrs[6][termios.VMIN], attrs[6][termios.VTIME] = 1, 0
            termios.tcsetattr(self.fd, termios.TCSANOW, attrs)
            modem_bits = array.array("i", [termios.TIOCM_DTR | termios.TIOCM_RTS])
            fcntl.ioctl(self.fd, termios.TIOCMBIS, modem_bits)
            time.sleep(0.1)
            termios.tcflush(self.fd, termios.TCIFLUSH)
        except BaseException:
            self.close()
            raise

    def close(self):
        os.close(self.fd)

    def send(self, msg_type: int, payload: bytes = b"") -> int:
        s = self.seq
        self.seq = (self.seq + 1) & 0xFF
        proto.write_all(self.fd, proto.encode(msg_type, s, payload), time.monotonic() + 1.0)
        return s

    def recv_until(self, pred, timeout: float = 2.0):
        end = time.monotonic() + timeout
        frames = []
        while True:
            while self.pending:
                item = self.pending.popleft()
                frames.append(item)
                if pred(item):
                    return frames, item
            if time.monotonic() >= end:
                return frames, None
            r, _, _ = select.select([self.fd], [], [], 0.03)
            if not r:
                continue
            try:
                chunk = os.read(self.fd, 4096)
            except BlockingIOError:
                continue
            if not chunk:
                raise OSError("USB CDC disconnected")
            # The same read can contain ACK + telemetry or multiple I-V chunks.
            self.pending.extend(self.dec.feed(chunk))

    def cmd_ack(self, msg_type: int, payload: bytes = b"", timeout: float = 1.5) -> int:
        s = self.send(msg_type, payload)
        _, ack = self.recv_until(lambda f: f[0] == 0x80 and f[1] == s, timeout)
        if not ack:
            raise RuntimeError(f"Timeout waiting EVT_ACK for cmd 0x{msg_type:02X}")
        orig, err = struct.unpack("<BB", ack[2])
        if orig != msg_type or err:
            raise RuntimeError(f"Command 0x{msg_type:02X}: unexpected ACK 0x{orig:02X}, err={err}")
        return err

    def sample(self, payload):
        ts, raw, flags, state = proto.checked_sample(payload, self.board, self.scale)
        self.scale = proto.adc_scale(flags)
        return ts, raw, flags, state

    def sample_adc_avg(self, count: int = 5, settle_s: float = 0.06):
        time.sleep(settle_s)
        termios.tcflush(self.fd, termios.TCIFLUSH)
        self.pending.clear()
        self.dec = proto.Decoder()
        samples = []
        end = time.monotonic() + 1.5
        while len(samples) < count and time.monotonic() < end:
            _, frame = self.recv_until(lambda f: f[0] == 0x82, 0.3)
            if frame:
                _, araw, aflags, state = self.sample(frame[2])
                if state != 0:
                    raise ValueError(f"ADC baseline expected Idle, got state={state}")
                samples.append((araw, aflags, state))
        if len(samples) != count:
            raise RuntimeError(f"Incomplete ADC average ({len(samples)}/{count})")
        avg_raw = sum(x[0] for x in samples) / len(samples)
        return avg_raw, adc_to_v(avg_raw, self.scale), samples[-1][1], samples[-1][2]


def run_diagnostic(port: str, board: int, test_v: float, run_wave: bool, run_iv: bool, save_csv: str,
                   adc_range=None):
    if adc_range is not None and (board != 0 or adc_range not in proto.SELF_RANGES):
        raise ValueError("Only the self board supports selectable bipolar ADC ranges")
    if not math.isfinite(test_v) or not (0 < test_v <= 10):
        raise ValueError("Test amplitude must be in (0, 10] V")
    cli = STMClient(port, board=board)
    outputs_active = False
    try:
        # 1. PING + STOP + SET_BOARD
        t0 = time.monotonic()
        s = cli.send(0x01)
        _, pong = cli.recv_until(lambda f: f[0] == 0x81 and f[1] == s, 1.5)
        if not pong:
            raise RuntimeError("No EVT_PONG")
        rtt = (time.monotonic() - t0) * 1000.0
        fw_maj, fw_min, hw_rev, uptime = struct.unpack("<BBBI", pong[2])
        print(f"[1] PING OK: fw=v{fw_maj}.{fw_min} rev={hw_rev} uptime={uptime}ms RTT={rtt:.2f}ms")
        if not proto.supports_adc_flags(fw_maj, fw_min):
            raise RuntimeError("ADC range verification requires v1.1-compatible firmware")

        if hw_rev != 2 or board != 0:
            raise RuntimeError("Expected H2 firmware (pinout 2, self)")
        cli.cmd_ack(0x02)  # CMD_STOP
        err = cli.cmd_ack(proto.CMD_SET_BOARD, bytes([board]))
        print(f"[2] SET_BOARD(self): err={err}")
        if adc_range is not None:
            cli.cmd_ack(proto.CMD_SET_ADC_RANGE, bytes([proto.SELF_RANGES.index(adc_range)]))
            cli.scale = adc_range
        err_rst = cli.cmd_ack(0x03, timeout=2.0)
        print(f"[2b] CMD_RESET (zero DACs, reinitialize ADC): err={err_rst}")
        cli.cmd_ack(proto.CMD_SET_STREAM, struct.pack("<BH", 1, 50))

        # 2. Zero all DACs and measure baseline
        cli.cmd_ack(0x11, struct.pack("<HHHH", 0x8000, 0x8000, 0x8000, 0x8000))
        raw0, v0, flags0, state0 = cli.sample_adc_avg(count=6, settle_s=0.1)
        print(f"[3] Baseline (all DAC=0V, ADC ±{cli.scale} V): adc={v0:+.4f} V (raw={raw0:.1f}, flags=0x{flags0:02X}, state={state0})")
        if test_v >= cli.scale:
            raise ValueError(f"Test amplitude must be below the confirmed ±{cli.scale} V ADC range")

        # 3. Probe each DAC channel at +test_v and -test_v
        print(f"\n[4] Per-Channel DAC -> ADC Loopback Probe (±{test_v:.1f} V):")
        print(f"    {'Channel':<8} {'ADC @ +V':>12} {'ADC @ -V':>12} {'Delta(V)':>12}  Status")
        responsive = []
        outputs_active = True
        for ch, name in CHANNELS:
            cli.cmd_ack(0x10, struct.pack("<BH", ch, v_to_dac(+test_v)))
            _, vp, _, _ = cli.sample_adc_avg(count=5, settle_s=0.08)
            cli.cmd_ack(0x10, struct.pack("<BH", ch, v_to_dac(-test_v)))
            _, vm, _, _ = cli.sample_adc_avg(count=5, settle_s=0.08)
            cli.cmd_ack(0x10, struct.pack("<BH", ch, 0x8000))
            delta = vp - vm
            hit = abs(delta) > 0.2
            if hit:
                responsive.append((ch, name, delta))
            status = "response" if hit else "below 0.2 V threshold"
            print(f"    {name:<8} {vp:+10.4f} V {vm:+10.4f} V {delta:+10.4f} V  {status}")

        # Auto diagnosis
        print("\n[5] Auto Diagnosis:")
        names = {n for _, n, _ in responsive}
        if not responsive:
            print(f"    -> ADC baseline {v0:+.3f} V. No response above threshold. Check wiring and rails separately.")
        elif names == {"Bias"}:
            print("    -> Response consistent with a bias loopback. Confirm wiring separately.")
        elif names == {"DACX", "DACZ"}:
            print("    -> Response consistent with X-Z or -(Z+X). Confirm wiring separately.")
        elif names == {"DACY", "DACZ"}:
            print("    -> Response consistent with Y-Z or -(Z+Y). Confirm wiring separately.")
        else:
            print(f"    -> Active channels: {', '.join(sorted(names))}")

        # 4. Optional sine wave loopback capture on first responsive channel
        if run_wave and responsive:
            wch, wname, _ = responsive[0]
            print(f"\n[6] Dynamic Sine Wave Test on {wname} (0.5 Hz, ±{test_v:.1f} V, 2.5 s):")
            cli.cmd_ack(0x12, struct.pack("<BBHhh", wch, 3, 50, int(test_v * 1000), 0))
            t_start = time.monotonic()
            pts = []
            while time.monotonic() - t_start < 2.5:
                _, frame = cli.recv_until(lambda f: f[0] == 0x82, 0.2)
                if frame:
                    ts, araw, flags, state = cli.sample(frame[2])
                    if state != 2:
                        raise ValueError(f"Expected WaveRunning, got state={state}")
                    if not pts:
                        start_ms = ts
                    pts.append((((ts - start_ms) & 0xffffffff) / 1000, adc_to_v(araw, cli.scale),
                                ts, araw, flags, state, "self", cli.scale))
            cli.cmd_ack(0x02)
            cli.cmd_ack(0x11, struct.pack("<HHHH", 0x8000, 0x8000, 0x8000, 0x8000))
            if not pts:
                raise RuntimeError("No waveform samples received")
            vs = [p[1] for p in pts]
            print(f"    Captured {len(pts)} pts: min={min(vs):+.4f} V, max={max(vs):+.4f} V, Vpp={max(vs)-min(vs):.4f} V")
            gaps = sum(not 19 <= (b[2] - a[2]) % (1 << 32) <= 21 for a, b in zip(pts, pts[1:]))
            if gaps:
                print(f"Warning: {gaps} device timestamp intervals outside 19–21 ms", file=sys.stderr)
            if save_csv:
                with open(save_csv, "w", newline="") as f:
                    w = csv.writer(f)
                    w.writerow(["t_sec", "adc_volts", "ts_ms", "adc_raw", "adc_flags", "sys_state",
                                "board", "adc_full_scale_v"])
                    w.writerows(pts)
                print(f"    Saved wave CSV to {save_csv}")

        # 5. Optional I-V sweep check
        if run_iv:
            print(f"\n[7] I-V Sweep Test (-{test_v:.1f} V .. +{test_v:.1f} V, step 50 mV):")
            step_code = max(1, int(round(0.05 / 20.0 * 65536.0)))
            cli.cmd_ack(0x33, struct.pack("<HHHH", v_to_dac(-test_v), v_to_dac(+test_v), step_code, 8))
            iv_pts = []
            end = time.monotonic() + 6.0
            while time.monotonic() < end:
                _, frame = cli.recv_until(lambda f: f[0] in (0x85, proto.EVT_TELEMETRY), 0.5)
                if not frame:
                    continue
                if frame[0] == proto.EVT_TELEMETRY:
                    cli.sample(frame[2])
                    continue
                points = iv_chunk(frame[2], len(iv_pts))
                if not points:
                    break
                for bcode, araw in points:
                    if araw in (0, 65535):
                        raise ValueError(f"I-V ADC at rail: raw={araw}")
                    bv = (bcode / 65536.0) * 20.0 - 10.0
                    av = adc_to_v(araw, cli.scale)
                    iv_pts.append((bv, av))
            else:
                raise TimeoutError("Incomplete I-V sweep: no end marker")
            expected = 1 + math.ceil((v_to_dac(test_v) - v_to_dac(-test_v)) / step_code)
            if len(iv_pts) != expected:
                raise ValueError(f"Expected {expected} I-V points, got {len(iv_pts)}")
            if iv_pts:
                v0_pt = min(iv_pts, key=lambda x: abs(x[0]))
                slope = (iv_pts[-1][1] - iv_pts[0][1]) / max(1e-6, iv_pts[-1][0] - iv_pts[0][0])
                print(f"    Collected {len(iv_pts)} pts: start=({iv_pts[0][0]:+.2f}V -> {iv_pts[0][1]:+.4f}V), "
                      f"zero=({v0_pt[0]:+.3f}V -> {v0_pt[1]:+.4f}V), end=({iv_pts[-1][0]:+.2f}V -> {iv_pts[-1][1]:+.4f}V), "
                      f"dV_adc/dV_bias={slope:+.4f}")
    finally:
        try:
            if outputs_active:
                cli.cmd_ack(0x02)
                cli.cmd_ack(0x11, struct.pack("<HHHH", 0x8000, 0x8000, 0x8000, 0x8000))
        finally:
            cli.close()


def main():
    ap = argparse.ArgumentParser(allow_abbrev=False, description="Active DAC loopback test. Resets outputs and drives all channels.")
    ap.add_argument("--port", required=True, help="H2 USB CDC port (/dev/cu.usbmodem...)")
    ap.add_argument("--isolated-outputs", action="store_true", required=True,
                    help="Confirm isolation from actuators, high voltage, probe and sample")
    ap.add_argument("--adc-range", type=float, choices=proto.SELF_RANGES,
                    help="Set ADS8685 bipolar full scale (self only). Defaults to firmware readback.")
    ap.add_argument("--volts", type=float, default=2.0, help="Probe test amplitude in volts")
    ap.add_argument("--wave", action="store_true", help="Run 0.5 Hz sine wave loopback capture on active channel")
    ap.add_argument("--iv", action="store_true", help="Run I-V sweep diagnostic")
    ap.add_argument("--save-wave-csv", default="", help="Optional CSV output path for sine wave capture")
    args = ap.parse_args()

    if not args.port.startswith("/dev/cu.usbmodem"):
        ap.error("Select an H2 USB CDC port")
    run_diagnostic(args.port, 0, args.volts, args.wave, args.iv, args.save_wave_csv, args.adc_range)


if __name__ == "__main__":
    main()
