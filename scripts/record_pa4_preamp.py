#!/usr/bin/env python3
"""Record an H2 PA4 5 Hz sawtooth through the preamp input network.

Keep the ADC range unless --group is requested. PA4 voltage is a command, not a readback.
The 100 Hz stream reports ADC telemetry, not the exact time of each PA4 step.
"""
import argparse
import csv
from datetime import datetime
from hashlib import sha256
import os
from pathlib import Path
import re
import select
import struct
import time

from adc_noise_setup import BOARDS
from record_adc_noise import ROOT, Session, now, proto

HZ = 100
PA4 = 0x14
OFF = struct.pack('<4sHH', b'PA4S', 0, 0)
STREAM_ON, STREAM_OFF = (struct.pack('<BH', enabled, HZ) for enabled in (1, 0))
HEADER = ('host_time host_monotonic_ns ts_ms elapsed_s phase_s event_seq board group range_v '
          'adc_raw adc_flags adc_valid adc_volts dac_x dac_y dac_z dac_bias motor_pos sys_state '
          'wave_ch wave_mode requested_hz record_status action dt_ms pa4_peak_mv_requested '
          'pa4_peak_code pa4_hz cycles input_network fw_major fw_minor pinout').split()


class PA4Session(Session):
    def send(self, cmd, arg=b''):
        if cmd in (1, 4) or (cmd == 7 and self.phase == 'select_range'):
            return super().send(cmd, arg)
        if not (cmd == 5 and arg in (STREAM_OFF, STREAM_ON)
                or cmd == PA4 and arg in (OFF, self.drive)):
            raise ValueError('Unexpected PA4 experiment command')
        seq = self.client.seq
        stamp = now(), time.monotonic_ns(), self.phase, 'TX', proto.encode(cmd, seq, arg).hex()
        # A failed log write must not prevent a stop command reaching the port.
        if cmd == PA4 and arg == OFF:
            self.client.send(cmd, arg)
            self.trace.writerow(stamp)
            return seq
        self.trace.writerow(stamp)
        return self.client.send(cmd, arg)

    def next_frame(self, deadline):
        # Inspect the type before consuming. A stop ACK can follow queued telemetry
        # in the same read or after the ACK of an earlier timed-out command.
        while not self.client.pending:
            wait = deadline - time.monotonic()
            if wait <= 0 or not select.select([self.fd], [], [], wait)[0]:
                raise TimeoutError(f'{self.phase} USB timeout')
            data = os.read(self.fd, 4096)
            if not data:
                raise OSError('USB disconnected')
            host, ns = now(), time.monotonic_ns()
            self.trace.writerow((host, ns, self.phase, 'RX', data.hex()))
            self.client.pending.extend((host, ns, *f) for f in self.client.dec.feed(data))
        return self.client.pending.popleft()

    def stop_ack(self, cmd, data, abort=False):
        seq = self.send(cmd, data)
        deadline = time.monotonic() + 2
        drained = 0
        while time.monotonic() < deadline:
            host, ns, kind, received, packet = self.next_frame(deadline)
            if kind == 0x80 and received == seq and packet[:1] == bytes([cmd]):
                if packet != bytes((cmd, 0)):
                    raise ValueError(f'Stop rejected cmd={cmd:#04x} ACK={packet.hex()}')
                self.log(f'Stop ACK cmd={cmd:#04x} seq={seq} queued_frames={drained}')
                return
            drained += 1
            if abort:
                continue  # Preserve all pending bytes in usb_raw.csv even on failure.
            if kind != 0x82:
                raise ValueError(f'Unexpected frame {kind:#04x} seq={received}')
            self.client.pending.appendleft((host, ns, kind, received, packet))
            self.receive(0x82)  # Maintain the shared event counter through stream stops.
            fields = proto.TELEMETRY.unpack(packet)
            self.check_status(packet, getattr(self, 'scale', None))
            if fields[1:5] != (32768,)*4 or fields[7] != self.pos or fields[8] or fields[10]:
                raise ValueError('Unexpected activity while stopping telemetry')
        raise TimeoutError('Stop ACK not received')

    def stream(self, enabled):
        if enabled:
            self.streaming = True
            self.command(5, STREAM_ON)
        else:
            self.stop_ack(5, STREAM_OFF)
            self.streaming = False

    def capture(self, baseline):
        self.phase = 'baseline' if baseline else 'pa4_sawtooth'
        self.stream(True)
        duration = self.cycles * 200
        deadline = time.monotonic() + (3 if baseline else duration/1000 + 3)
        previous = phase_start = None
        count = 0
        while time.monotonic() < deadline:
            host, ns, kind, seq, packet = self.next_frame(min(deadline, time.monotonic() + .3))
            if kind != 0x82:
                raise ValueError(f'Unexpected frame {kind:#04x} while sampling')
            ts, x, y, z, bias, raw, flags, pos, state, ch, mode = proto.TELEMETRY.unpack(packet)
            if self.origin is None:
                self.origin = ts
            dt = (ts - previous) % 2**32 if previous is not None else None
            previous = ts
            if phase_start is None:
                phase_start = ts
            active = (state, ch, mode) == (2, 4, 1)
            idle = state == mode == 0
            elapsed = (ts - phase_start) % 2**32
            valid = flags == self.board.flags[self.group] and raw not in (0, 65535)
            ok = (valid and (x,y,z,bias) == (32768,)*4 and pos == self.pos
                  and seq == (self.last_seq + 1) % 256 and (dt is None or 5 <= dt <= 15))
            self.last_seq = seq
            if self.phase == 'pa4_sawtooth' and idle:
                ok = ok and abs(elapsed - duration) <= 30 and abs(count - self.cycles*20) <= 3
                self.phase, phase_start, elapsed = 'after_stop', ts, 0
            if self.phase == 'pa4_sawtooth':
                ok = ok and active and elapsed <= duration + 10
                count += 1
            else:
                ok = ok and idle
            volts = (raw - 32768) * self.scale / 32768
            self.out.writerow((host, ns, ts, f'{(ts-self.origin)%2**32/1000:.3f}', f'{elapsed/1000:.3f}',
                               seq, self.board.name, self.board.groups[self.group], self.scale, raw, flags, int(valid),
                               f'{volts:.10f}' if valid else '', x, y, z, bias, pos, state, ch, mode,
                               HZ, 'ok' if ok else 'invalid', self.phase, dt, self.mv, self.code, 5,
                               self.cycles, self.network, 1, 1, self.board.pinout))
            if not ok:
                raise ValueError(f'Invalid {self.phase} ts={ts} dt={dt} raw={raw} flags={flags:#04x} '
                                 f'state={state} wave={ch},{mode} active_samples={count}')
            if self.phase != 'pa4_sawtooth' and elapsed >= 1000:
                self.stream(False)
                self.log(f'Complete ts={ts} active_samples={count}')
                return
        raise TimeoutError(f'{self.phase} exceeded duration')

    def measure(self, out, mv, cycles, network, group=None):
        if group is not None and group not in tuple(self.board.groups):
            raise ValueError(f'Expected ADC group in {self.board.groups}')
        self.out, self.mv, self.cycles, self.network = out, mv, cycles, network
        self.origin = None
        self.code = round(mv * 4095 / 3300)
        self.drive = struct.pack('<4sHH', b'PA4S', self.code, cycles)
        may_be_active = False
        try:
            self.group = self.start()
            if group is not None and not self.board.mode:
                self.phase = 'select_range'
                target = self.board.groups.index(group)
                self.log(f'ADC {self.board.groups[self.group]} -> {group}, retain after capture')
                self.command(7, bytes([target]))
                self.group = target
                time.sleep(2)
            self.scale = self.board.scales[self.group]
            self.log(f'Checking {self.board.name} ADC group {self.board.groups[self.group]} ±{self.scale} V')
            self.capture(True)
            self.log(f'Baseline verified ADC flags={self.board.flags[self.group]:#04x} ±{self.scale} V')
            self.phase = 'start_pa4'
            self.log(f'5 Hz peak={mv} mV code={self.code} cycles={cycles}')
            may_be_active = True  # Failure to receive the ACK does not exclude output.
            self.command(PA4, self.drive)
            self.capture(False)
            may_be_active = False
        finally:
            try:
                if may_be_active:
                    self.phase = 'abort_pa4'
                    self.stop_ack(PA4, OFF, abort=True)
            finally:
                if self.streaming:
                    self.phase = 'abort_stream'
                    self.stop_ack(5, STREAM_OFF, abort=True)


