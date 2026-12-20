#!/usr/bin/env python3
"""USB CDC measurement of X/Y/Z/Bias into the grounded ADC. No scope control."""
import argparse
import csv
from datetime import datetime
from hashlib import sha256
from pathlib import Path
import time

from record_adc_noise import ROOT, Session, now, proto
from analyze_h2_crosstalk import CHANNELS, PHASES, FS, SEGMENT, DAC_UV, PERIOD, SINE, TONE, PROFILES, analyze
from crosstalk_capture import HEADER, ITEM, FIELDS, checksum, unpack_capture


def digest(path):
    return sha256(path.read_bytes()).hexdigest()


def decode(path, ch, board='self'):
    cfg = PROFILES[board]
    h, payload, header_ok = unpack_capture(path.read_bytes(), ch, cfg)
    hz = h['core_hz']
    valid = header_ok
    delays = []
    with path.with_suffix('.csv').open('x', newline='') as dest:
        out = csv.writer(dest)
        out.writerow(('index phase channel input_connection range_v core_hz dac_ticks adc_ticks '
                      'adc_rel_s dac_code dac_command_v adc_frame_hex adc_raw adc_uV '
                      'dac_x dac_y dac_z dac_bias record_status').split())
        for i,(dac,adc,frame,code,index) in enumerate(ITEM.iter_unpack(payload)):
            raw = frame >> 16
            phase = i // SEGMENT
            sign = (0,1,-1,0)[phase]
            ref = 32768 + sign * SINE[i % PERIOD]
            ok = (index == i and code == ref and frame == cfg.frame(raw) and cfg.grounded(raw)
                  and cfg.timing_ok(i, hz, dac, adc))
            valid = valid and ok
            delays.append((adc-dac)*1e6/hz)
            codes = [32768]*4
            codes[ch] = code
            out.writerow([index,PHASES[phase],CHANNELS[ch],cfg.setup.connection,cfg.scale,hz,dac,adc,
                          f'{adc/hz:.10f}',code,f'{(code-32768)*DAC_UV*1e-6:.10f}',
                          f'{frame:08x}',raw,(raw-32768)*cfg.lsb_uv,*codes,
                          'ok' if ok and header_ok else 'invalid'])
    h.update(file=path.name, valid=valid, min_delay_us=min(delays,default=None),
             max_delay_us=max(delays,default=None))
    print(path.name, h, flush=True)
    return h


class CrosstalkSession(Session):
    @property
    def profile(self):
        return PROFILES[self.board.name.lower()]

    def send_test(self, ch):
        if not 0 <= ch < len(CHANNELS):
            raise ValueError('Invalid DAC')
        arg = self.profile.request + bytes([ch])
        seq = self.client.seq
        self.trace.writerow((now(), time.monotonic_ns(), self.phase, 'TX',
                             proto.encode(0x13, seq, arg).hex()))
        return self.client.send(0x13, arg)

    def verify_idle(self, scale):
        self.stream(True)
        try:
            packet = self.receive(0x82)[3]
            _, raw, flags, state = self.check_status(packet, scale)
            data = proto.TELEMETRY.unpack(packet)
            if data[1:5] != (32768,)*4 or data[7] != self.pos or data[10] or state:
                raise RuntimeError('Device not idle or DACs not centered')
            if abs(raw - 32768)*scale/32768 > 0.1:
                raise RuntimeError('ADC more than 100 mV from ground')
            self.log(f'Idle, DACs centered, motor_pos={self.pos}, raw={raw}, flags={flags:#04x}')
        finally:
            self.stream(False)

    def read_capture(self, seq, path):
        ack = self.receive(0x80,seq)[3]
        if ack not in (b'\x13\x00', b'\x13\x04'):
            raise RuntimeError(f'Capture refused, ACK={ack.hex()}')
        self.log(f'capture ACK={ack.hex()}, seq={seq}')
        size, offset = None, 0
        with path.open('xb') as dest:
            while size is None or offset < size:
                packet = self.receive(0x86,seq)[3]
                if not 4 < len(packet) <= 228 or int.from_bytes(packet[:4],'little') != offset:
                    raise ValueError(f'Missing or out-of-order data at byte {offset}')
                block = packet[4:]
                dest.write(block)
                if size is None:
                    header = dict(zip(FIELDS,HEADER.unpack_from(block)))
                    if header['count'] > 4*SEGMENT:
                        raise ValueError('Invalid sample count')
                    size = HEADER.size + header['count']*ITEM.size
                if len(block) != min(224, size-offset):
                    raise ValueError(f'Incorrect chunk size at {offset}')
                offset += len(block)
        return ack[1]

    def measure(self):
        cfg = self.profile
        original = self.start()
        self.phase = 'select_E'
        try:
            self.command(7,bytes([cfg.range_code]))
            self.verify_idle(cfg.scale)
            with (self.folder/'headers.csv').open('x',newline='',buffering=1) as f:
                for ch,name in enumerate(CHANNELS):
                    self.phase = f'{ch+1:02d}_{name}'
                    self.log(f'Begin {name} only, {TONE} Hz, 1 Vpp, zero DC')
                    path = self.folder/f'{self.phase}.raw'
                    err = self.read_capture(self.send_test(ch),path)
                    row = decode(path,ch,cfg.board)
                    if not ch:
                        out = csv.DictWriter(f,fieldnames=list(row))
                        out.writeheader()
                    out.writerow(row)
                    if err or not row['valid']:
                        raise ValueError(f'Invalid record {name}, remaining drives cancelled')
                    self.verify_idle(cfg.scale)
                    self.log(f'Verified {name}, samples={row["count"]}')
        finally:
            self.phase = 'restore'
            self.command(7,bytes([original]))
            self.verify_idle(self.board.scales[original])


