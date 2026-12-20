#!/usr/bin/env python3
"""Record H2 ADS8685 noise. ADC commands only."""
import argparse
import csv
from datetime import datetime
import fcntl
import os
from pathlib import Path
import select
from statistics import pstdev
import struct
import sys
import termios
import time
from adc_noise_setup import BOARDS, SETUPS_BY_BOARD

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'src/stm32h7_self_controller/tests'))
from h2_loopback import STMClient, proto

HZ = 50
SETTLE_MS, WINDOW_MS = 2000, 60000
# First four rows balance both position and predecessor within rounds.
ORDER = ('BCED', 'CDBE', 'DECB', 'EBDC', 'BCDE')
GROUPS = BOARDS['self'].groups
HEADER = ('host_time,host_monotonic_ns,ts_ms,rel_sec,event_seq,board,group,range_v,'
          'adc_raw,adc_flags,adc_valid,adc_volts,current_nA,dac_x,dac_y,dac_z,dac_bias,'
          'motor_pos,sys_state,wave_ch,wave_mode,run,fw_major,fw_minor,pinout,requested_hz,'
          'record_status,action,input_connection,requested_group,dt_ms,scope_power').split(',')


def now():
    return datetime.now().astimezone().isoformat(timespec='microseconds')


class Session:
    def __init__(self, port, folder, trace, events, setup=None, board='self'):
        self.board = BOARDS[board]
        self.setup = setup or SETUPS_BY_BOARD[board]['direct']
        self.folder = folder
        self.trace = trace
        self.events = events
        self.phase = 'connect'
        self.client = STMClient(port, self.board.mode)
        self.fd = self.client.fd
        self.streaming = False
        self.last_seq = None
        self.pos = None

    def log(self, msg):
        print(now(), self.phase, msg, flush=True)
        self.events.writerow((now(), self.phase, msg))

    def send(self, cmd, arg=b''):
        if not (cmd == 1 and not arg or cmd == 4 and arg == b'\x01'
                or cmd == 5 and arg in (b'\x01\x32\x00', b'\x00\x32\x00')
                or cmd == 7 and self.board.mode == 0 and arg in (b'\x00', b'\x01', b'\x02', b'\x03')):
            raise ValueError('outside ADC command set')
        seq = self.client.seq
        packet = proto.encode(cmd, seq, arg)
        self.trace.writerow((now(), time.monotonic_ns(), self.phase, 'TX', packet.hex()))
        return self.client.send(cmd, arg)

    def receive(self, typ, seq=None):
        end = time.monotonic() + 2
        while not self.client.pending:
            if not select.select([self.fd], [], [], max(0, end - time.monotonic()))[0]:
                raise TimeoutError(f'waiting for 0x{typ:02x}')
            block = os.read(self.fd, 4096)
            host, ns = now(), time.monotonic_ns()
            if not block:
                raise OSError('USB disconnected')
            self.trace.writerow((host, ns, self.phase, 'RX', block.hex()))
            self.client.pending.extend((host, ns, *frame) for frame in self.client.dec.feed(block))
        host, ns, kind, received, payload = self.client.pending.popleft()
        if kind != typ or (seq is not None and received != seq):
            raise ValueError(f'unexpected frame type={kind:#x} seq={received}')
        if kind in (0x82, 0x83):
            if self.last_seq is not None and received != (self.last_seq + 1) % 256:
                raise ValueError(f'event sequence {self.last_seq} -> {received}')
            self.last_seq = received
        return host, ns, received, payload

    def command(self, cmd, data):
        seq = self.send(cmd, data)
        reply = self.receive(0x80, seq)[3]
        if reply != bytes((cmd, 0)):
            raise ValueError(f'command {cmd:#x} ACK={reply.hex()}')
        self.events.writerow((now(), self.phase, f'ACK seq={seq} cmd={cmd:#04x} data={data.hex()}'))

    def stream(self, enabled):
        if enabled:
            self.streaming = True
            self.command(5, struct.pack('<BH', 1, HZ))
        else:
            seq = self.send(5, struct.pack('<BH', 0, HZ))
            # Log and drain any already queued telemetry before the stop ACK.
            end = time.monotonic() + 2
            while time.monotonic() < end:
                if not self.client.pending:
                    if not select.select([self.fd], [], [], 0.2)[0]:
                        continue
                    block = os.read(self.fd, 4096)
                    if not block:
                        raise OSError('USB disconnected')
                    host, ns = now(), time.monotonic_ns()
                    self.trace.writerow((host, ns, self.phase, 'RX', block.hex()))
                    self.client.pending.extend((host, ns, *frame) for frame in self.client.dec.feed(block))
                kind = self.client.pending[0][2] if self.client.pending else None
                if kind == 0x82:
                    self.receive(0x82)
                elif kind is not None:
                    if self.receive(0x80, seq)[3] != b'\x05\x00':
                        raise ValueError('disable stream failed')
                    self.streaming = False
                    return
            raise TimeoutError('disable stream timeout')

    def check_status(self, packet, expected=None):
        if not self.setup.floating:
            sample = proto.checked_sample(packet, self.board.mode, expected)
            if sample[2] not in self.board.flags:
                raise ValueError(f'Unexpected {self.board.name} flags={sample[2]:#04x}')
            return sample
        # In the open-input experiment endpoint codes are diagnostic observations.
        # Range, ADC, power and state checks still apply.
        ts, _, _, _, _, raw, flags, _, state, _, _ = proto.TELEMETRY.unpack(packet)
        if (flags & 0xE7) != 1 or state != 0 or (expected is not None and proto.adc_scale(flags) != expected):
            raise ValueError(f'ADC status invalid ts={ts} raw={raw} flags={flags:#04x} state={state}')
        return ts, raw, flags, state

    def start(self):
        fcntl.ioctl(self.fd, termios.TIOCEXCL)
        pong = struct.unpack('<BBBI', self.receive(0x81, self.send(1))[3])
        self.log(f'PONG fw={pong[:2]} pinout={pong[2]} uptime_ms={pong[3]}')
        if pong[:3] != (1, 1, self.board.pinout):
            raise ValueError(f'expected {self.board.name} pinout {self.board.pinout} and protocol 1.1')
        self.phase = 'ADC_only_selftest'
        self.command(4, b'\x01')
        test = struct.unpack('<BBBHHHBB', self.receive(0x83)[3])
        signal = 'RVS'
        self.log(f'pass={test[0]:#04x} {signal}={test[1:3]} ID={test[3]:#06x} alarm={test[4]:#06x} raw={test[5]} DAC,motor={test[6:]}')
        if not self.board.valid_test(test, self.setup.floating):
            raise ValueError('ADC self-test failed')
        self.stream(True)
        _, _, _, packet = self.receive(0x82)
        ts, raw, flags, state = self.check_status(packet)
        fields = proto.TELEMETRY.unpack(packet)
        self.log(f'preflight ts={ts} ADC={raw} flags={flags:#04x} state={state} DAC={fields[1:5]} motor_pos={fields[7]}')
        if state or fields[10] or fields[1:5] != (32768,) * 4:
            raise ValueError('expected idle, wave off and mid-code DACs')
        self.pos = fields[7]
        self.stream(False)
        return self.board.flags.index(flags)

    def record(self, run, group, slot):
        target = self.board.groups.index(group)
        scale = self.board.scales[target]
        expected = self.board.flags[target]
        prefix = f'{slot:02d}_{self.setup.tag}_noise_R{run:02d}_{group}_pm{scale:g}V'
        self.phase = prefix + '_switch'
        self.command(7, bytes([target]))
        self.log('range ACK')
        self.stream(True)
        partial = self.folder / (prefix + '_partial.csv')
        first = start = prev = None
        samples = []
        endpoints = 0
        with partial.open('x', newline='', buffering=1) as f:
            out = csv.writer(f)
            out.writerow(HEADER)
            while True:
                host, ns, seq, payload = self.receive(0x82)
                ts, x, y, z, bias, raw, flags, pos, state, ch, wave = proto.TELEMETRY.unpack(payload)
                if first is None:
                    first = ts
                dt = (ts - prev) % 2**32 if prev is not None else None
                prev = ts
                if start is None and (ts - first) % 2**32 >= SETTLE_MS:
                    start = ts
                rel = ((ts - start) % 2**32 if start is not None else (ts - first) % 2**32 - SETTLE_MS)
                action = 'settling' if start is None else 'boundary' if rel >= WINDOW_MS else 'recording'
                self.phase = prefix + '_' + action
                endpoint = raw in (0, 65535)
                valid = flags == expected and not endpoint
                diagnostic = self.setup.floating and endpoint and flags == expected
                ok = (valid or diagnostic) and state == wave == 0 and pos == self.pos and (x,y,z,bias) == (32768,)*4
                ok = ok and (dt is None or 0 < dt <= 30)
                endpoints += int(endpoint)
                status = 'invalid' if not ok else 'endpoint' if diagnostic else 'ok'
                volts = (raw - 32768) * scale / 32768
                out.writerow((host, ns, ts, f'{rel/1000:.3f}', seq, self.board.name, group if valid else '',
                              scale if valid else '', raw, flags, int(valid), f'{volts:.10f}' if valid else '',
                              f'{-10*volts:.10f}' if valid and not self.setup.floating else '', x, y, z, bias, pos, state, ch, wave,
                              run, 1, 1, self.board.pinout, HZ, status, action, self.setup.connection, group,
                              dt if dt is not None else '', self.setup.scope_power))
                if not ok:
                    raise ValueError(f'bad data ts={ts} dt={dt} adc={raw} flags={flags:#04x} state={state} pos={pos} wave={wave}')
                if action == 'recording':
                    samples.append(raw)
                elif action == 'boundary':
                    break
            f.flush()
            os.fsync(f.fileno())
        self.stream(False)
        if abs(len(samples)-HZ*60) > 1:
            raise ValueError(f'unexpected sample count {len(samples)}')
        partial.rename(self.folder / (prefix + ('_60s_idle_rail.csv' if endpoints else '_60s_idle_ok.csv')))
        self.log(f'complete samples={len(samples)} raw={min(samples)}..{max(samples)} endpoints={endpoints} rms_uV={pstdev(samples)*scale/32768*1e6:.3f}')

    def run(self, plan):
        original = self.start()
        self.log(f'initial_group={self.board.groups[original]} order={plan}')
        for slot, (run, group) in enumerate(plan, 1):
            self.record(run, group, slot)
        self.phase = 'restore_initial_range'
        self.command(7, bytes([original]))
        self.stream(True)
        packet = self.receive(0x82)[3]
        ts, raw, flags, state = self.check_status(packet, self.board.scales[original])
        fields = proto.TELEMETRY.unpack(packet)
        if state or fields[10] or fields[7]!=self.pos or fields[1:5] != (32768,)*4:
            raise ValueError('controller changed during capture')
        self.stream(False)
        self.log(f'verified {self.board.groups[original]} ts={ts} raw={raw} flags={flags:#04x} state={state}')


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('port')
    parser.add_argument('--board', choices=BOARDS, default='self',
                        help='self = H2 ADS8685')
    parser.add_argument('--scope-power', choices=('unknown','on','off'), default='unknown',
                        help='Operator-reported oscilloscope power. Does not control the instrument.')
    parser.add_argument('--setup', default='direct',
                        help='H2: direct, shield-box, shield-preamp, open-case-ground, ground-case-ground.')
    options = parser.add_mutually_exclusive_group()
    options.add_argument('--rounds', type=int, choices=range(1, len(ORDER)+1), default=2,
                         help='Each round uses B through E on H2. Default: two rounds.')
    options.add_argument('--plan', nargs='+', help='Optional explicit trial IDs, e.g. 3E 4D')
    args = parser.parse_args()
    board = BOARDS[args.board]
    setups = SETUPS_BY_BOARD[args.board]
    if args.setup not in setups:
        parser.error(f'{args.board} setups: {", ".join(setups)}')
    order = ORDER[:args.rounds]
    plan = [(r, g) for r, groups in enumerate(order, 1) for g in groups]
    if args.plan:
        if (any(len(s) != 2 or s[0] not in '12345' or s[1] not in board.groups for s in args.plan)
                or len(set(args.plan)) != len(args.plan)):
            parser.error(f'expected unique round + group IDs for {board.groups}')
        plan = [(int(s[0]), s[1]) for s in args.plan]
    setup = setups[args.setup].with_scope(args.scope_power)
    label = 'range_sweep'
    folder = ROOT/'captures/adc_noise'/datetime.now().strftime(f'%Y%m%d_%H%M%S_{setup.tag}_{label}')
    folder.mkdir(parents=True)
    print(folder, flush=True)
    with (folder/'usb_raw.csv').open('x', newline='', buffering=1) as file, (folder/'events.csv').open('x', newline='', buffering=1) as log:
        trace, events = csv.writer(file), csv.writer(log)
        trace.writerow(('host_time','host_monotonic_ns','action','direction','bytes_hex'))
        events.writerow(('host_time','action','detail'))
        events.writerow((now(),'connect',args.port))
        events.writerow((now(),'input_connection',setup.connection))
        events.writerow((now(),'scope_power',setup.scope_power))
        session = Session(args.port, folder, trace, events, setup, board=args.board)
        try:
            session.run(plan)
        except BaseException as exc:
            session.log(f'ABORTED {exc!r}')
            raise
        finally:
            try:
                if session.streaming:
                    session.stream(False)
            finally:
                session.client.close()
        session.log('finished')


if __name__ == '__main__':
    main()
