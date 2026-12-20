"""Offline PA4 and ADC sweeps. All USB reads and writes terminate in FakeH7."""
from collections import deque
from contextlib import ExitStack, redirect_stdout
import io
from pathlib import Path
import struct
import sys
import tempfile
import unittest
from unittest.mock import patch, Mock

import analyze_adc_noise as noise_audit
import analyze_pa4_preamp as pa4_audit
import record_adc_noise as noise
import record_pa4_preamp as pa4


class FakeH7:
    def __init__(self):
        self.fd, self.seq, self.event = -1, 1, 255
        self.pending, self.dec = deque(), noise.proto.Decoder()
        self.data, self.sent = bytearray(), []
        self.ts, self.streams, self.cycles = 2**32-600, 0, 0
        self.pinout, self.flags = 2, 1
        self.test = (3, 0, 1, 10, 0, 32768, 0, 0)
        self.bad_sample = None

    def close(self):
        pass

    def read(self, fd, size):
        assert fd == self.fd and self.data
        # Split frames and combine ACK + telemetry into the same USB read.
        part = bytes(self.data[:min(1037,size)])
        del self.data[:len(part)]
        return part

    def reply(self, kind, payload, seq=None):
        if seq is None:
            seq = self.event
            self.event = (self.event + 1) % 256
        self.data.extend(noise.proto.encode(kind, seq, payload))

    def sample(self, hz, active=False, i=0):
        raw = 32768 - (i%20)*10 if active else 32768 + i%2
        flags = self.flags
        if active and i==2:
            if self.bad_sample=='rail':
                raw = 65535
            if self.bad_sample=='board':
                flags = 0x81  # Foreign board flag, even when full scales coincide.
        wave = (2,4,1) if active else (0,0,0)
        self.reply(0x82,noise.proto.TELEMETRY.pack(self.ts,*(32768,)*4,raw,flags,0,*wave))
        self.ts = (self.ts+1000//hz)%2**32

    def send(self, cmd, data):
        seq = self.seq
        self.seq += 1
        self.sent.append((cmd,data))
        if cmd==1:
            self.reply(0x81,struct.pack('<BBBI',1,1,self.pinout,3),seq)
            return seq
        self.reply(0x80,bytes([cmd,0]),seq)
        if cmd==4:
            self.reply(0x83,struct.pack('<BBBHHHBB',*self.test))
        if cmd==7:
            self.flags = 1+8*data[0]
        if cmd==0x14:
            _, _, self.cycles = struct.unpack('<4sHH',data)
        if cmd==5 and data[0]:
            self.streams += 1
            hz = data[1]
            if self.streams==2:
                for i in range(101 if hz==100 else 3101):
                    self.sample(hz,i=i)
            elif self.streams==3 and hz==100:
                for i in range(self.cycles*20):
                    self.sample(hz,True,i)
                for i in range(101):
                    self.sample(hz,i=i)
            else:
                self.sample(hz)
            self.sample(hz)  # Extra queued telemetry before the stream-off ACK.
        return seq


class RecordingTests(unittest.TestCase):
    def setUp(self):
        self.mock = FakeH7()
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        stack.enter_context(redirect_stdout(io.StringIO()))
        stack.enter_context(patch.object(noise,'STMClient',return_value=self.mock))
        stack.enter_context(patch.object(noise.fcntl,'ioctl'))
        stack.enter_context(patch.object(noise.select,'select',return_value=([-1],[],[])))
        stack.enter_context(patch.object(noise.os,'read',self.mock.read))
        stack.enter_context(patch.object(pa4.time,'sleep'))
        for module in (pa4,noise):
            stack.enter_context(patch.object(module,'ROOT',self.root))

    def record(self, **opts):
        port = Mock()
        port.name = 'cu.usbmodem-test'
        pa4.run(port,3300,4,'mock external network',**opts)
        return next((self.root/'captures/pa4_preamp').iterdir())

    def test_self_default(self):
        result = pa4_audit.audit(self.record())
        self.assertEqual((result['board'],result['group'],result['flags']),('SELF','B','0x1'))

    def test_self_range(self):
        result = pa4_audit.audit(self.record(group='C'))
        self.assertEqual((result['group'],result['range_V'],result['flags']),('C',10.24,'0x9'))
        self.assertIn((7,b'\x01'),self.mock.sent)

    def test_mismatched_group(self):
        for group in ('A', 'F'):
            with self.assertRaises(ValueError):
                self.record(group=group)
        self.assertFalse(self.mock.sent)

    def test_other_firmware(self):
        self.mock.pinout = 1
        with self.assertRaisesRegex(ValueError,'pinout'):
            self.record()
        self.assertEqual(self.mock.sent,[(1,b'')])

    def test_invalid_register_readback(self):
        self.mock.test = (3,0,1,0x2326,0,32768,0,0)
        with self.assertRaisesRegex(ValueError,'self-test'):
            self.record()
        self.assertEqual(self.mock.sent,[(1,b''),(4,b'\x01')])

    def test_wrong_preflight_flags(self):
        self.mock.flags = 0x41
        with self.assertRaisesRegex(ValueError,'flags'):
            self.record()
        self.assertNotIn(0x14,[k for k,_ in self.mock.sent])

    def check_abort(self, reason):
        self.mock.bad_sample = reason
        with self.assertRaisesRegex(ValueError,'Invalid pa4_sawtooth'):
            self.record(group='C')
        self.assertEqual(self.mock.sent[-2:],[(0x14,pa4.OFF),(5,pa4.STREAM_OFF)])
        self.assertTrue(list(self.root.rglob('adc_partial.csv')))

    def test_rail_stop(self):
        self.check_abort('rail')

    def test_confusable_scale_stop(self):
        self.check_abort('board')

    def test_self_noise(self):
        with patch.object(sys,'argv',['noise','mock','--plan','1C']):
            noise.main()
        self.assertEqual([p for k,p in self.mock.sent if k==7],[b'\x01',b'\x00'])
        folder = next((self.root/'captures/adc_noise').iterdir())
        noise_audit.analyze(folder, final=True)
        row = pa4_audit.read(folder/'analysis/trials.csv')[0]
        self.assertEqual((row['group'],row['n'],row['adc_flags']),('C','3000','9'))


if __name__ == '__main__':
    unittest.main()
