#!/usr/bin/env python3
"""Offline protocol tests, or pass one macOS USB CDC device for a live smoke test."""

import argparse
import binascii
import os
import select
import struct
import sys
import time
import unittest

SOF = b"\xAA\x55"
MAX_LEN = 240
CMD_PING = 0x01
CMD_SET_STREAM = 0x05
CMD_SET_BOARD = 0x06
CMD_SET_ADC_RANGE = 0x07
EVT_ACK = 0x80
EVT_PONG = 0x81
EVT_TELEMETRY = 0x82
TELEMETRY = struct.Struct("<IHHHHHBiBBB")
SELF_RANGES = (12.288, 10.24, 6.144, 5.12)


def supports_adc_flags(major, minor):
    # In v1.0, reserved bits 4:3 read zero even on an unverified ADS8685.
    return major == 1 and minor >= 1


def adc_scale(flags):
    """Return the bipolar positive full scale in V from a telemetry adc_flags byte."""
    if flags & 0x80:
        return 10.24
    return SELF_RANGES[(flags >> 3) & 3]


def checked_sample(payload, board, expected_scale=None):
    if len(payload) != TELEMETRY.size:
        raise ValueError(f"Invalid telemetry length: {len(payload)}")
    ts, _, _, _, _, raw, flags, _, state, _, _ = TELEMETRY.unpack(payload)
    if flags >> 7 != board:
        raise ValueError(f"ADC board mismatch at {ts} ms: flags=0x{flags:02X}")
    # RVS/BUSY, both AVDD alarms, range check and ADC self-test.
    if (flags & 0x67) != 1 or state >= 7 or raw in (0, 65535):
        raise ValueError(f"Invalid ADC sample at {ts} ms: raw={raw}, flags=0x{flags:02X}, state={state}")
    scale = adc_scale(flags)
    if expected_scale is not None and scale != expected_scale:
        raise ValueError(f"ADC range mismatch at {ts} ms: expected ±{expected_scale} V, got ±{scale} V")
    return ts, raw, flags, state


def crc16(data):
    return binascii.crc_hqx(data, 0xFFFF)


def encode(msg_type, seq, payload=b""):
    if len(payload) > MAX_LEN - 2:
        raise ValueError("payload exceeds 238 bytes")
    body = bytes((len(payload) + 2, msg_type, seq)) + payload
    return SOF + body + struct.pack("<H", crc16(body))


class Decoder:
    def __init__(self):
        self.buffer = bytearray()

    def feed(self, data=b"", *, partial_timed_out=False):
        self.buffer.extend(data)
        frames = []
        while self.buffer:
            start = self.buffer.find(SOF)
            if start == -1:
                self.buffer[:] = self.buffer[-1:] if self.buffer[-1] == SOF[0] else b""
                break
            del self.buffer[:start]
            if len(self.buffer) < 3:
                break
            length = self.buffer[2]
            if not 2 <= length <= MAX_LEN:
                del self.buffer[0]
                continue
            total = length + 5
            if len(self.buffer) < total:
                if not partial_timed_out:
                    break
                del self.buffer[0]
                partial_timed_out = False
                continue
            if crc16(self.buffer[2:total - 2]) != int.from_bytes(self.buffer[total - 2:total], "little"):
                del self.buffer[0]
                continue
            frames.append((self.buffer[3], self.buffer[4], bytes(self.buffer[5:total - 2])))
            del self.buffer[:total]
        return frames


