"""Synthetic H2 tests. Run with python3 -B scripts/test_analyze_h2_crosstalk.py."""
from collections import deque
from contextlib import redirect_stdout
import csv
import io
import struct
import unittest
from math import degrees, log10, sin, sqrt, tau
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import analyze_h2_crosstalk as analysis
import record_h2_crosstalk as record
from verify_h2_crosstalk import verify


def h2_capture(channel):
    """An independent 1 Vpp stimulus and offset binary ADC record."""
    body = bytearray()
    for i in range(18000):
        t = i * 520000000 // 12000
        sign = (0, 1, -1, 0)[i // 4500]
        phase = tau * (i % 75) / 75
        dac = 32768 + sign * round(1638.4 * sin(phase))
        raw = round(50 * sin(phase) + sign * 12 * sin(phase - 0.4))
        frame = (raw + 32768) << 16 | 0x3000
        body.extend(struct.pack('<IIIHH', t, t + 49 * 520, frame, dac, i))
    return struct.pack('<16I', 0x58324831,160,3,0,520000000,channel,18000,3,
                       0x198000,0x198000,15,record.checksum(body),12000,0,0,1) + body


class H2Transport:
    """Provide replies in memory, without opening a USB device."""
    def __init__(self, trace):
        self.trace = trace
        self.pending = deque()
        self.fd, self.seq, self.event = -1, 1, 254
        self.tests = []
        self.pinout = 2
        self.flags = 1

    def reply(self, kind, payload, event=False):
        seq = self.event if event else self.seq
        self.trace.writerow(('', '', '', 'RX', record.proto.encode(kind, seq, payload).hex()))
        self.pending.append((None, None, kind, seq, payload))
        if event:
            self.event = (self.event + 1) % 256

    def send(self, kind, payload):
        if kind == 1:
            self.reply(0x81, struct.pack('<BBBI', 1,1,self.pinout,42))
        else:
            self.reply(0x80, bytes((kind, 0)))
            if kind == 4:
                self.reply(0x83, struct.pack('<BBBHHHBB',3,0,1,10,0,32768,0,0), True)
            elif kind == 7:
                self.flags = 1 + 8 * payload[0]
            elif kind == 5:
                if payload[0]:
                    status = record.proto.TELEMETRY.pack(100, *([32768]*5), self.flags, 0, 0, 0, 0)
                    self.reply(0x82, status, True)
            elif kind == 0x13:
                self.tests.append(payload)
                data = h2_capture(payload[-1])
                for offset in range(0,len(data),224):
                    self.reply(0x86,struct.pack('<I',offset) + data[offset:offset+224])
            else:
                raise AssertionError(f'Unexpected command {kind}')
        self.seq += 1
        return self.seq - 1


class CrosstalkTest(unittest.TestCase):
    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.source = Path(folder.name) / '01_X.csv'

    def synthesize(self, corrupt=None):
        hz = 550000000
        with self.source.open('w', newline='') as f:
            writer = csv.writer(f)
            writer.writerow(('index phase dac_code adc_raw adc_ticks dac_ticks core_hz '
                             'channel record_status adc_frame_hex sequence dac_x dac_y dac_z dac_bias').split())
            for i in range(18000):
                phase = i // 4500
                sign = (0, 1, -1, 0)[phase]
                dac = i * hz // 12000
                adc = dac + 49 * (hz // 1000000)
                x = 32768 + sign * round(0.5 * 32768 / 10 * sin(tau * (i % 75) / 75))
                # A common tone larger than the response, plus a nearby interferer.
                y = 100 + 72 * sin(tau * 160 * adc / hz + 0.5)
                y += sign * 30 * sin(tau * 160 * adc / hz - 0.5)
                y += sign * 4 * sin(tau * 180 * adc / hz)
                if i % 4500 < 900:
                    y += 300   # a transient excluded from steady-state statistics
                raw = 32768 + round(y)
                row = [i, analysis.PHASES[phase], x, raw, adc, dac, hz, 'X', 'ok',
                       f'{raw:04x}3000', 1, x, 32768, 32768, 32768]
                if corrupt and i == corrupt[0]:
                    row[corrupt[1]] = corrupt[2] if corrupt[2] is not None else f'{raw:04x}3001'
                    writer.writerow(row)
                    break
                writer.writerow(row)

    def test_signed_response(self):
        self.synthesize()
        row, windows = analysis.analyze_channel(self.source, 'X')
        self.assertEqual(len(windows), 12)
        self.assertEqual(windows[0]['first_index'], 900)
        uv = 156.25 / sqrt(2)
        self.assertAlmostEqual(row['common_uV'], 72 * uv, delta=15)
        self.assertAlmostEqual(row['response_uV'], 30 * uv, delta=15)
        self.assertAlmostEqual(row['phase_deg'], degrees(-0.5), delta=0.1)
        self.assertAlmostEqual(row['dac_160Hz_rms_uV'], 5e5 / sqrt(2), delta=50)
        self.assertAlmostEqual(row['relative_dB'], 20 * log10(30 * 156.25 / 5e5), delta=0.03)
        self.assertAlmostEqual(row['neighbor_max_uV'], 4 * uv, delta=15)
        self.assertLess(row['off_residual_uV'], 1e-4)
        self.assertLess(row['pair_scatter_uV'], 1e-4)

    def test_reject_corrupt_data(self):
        for corruption in ((9, 3, 65535), (8, 4, 0), (7, 2, 32770), (9020, 2, 30000),
                           (2, 7, 'Y'), (1, 8, 'invalid'), (3, 9, '80003000'),
                           (4, 10, 3), (5, 12, 33000), (6, 0, 7), (8, 1, 'negative'), (3, 9, None)):
            with self.subTest(corruption=corruption):
                self.synthesize(corruption)
                with self.assertRaisesRegex(ValueError, f'sample {corruption[0]}:'):
                    analysis.read_trace(self.source)

    def test_h2_usb_replay(self):
        root = self.source.parent
        with (root/'usb_raw.csv').open('w', newline='') as f, redirect_stdout(io.StringIO()):
            trace = csv.writer(f)
            trace.writerow('host_time host_monotonic_ns action direction bytes_hex'.split())
            transport = H2Transport(trace)
            with patch('record_adc_noise.STMClient', return_value=transport), \
                 patch('record_adc_noise.fcntl.ioctl'):
                session = record.CrosstalkSession('mock',root,trace,csv.writer(io.StringIO()),board='self')
                session.measure()
            self.assertEqual(transport.tests, [b'XT16' + bytes([i]) for i in range(4)])
        with redirect_stdout(io.StringIO()):
            verify(root, 'self')
            analysis.analyze(root, 'self')
        with (root/'analysis/summary.csv').open() as f:
            rows = list(csv.DictReader(f))
        self.assertEqual(len(rows),4)
        for row in rows:
            self.assertAlmostEqual(float(row['response_uV']), 12 * 156.25 / sqrt(2), delta=30)

    def test_h2_limits(self):
        cfg = analysis.PROFILES['self']
        self.assertEqual(cfg.frame(32769), 0x80013000)
        self.assertTrue(cfg.timing_ok(0, 550000000, 0, 51*550))
        self.assertFalse(cfg.timing_ok(0, 550000000, 0, 51*550+1))
        self.assertFalse(cfg.timing_ok(0, 550000000, 0, 49*550-1))
        data = h2_capture(0)
        header = list(record.HEADER.unpack_from(data))
        for field, value in (('start_test', 0x018000), ('end_test', 0x198281), ('late_ticks', 1041)):
            changed = header.copy()
            changed[record.FIELDS.index(field)] = value
            altered = record.HEADER.pack(*changed) + data[record.HEADER.size:]
            self.assertFalse(record.unpack_capture(altered,0,cfg)[2], field)
        with self.assertRaisesRegex(ValueError, 'checksum'):
            record.unpack_capture(data[:-1]+b'\x00',0,cfg)

    def test_wrong_pong_prevents_drive(self):
        trace = csv.writer(io.StringIO())
        transport = H2Transport(trace)
        transport.pinout = 1
        with patch('record_adc_noise.STMClient', return_value=transport), \
             patch('record_adc_noise.fcntl.ioctl'), redirect_stdout(io.StringIO()):
            session = record.CrosstalkSession('mock',self.source.parent,trace,trace,board='self')
            with self.assertRaisesRegex(ValueError, 'pinout'):
                session.measure()
        self.assertEqual(transport.tests, [])


if __name__ == '__main__':
    unittest.main()