def run(port, board='self'):
    cfg = PROFILES[board]
    if not port.is_char_device() or not port.name.startswith('cu.usbmodem'):
        raise ValueError('H7 USB serial required')
    base = ROOT/'captures/adc_crosstalk'
    stamp = datetime.now().strftime('%Y%m%d_%H%M%S')
    folder = base/f'{stamp}_{cfg.setup.tag}_X-Y-Z-Bias_{TONE}Hz_1Vpp_{cfg.group}'
    target = f'stm32h7_{board}_controller'
    build = ROOT/'src'/target/'build'/f'{target}.bin'
    folder.mkdir(parents=True)
    print(folder,flush=True)
    with (folder/'setup.csv').open('x',newline='') as f:
        csv.writer(f).writerows([
            ('key','value'),('created',now()),('port',str(port)),('board',board),
            ('input',cfg.setup.connection),
            ('loads','operator_confirmed_isolated'),('oscilloscope','unused'),
            ('case_ground','not_reported'),('DAC_order','X,Y,Z,Bias'),('tone_hz',TONE),
            ('DAC_command_Vpp_nominal',1),('offset_V',0),('ADC_range_V',cfg.scale),
            ('rate_hz',FS),('samples_per_phase',SEGMENT),('phase_order',','.join(PHASES)),
            ('local_build_reference_sha256',digest(build) if build.is_file() else 'unknown')])
    try:
        with (folder/'usb_raw.csv').open('x',newline='',buffering=1) as trace, \
             (folder/'events.csv').open('x',newline='',buffering=1) as events:
            tx, log = csv.writer(trace), csv.writer(events)
            tx.writerow(('host_time','host_monotonic_ns','action','direction','bytes_hex'))
            log.writerow(('host_time','action','detail'))
            session = CrosstalkSession(str(port),folder,tx,log,setup=cfg.setup,board=board)
            try:
                session.measure()
                session.log('complete')
            except BaseException as exc:
                session.log(f'ABORTED {exc!r}')
                raise
            finally:
                try:
                    if session.streaming:
                        session.stream(False)
                finally:
                    session.client.close()
        analyze(folder, board)
    finally:
        with (folder/'SHA256SUMS').open('x') as f:
            for path in sorted(folder.iterdir()):
                if path.is_file() and path.name != 'SHA256SUMS':
                    print(digest(path),path.name,sep='  ',file=f)
    print(f'Verified four captures and {board} return to idle',flush=True)


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__,allow_abbrev=False)
    p.add_argument('port',type=Path)
    p.add_argument('--board',choices=PROFILES,default='self')
    p.add_argument('--isolated-outputs',action='store_true',required=True,
                   help='Operator confirmed motor, piezo, HV, tip and sample are isolated')
    p.add_argument('--preamp-agnd',action='store_true',required=True,
                   help='Operator confirmed PREAMP+ shorted to AGND')
    p.add_argument('--run-1vpp',action='store_true',required=True,
                   help='Request finite 160 Hz, 1 Vpp measurements on X, Y, Z and Bias')
    args = p.parse_args()
    run(args.port, args.board)
