"""Offline regression tests. No connected hardware or libusb installation needed."""
import contextlib
import io
from pathlib import Path
import struct
import tempfile
import unittest
from unittest.mock import patch

import rigol
import usbtmc


def frame(tag, payload, last=True):
    packet = struct.pack("<BBBBIB3x", 2, tag, 255 - tag, 0, len(payload), int(last)) + payload
    return [packet[i:i + 64] for i in range(0, len(packet), 64)]


class TransportTests(unittest.TestCase):
    def test_short_usb_packets_and_empty_terminator(self):
        receive = iter([b""] + frame(2, b"x" * 59 + b"\n"))
        sent = []
        self.assertEqual(usbtmc.USBTMC(sent.append, receive.__next__).query("*IDN?"), "x" * 59)
        self.assertEqual(sent[0][12:], b"*IDN?\n\0\0")
        self.assertEqual(sent[1][:3], bytes((2, 2, 253)))

    @patch("time.sleep", lambda _: None)
    def test_early_first_frame_is_drained_and_retried_without_filtering_samples(self):
        codes = b"a" * 1199 + b"\n"
        block = b"#9000001200" + codes + b"\n"
        stale = block[:699] + b"\n" + block[700:]
        packets = frame(2, stale[:500], False) + frame(3, stale[500:]) + frame(5, block)
        link = usbtmc.USBTMC(lambda _: None, iter(packets).__next__)
        self.assertEqual(link.block(":WAV:DATA?"), codes)

    @patch("time.sleep", lambda _: None)
    def test_suspect_capture_is_never_saved_after_two_attempts(self):
        packets = []
        for tag in (2, 5):
            packets.extend(frame(tag, b"#3501" + b"a" * 495, False) + frame(tag + 1, b"aaaaaa"))
        link = usbtmc.USBTMC(lambda _: None, iter(packets).__next__)
        with self.assertRaises(OSError):
            link.block(":WAV:DATA?")

    def test_invalid_block_and_headers(self):
        for data in (b"", b"#", b"#0", b"#21", b"#14abc", b"#12abc"):
            with self.subTest(data=data), self.assertRaises(ValueError):
                usbtmc.parse_block(data)
        with self.assertRaises(OSError):
            usbtmc.USBTMC(lambda _: None, iter(frame(3, b"0")).__next__).query("*IDN?")
        with self.assertRaises(ValueError):
            rigol.screen_image(b"BM123", ".bmp")


class FakeLink:
    def __init__(self):
        self.values = {
            "*IDN": "RIGOL TECHNOLOGIES,DS1104Z Plus,TEST,0.0",
            ":DISP:GBR": "50", ":TIM:SCAL": "0.1", ":TIM:OFFS": "0",
            ":CHAN2:DISP": "1", ":CHAN2:UNIT": "VOLT", ":CHAN2:PROB": "10",
            ":CHAN2:SCAL": "1", ":CHAN2:OFFS": "0", ":CHAN2:COUP": "DC", ":CHAN2:BWL": "OFF",
            ":TRIG:MODE": "EDGE", ":TRIG:STAT": "AUTO", ":TRIG:SWE": "AUTO",
            ":TRIG:EDGE:SOUR": "CHAN1", ":TRIG:EDGE:SLOP": "POS", ":TRIG:EDGE:LEV": "0",
            ":WAV:SOUR": "CHAN1", ":WAV:MODE": "RAW", ":WAV:FORM": "WORD",
            ":WAV:STAR": "2000", ":WAV:STOP": "3000", ":WAV:PRE": "0,0,2,1,0.1,0,0,1,0,127",
        }
        self.sent = []

    def query(self, command):
        if command.startswith(":MEAS:ITEM?"):
            return "9.9e37" if "FREQ" in command else "0.25"
        return self.values[command.rstrip("?")]

    def write(self, command):
        self.sent.append(command)
        if command in (":RUN", ":STOP", ":SING"):
            return
        name, value = command.split()
        self.values[name] = value
        if int(self.values[":WAV:STAR"]) > int(self.values[":WAV:STOP"]):
            raise ValueError("invalid point range")

    def block(self, command):
        raise OSError("simulated transfer failure")


class ScopeTests(unittest.TestCase):
    def setUp(self):
        self.link = FakeLink()
        self.scope = rigol.Scope(self.link)
        sleep = patch("time.sleep", lambda _: None)
        sleep.start()
        self.addCleanup(sleep.stop)

    def invoke(self, *args):
        return rigol.execute(self.scope, rigol.parse_args(args))

    def test_identity_and_read_only_queries(self):
        self.assertEqual(rigol.parse_args([]).cmd, "status")
        self.invoke("ch", "CH2")
        self.invoke("timebase")
        self.invoke("trigger")
        self.assertIsNone(self.invoke("measure", "2")["CHAN2"]["FREQ_Hz"])
        self.link.values[":CHAN2:DISP"] = "0"
        with self.assertRaises(ValueError):
            self.scope.waveform("CHAN2")
        self.link.values["*IDN"] = "RIGOL TECHNOLOGIES,DS1054Z,TEST,0"
        with self.assertRaises(ValueError):
            rigol.Scope(self.link)
        self.assertEqual(self.link.sent, [])

    def test_settings_and_units(self):
        self.invoke("timebase", "50ms", "--offset=-12us")
        self.invoke("ch", "2", "--scale", "10mV", "--offset=-400uV", "--bw", "20M")
        self.invoke("trigger", "--source", "2", "--level=-24mV", "--slope", "falling")
        for cmd in ("run", "stop", "single"):
            self.invoke(cmd)
        self.assertEqual(self.link.sent, [
            ":TIM:SCAL 0.05", ":TIM:OFFS -1.2e-05", ":CHAN2:BWL 20M",
            ":CHAN2:SCAL 0.01", ":CHAN2:OFFS -0.0004", ":TRIG:EDGE:SOUR CHAN2",
            ":TRIG:EDGE:SLOP NEG", ":TRIG:EDGE:LEV -0.024", ":RUN", ":STOP", ":SING",
        ])

    def test_verify_restore_and_download_cleanup(self):
        self.link.values[":DISP:GBR"] = "100"
        original = self.link.values.copy()
        self.assertEqual(self.invoke("verify")["grid_percent"], [100, 99, 100])
        with self.assertRaisesRegex(OSError, "simulated transfer"):
            self.scope.waveform("CHAN2")
        self.assertEqual(self.link.values, original)

    def test_voltage_time_conversion_and_non_overwrite(self):
        raw, dx = rigol.decode_waveform("0,0,2,1,0.001,-0.584,0,0.024,-20,127", bytes([107, 109]))
        self.assertEqual(dx, 0.001)
        self.assertEqual(raw.splitlines()[1:], [b"-0.584,0,107", b"-0.583,0.048,109"])
        with tempfile.TemporaryDirectory() as folder:
            dest = Path(folder) / "a.csv"
            rigol.save(dest, raw)
            with self.assertRaises(FileExistsError):
                rigol.save(dest, b"different")
            self.assertEqual(dest.read_bytes(), raw)

    def test_reject_bad_settings_before_writing(self):
        for args in (("ch", "5"), ("timebase", "0ms"), ("ch", "2", "--scale", "2ms")):
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                self.invoke(*args)
        with self.assertRaises(ValueError):
            self.invoke("ch", "2", "--scale", "1mV", "--coupling", "AC")
        self.assertEqual(self.link.sent, [])


if __name__ == "__main__":
    unittest.main()