def run(port, mv, cycles, network, group=None, board='self'):
    if not 1 <= mv <= 3300 or not 1 <= cycles <= 300 or not network.strip():
        raise ValueError('Expected 1..3300 mV, 1..300 cycles and a description of the input network')
    profile = BOARDS[board]
    if group is not None and group not in tuple(profile.groups):
        raise ValueError(f'Expected ADC group in {profile.groups} for {profile.name}')
    if not port.is_char_device() or not port.name.startswith('cu.usbmodem'):
        raise ValueError('Expected an H7 USB serial device')
    label = re.sub(r'[^\w.-]+', '-', network.strip())[:32]
    if group is not None:
        label = f'{label}_ADC_{group}_pm{profile.scales[profile.groups.index(group)]:g}V'
    stamp = datetime.now().strftime('%Y%m%d_%H%M%S')
    tag = 'H2'
    folder = ROOT/'captures/pa4_preamp'/f'{stamp}_{tag}_PA4_5Hz_{mv}mV_{cycles}cycles_PREAMP_{label}'
    folder.mkdir(parents=True)
    print(folder, flush=True)
    partial = folder/'adc_partial.csv'
    try:
        with (folder/'usb_raw.csv').open('x',newline='',buffering=1) as trace, \
             (folder/'events.csv').open('x',newline='',buffering=1) as log, \
             partial.open('x',newline='',buffering=1) as samples:
            tx, events, out = csv.writer(trace), csv.writer(log), csv.writer(samples)
            tx.writerow(('host_time','host_monotonic_ns','action','direction','bytes_hex'))
            events.writerow(('host_time','action','detail'))
            events.writerow((now(),'connect',str(port)))
            events.writerow((now(),'requested_board',profile.name))
            events.writerow((now(),'PA4_to_preamp_input_network',network))
            out.writerow(HEADER)
            session = PA4Session(str(port),folder,tx,events,board=board)
            try:
                session.measure(out,mv,cycles,network,group)
                session.log('Finished idle, stream off')
            except BaseException as exc:
                session.log(f'ABORTED {exc!r}')
                raise
            finally:
                session.client.close()
        partial.rename(folder/'adc.csv')
    finally:
        with (folder/'SHA256SUMS').open('x') as f:
            for path in sorted(folder.glob('*.csv')):
                print(sha256(path.read_bytes()).hexdigest(),path.name,sep='  ',file=f)


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__,allow_abbrev=False)
    p.add_argument('port',type=Path)
    p.add_argument('--board',choices=BOARDS,default='self',help='H2 self (default)')
    p.add_argument('--peak-mv',required=True,type=int,help='Nominal PA4 peak, 1 to 3300 mV')
    p.add_argument('--cycles',required=True,type=int,help='Number of 5 Hz cycles, 1 to 300')
    p.add_argument('--input-network',required=True,help='Operator description of PA4 to preamp input wiring')
    p.add_argument('--group',choices='BCDE',help='H2 selects B..E and retains range.')
    p.add_argument('--run-pa4',action='store_true',required=True,help='Explicitly enable the finite PA4 output')
    args = p.parse_args()
    run(args.port,args.peak_mv,args.cycles,args.input_network,args.group,args.board)
