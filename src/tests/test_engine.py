"""Compile the real H2 control engine with mock peripherals, then exercise USB commands."""
from pathlib import Path
import os
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
CORE = HERE.parent / 'stm32h7_self_controller' / 'Core'
SOURCES = ('stm_engine', 'proto_usb', 'drv_adc', 'drv_ads8685', 'drv_ad5761',
           'drv_stepper', 'crosstalk', 'pa4_saw')


class EngineTests(unittest.TestCase):
    def test_h2(self):
        sanitize = (['-fsanitize=address,undefined', '-fno-sanitize-recover=all']
                    if os.getenv('SANITIZE') == '1' else [])
        with tempfile.TemporaryDirectory() as tmp:
            exe = Path(tmp) / 'engine'
            subprocess.run([
                os.environ.get('CC', 'cc'), '-std=c11', '-O1', '-Wall', '-Wextra', '-Werror',
                *sanitize, '-DXTALK_TEST', '-DPA4_TEST', '-I', HERE / 'mock',
                '-I', CORE / 'Inc', '-I', CORE / 'Src',
                *(CORE / 'Src' / f'{name}.c' for name in SOURCES),
                HERE / 'engine_host.c', '-lm', '-o', exe,
            ], check=True, timeout=60)
            # A fresh process gives every case an independent firmware power-on.
            for case in ('ranges', 'faults', 'board', 'wave', 'limits', 'iv', 'approach',
                         'scan', 'cc', 'jog', 'crosstalk', 'pa4'):
                with self.subTest(case=case):
                    subprocess.run([exe, case], check=True, timeout=10, cwd=tmp)


if __name__ == '__main__':
    unittest.main()