class ProtocolTests(unittest.TestCase):
    def test_crc(self):
        self.assertEqual(crc16(b"123456789"), 0x29B1)

    def test_wire_bytes(self):
        packet = bytes.fromhex("AA 55 02 01 12 BE A3")
        self.assertEqual(encode(CMD_PING, 0x12), packet)
        self.assertEqual(Decoder().feed(packet), [(CMD_PING, 0x12, b"")])

    def test_set_board_wire_bytes(self):
        for mode, wire in ((0, "AA 55 03 06 12 00 AD C8"), (1, "AA 55 03 06 12 01 8C D8")):
            with self.subTest(board_mode=mode):
                payload = bytes((mode,))
                packet = bytes.fromhex(wire)
                self.assertEqual(encode(CMD_SET_BOARD, 0x12, payload), packet)
                self.assertEqual(Decoder().feed(packet), [(CMD_SET_BOARD, 0x12, payload)])

    def test_payload_limits_and_embedded_header(self):
        payload = SOF + bytes(range(236))
        self.assertEqual(Decoder().feed(encode(0x32, 255, payload)), [(0x32, 255, payload)])
        with self.assertRaises(ValueError):
            encode(1, 0, payload + b"x")

    def test_set_adc_range_wire_bytes(self):
        for code, crc in enumerate(("9D FF", "BC EF", "DF DF", "FE CF")):
            with self.subTest(code=code):
                payload = bytes([code])
                wire = bytes.fromhex(f"AA 55 03 07 12 {code:02x} {crc}")
                self.assertEqual(encode(CMD_SET_ADC_RANGE, 0x12, payload), wire)
                self.assertEqual(Decoder().feed(wire), [(CMD_SET_ADC_RANGE, 0x12, payload)])

    def test_adc_group_flags(self):
        for flags, board, scale in ((0x81, 1, 10.24), (0x01, 0, 12.288), (0x09, 0, 10.24),
                                    (0x11, 0, 6.144), (0x19, 0, 5.12)):
            with self.subTest(flags=flags):
                payload = TELEMETRY.pack(42, 0, 0, 0, 0, 32769, flags, -1, 0, 0, 0)
                self.assertEqual(len(payload), 22)
                self.assertEqual(checked_sample(payload, board, scale), (42, 32769, flags, 0))
                self.assertEqual(adc_scale(flags), scale)
                with self.assertRaises(ValueError):
                    checked_sample(payload, 1 - board, scale)
                with self.assertRaises(ValueError):
                    checked_sample(payload, board, 2.56)

    def test_bad_adc_measurements_rejected(self):
        for flags, state in ((0, 0), (3, 0), (5, 0), (0x21, 0), (0x41, 0), (1, 7), (1, 255)):
            with self.subTest(flags=flags, state=state):
                payload = TELEMETRY.pack(42, 0, 0, 0, 0, 32767, flags, 0, state, 0, 0)
                with self.assertRaises(ValueError):
                    checked_sample(payload, 0)
        with self.assertRaises(ValueError):
            checked_sample(bytes(21), 0)

    def test_partial_at_every_byte(self):
        frame = encode(0x21, 4, b"\xff\xdc\x05")
        for i in range(1, len(frame)):
            with self.subTest(split=i):
                decoder = Decoder()
                self.assertEqual(decoder.feed(frame[:i]), [])
                self.assertEqual(decoder.feed(frame[i:]), [(0x21, 4, b"\xff\xdc\x05")])

    def test_diagnostic_preserves_frames_after_ack(self):
        from collections import deque
        from unittest.mock import patch
        import h2_loopback as diagnostic

        client = diagnostic.STMClient.__new__(diagnostic.STMClient)
        client.fd = -1  # No serial port. One read contains an ACK and two complete events.
        client.dec, client.pending = Decoder(), deque()
        data = encode(EVT_ACK, 7, b"\x33\0") + encode(0x85, 1, b"\0\0\1\0\x80\1\x80") + encode(0x85, 2, b"\1\0\0")
        with patch.object(select, "select", return_value=([-1], [], [])), patch.object(os, "read", return_value=data) as read:
            self.assertEqual(client.recv_until(lambda f: f[0] == EVT_ACK)[1][1], 7)
            first = client.recv_until(lambda f: f[0] == 0x85)[1]
            last = client.recv_until(lambda f: f[0] == 0x85)[1]
            self.assertEqual(diagnostic.iv_chunk(first[2], 0), [(32768, 32769)])
            self.assertEqual(diagnostic.iv_chunk(last[2], 1), [])
            read.assert_called_once()
        for payload in [last[2], first[2][:-1], b"\0\0", bytes([0, 0, 33]) + bytes(132)]:
            with self.assertRaises(ValueError):
                diagnostic.iv_chunk(payload, 0)

    def test_diagnostic_uses_confirmed_scale(self):
        import h2_loopback as diagnostic

        client = diagnostic.STMClient.__new__(diagnostic.STMClient)
        client.board, client.scale = 0, None
        for flags, raw, accepted in ((0x19, 32769, True), (0x01, 32769, False), (0x19, 65535, False)):
            sample = TELEMETRY.pack(42, 0, 0, 0, 0, raw, flags, 0, 0, 0, 0)
            if accepted:
                _, adc, _, _ = client.sample(sample)
                self.assertEqual(diagnostic.adc_to_v(adc, client.scale), 0.00015625)
            else:
                with self.assertRaises(ValueError):
                    client.sample(sample)

    def test_diagnostic_rejects_unverified_firmware_before_output(self):
        from unittest.mock import patch
        import h2_loopback as diagnostic

        self.assertTrue(supports_adc_flags(1, 1))
        with patch.object(diagnostic, "STMClient") as factory, patch("builtins.print"):
            client = factory.return_value
            client.send.return_value = 1
            client.recv_until.return_value = ([], (EVT_PONG, 1, struct.pack("<BBBI", 1, 0, 1, 500)))
            with self.assertRaisesRegex(RuntimeError, "firmware"):
                diagnostic.run_diagnostic("mock", 0, 2, False, False, "")
            client.send.assert_called_once_with(CMD_PING)
            client.cmd_ack.assert_not_called()
            client.close.assert_called_once()

    def test_loopback_rejects_wrong_pinout_before_drive(self):
        from unittest.mock import patch
        import h2_loopback as diagnostic

        with patch.object(diagnostic, "STMClient") as factory, patch("builtins.print"):
            client = factory.return_value
            client.send.return_value = 1
            client.recv_until.return_value = ([], (EVT_PONG, 1, struct.pack("<BBBI", 1, 1, 1, 500)))
            with self.assertRaisesRegex(RuntimeError, "pinout"):
                diagnostic.run_diagnostic("mock", 0, 2, False, False, "")
            client.send.assert_called_once_with(CMD_PING)
            client.cmd_ack.assert_not_called()
            client.close.assert_called_once()

    def test_diagnostic_rejects_wrong_and_failed_ack(self):
        from unittest.mock import Mock
        import h2_loopback as diagnostic

        client = diagnostic.STMClient.__new__(diagnostic.STMClient)
        client.send = Mock(return_value=7)
        for payload in (bytes([CMD_SET_BOARD, 0]), bytes([CMD_SET_ADC_RANGE, 4])):
            client.recv_until = Mock(return_value=([], (EVT_ACK, 7, payload)))
            with self.assertRaises(RuntimeError):
                client.cmd_ack(CMD_SET_ADC_RANGE, b"\1")

    def test_concatenated_and_noisy_stream(self):
        decoder = Decoder()
        self.assertEqual(decoder.feed(b"noise\xAA"), [])
        self.assertEqual(decoder.feed(
            encode(1, 255) + b"\xAA\x55\x01" + encode(2, 0) + b"\xAA"
        ), [(1, 255, b""), (2, 0, b"")])
        self.assertEqual(decoder.feed(encode(1, 1)[1:]), [(1, 1, b"")])

    def test_crc_error_recovers_embedded_frame(self):
        good = encode(1, 135)
        bad = bytearray(encode(0x11, 2, good))
        bad[-1] ^= 0x80
        self.assertEqual(Decoder().feed(bad + encode(1, 136)), [(1, 135, b""), (1, 136, b"")])

    def test_corrupted_length_resync_after_idle(self):
        decoder = Decoder()
        self.assertEqual(decoder.feed(b"\xAA\x55\xf0\x01\x10" + encode(1, 17)), [])
        self.assertEqual(decoder.feed(partial_timed_out=True), [(1, 17, b"")])

    def test_firmware_stop_recovery(self):
        """Feed Python wire vectors to the real C parser. The test clock never advances."""
        from pathlib import Path
        import subprocess
        import tempfile

        firmware = Path(__file__).resolve().parents[1]
        src = firmware / "Core" / "Src"
        stop = encode(0x02, 9)
        vectors = {
            "stop": stop,
            "bad_crc": stop[:-1] + bytes([stop[-1] ^ 1]),
            "corrupt": bytes.fromhex("AA 55 F0 01 03"),
            "approach": encode(0x30, 2, stop + bytes(20 - len(stop))),
            "oversized": encode(0x30, 3, bytes(21)),
            "complete_bad_len": encode(0x30, 4, stop + bytes(21 - len(stop))),
        }
        arrays = "".join(f"static const unsigned char {k}[] = {{{','.join(map(str, v))}}};\n"
                         for k, v in vectors.items())
        harness = arrays + r"""
#include <assert.h>
#include "proto_usb.h"
#include "usbd_cdc_if.h"
uint32_t HAL_GetTick(void) { return 0; }
uint8_t CDC_Transmit_HS(uint8_t *p, uint16_t n) { (void)p; (void)n; return USBD_OK; }

static void fragmented(const uint8_t *frame, unsigned n) {
    proto_frame_t f;
    for (unsigned i = 1; i < n; ++i) {
        proto_usb_rx(frame, i);
        assert(!proto_stop_pending() && !proto_peek(&f));
        proto_usb_rx(frame + i, n - i);
        assert(!proto_stop_pending() && proto_peek(&f));
        assert(f.crc_ok && f.type == CMD_APPROACH_START && f.length == n - 7);
        proto_consume();
    }
}

int main(void) {
    proto_frame_t f;
    proto_usb_link(true);
    assert(proto_usb_poll());
    fragmented(approach, sizeof approach);   /* Valid 20-byte payload includes STOP bytes. */
    fragmented(oversized, sizeof oversized); /* Still delivered for ERR_BAD_LEN. */
    proto_usb_rx(complete_bad_len, sizeof complete_bad_len);
    assert(!proto_stop_pending() && proto_peek(&f) && f.crc_ok && f.length == 21);
    proto_consume();
    for (unsigned i = 0; i < sizeof stop; ++i) {
        proto_usb_rx(corrupt, sizeof corrupt);
        proto_usb_rx(bad_crc, sizeof bad_crc);
        proto_usb_rx(stop, i);
        assert(!proto_stop_pending() && !proto_peek(&f));
        proto_usb_rx(stop + i, sizeof stop - i);
        assert(proto_stop_pending() && proto_peek(&f));
        assert(f.crc_ok && f.type == CMD_STOP && f.seq == 9 && f.length == 0);
        proto_consume();
        assert(!proto_stop_pending() && !proto_peek(&f));
    }
    return 0;
}
"""
        with tempfile.TemporaryDirectory() as tmp:
            exe = Path(tmp) / "stop_test"
            subprocess.run([os.environ.get("CC", "cc"), "-std=c11", "-Wall", "-Wextra", "-Werror",
                            "-I", firmware.parent / "tests" / "mock", "-I", src,
                            src / "proto_usb.c", "-x", "c", "-", "-o", exe],
                           input=harness, text=True, check=True, timeout=30)
            subprocess.run([exe], check=True, cwd=tmp, timeout=5)


def write_all(fd, data, deadline):
    remaining = memoryview(data)
    while remaining:
        _, writable, _ = select.select([], [fd], [], max(0, deadline - time.monotonic()))
        if not writable:
            raise TimeoutError("USB CDC write timed out")
        try:
            written = os.write(fd, remaining)
            if written <= 0:
                raise OSError("USB CDC write stalled")
            remaining = remaining[written:]
        except BlockingIOError:
            continue


def smoke_test(path):
    import array
    import fcntl
    import termios
    import tty

    fd = os.open(path, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
    try:
        tty.setraw(fd)
        attrs = termios.tcgetattr(fd)
        attrs[2] |= termios.CLOCAL | termios.CREAD
        attrs[4] = attrs[5] = termios.B115200
        termios.tcsetattr(fd, termios.TCSANOW, attrs)
        modem_bits = array.array("i", [termios.TIOCM_DTR | termios.TIOCM_RTS])
        fcntl.ioctl(fd, termios.TIOCMBIS, modem_bits)
        termios.tcflush(fd, termios.TCIFLUSH)

        decoder = Decoder()
        deadline = time.monotonic() + 3
        ping_seq, stream_seq = 0xA1, 0xA2
        # Enable the default telemetry rate without changing any actuator output.
        requests = encode(CMD_PING, ping_seq) + encode(CMD_SET_STREAM, stream_seq, struct.pack("<BH", 1, 25))
        write_all(fd, requests, deadline)
        pong = None
        ack = telemetry = False
        while time.monotonic() < deadline and not (pong and ack and telemetry):
            ready, _, _ = select.select([fd], [], [], min(0.1, max(0, deadline - time.monotonic())))
            if ready:
                try:
                    data = os.read(fd, 4096)
                except BlockingIOError:
                    continue
                if not data:
                    raise OSError("USB CDC disconnected")
                frames = decoder.feed(data)
            else:
                frames = decoder.feed(partial_timed_out=True)
            for msg_type, seq, payload in frames:
                if msg_type == EVT_PONG and seq == ping_seq:
                    pong = struct.unpack("<BBBI", payload)
                elif msg_type == EVT_ACK and seq == stream_seq:
                    if payload != bytes((CMD_SET_STREAM, 0)):
                        raise ValueError(f"unexpected stream ACK payload {payload.hex()}")
                    ack = True
                elif msg_type == EVT_TELEMETRY and ack:
                    telemetry = TELEMETRY.unpack(payload)
        if not (pong and ack and telemetry):
            raise TimeoutError(f"expected PONG, stream ACK and telemetry, received {bool(pong)}, {ack}, {telemetry}")
        major, minor, hardware, uptime = pong
        print(f"USB CDC OK, firmware {major}.{minor}, hardware {hardware}, uptime {uptime} ms")
        ts, _, _, _, _, raw, flags, _, state, _, _ = telemetry
        print(f"ts_ms={ts}, adc_raw={raw}, adc_flags=0x{flags:02X}, sys_state={state}")
        if hardware != 2 or flags & 0x80:
            raise ValueError("Expected H2 firmware and SELF telemetry")
        if not supports_adc_flags(major, minor):
            print("Warning: unverified ADC range. Requires v1.1-compatible firmware.", file=sys.stderr)
        elif (flags & 0x67) != 1 or state >= 7 or raw in (0, 65535):
            print("Warning: ADC/state invalid. USB connectivity alone does not validate ADC data.", file=sys.stderr)
        else:
            print(f"ADC self ±{adc_scale(flags)} V")
    finally:
        os.close(fd)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("device", nargs="?", help="USB CDC device such as /dev/cu.usbmodem…")
    args = parser.parse_args()
    if args.device is None:
        result = unittest.main(argv=[sys.argv[0]], exit=False)
        return 0 if result.result.wasSuccessful() else 1
    try:
        smoke_test(args.device)
    except (OSError, ValueError, struct.error) as error:
        print(f"USB CDC smoke test failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
