#!/usr/bin/env python3
"""Offline analysis of the H2 160 Hz DAC-to-grounded-ADC experiments.

All tone amplitudes are RMS. The phase reference is the start of each capture.
The command-relative ratio includes the whole acquisition path and any
code-dependent digital feedthrough. It does not measure a physical output
voltage or an individual amplifier's isolation. The off difference, nearby
Fourier bins and three paired windows are diagnostics, not detection limits.
"""
import argparse
import cmath
import csv
from math import degrees, log10, sin, sqrt, tau
from pathlib import Path
from statistics import mean, median, pstdev
from typing import NamedTuple

from adc_noise_setup import BOARDS, SETUPS_BY_BOARD

CHANNELS = ('X', 'Y', 'Z', 'Bias')
PHASES = ('off_before', 'positive', 'negative', 'off_after')
FS, TONE = 12000, 160
SEGMENT, SKIP, WINDOW = 4500, 900, 1200
OFFSETS = (-40, -30, -20, -10, 10, 20, 30, 40)
MID = 32768
DAC_UV = 10e6 / MID
PERIOD = FS // TONE
SINE = tuple(round(1638.4 * sin(tau * i / PERIOD)) for i in range(PERIOD))
FILES = {f'{i:02d}_{ch}.csv': ch for i, ch in enumerate(CHANNELS, 1)}


class CaptureProfile(NamedTuple):
    board: str
    group: str
    request: bytes
    magic: int
    version: int
    range_code: int
    delay_us: int

    @property
    def scale(self):
        device = BOARDS[self.board]
        return device.scales[device.groups.index(self.group)]

    @property
    def flags(self):
        device = BOARDS[self.board]
        return device.flags[device.groups.index(self.group)]

    @property
    def setup(self):
        return SETUPS_BY_BOARD[self.board]['direct']

    @property
    def lsb_uv(self):
        return self.scale * 1e6 / MID

    def grounded(self, raw):
        return abs(raw - MID) * self.lsb_uv <= 100000

    def frame(self, raw):
        return raw << 16 | 0x3000

    def timing_ok(self, i, hz, dac, adc):
        t = i * hz // FS
        us = hz // 1000000
        return 0 <= dac - t <= 2 * us and 0 <= adc - t - self.delay_us * us <= 2 * us


PROFILES = {
    'self': CaptureProfile('self', 'E', b'XT16', 0x58324831, 1, 3, 49),
}
ADC_UV = PROFILES['self'].lsb_uv  # Legacy H2 analysis imports.


def capture_profile(folder, board=None):
    """Original H2 setup files predate the board field. Never rescale by guesswork."""
    path = folder / 'setup.csv'
    if not path.is_file():
        return PROFILES[board or 'self']
    with path.open(newline='', encoding='utf-8-sig') as f:
        setup = {r['key']: r['value'] for r in csv.DictReader(f)}
    name = setup.get('board', 'self').lower()
    if name not in PROFILES or (board is not None and board != name):
        raise ValueError(f'{path}: board mismatch')
    cfg = PROFILES[name]
    if (setup.get('input') != cfg.setup.connection or float(setup['ADC_range_V']) != cfg.scale
            or int(setup['tone_hz']) != TONE or int(setup['rate_hz']) != FS
            or int(setup['samples_per_phase']) != SEGMENT
            or setup['phase_order'] != ','.join(PHASES) or setup['DAC_order'] != ','.join(CHANNELS)
            or float(setup['DAC_command_Vpp_nominal']) != 1 or float(setup['offset_V']) != 0):
        raise ValueError(f'{path}: inconsistent drive, ADC range or wiring')
    return cfg


def read_trace(path, channel=None, board='self'):
    """Reject incomplete traces, mixed ranges, missed periods and invalid codes."""
    cfg = PROFILES[board]
    channel = channel or FILES.get(path.name)
    if channel not in CHANNELS or FILES.get(path.name, channel) != channel:
        raise ValueError(f'{path.name}: missing or inconsistent channel')
    samples = []
    with path.open(newline='', encoding='utf-8-sig') as f:
        rows = csv.DictReader(f)
        for i, row in enumerate(rows):
            at = f'{path.name} sample {i}'
            phase = i // SEGMENT
            if (phase >= len(PHASES) or int(row['index']) != i
                    or row['phase'] != PHASES[phase]):
                raise ValueError(f'{at}: unexpected index or phase')
            if row.get('channel', channel) != channel or row.get('record_status', 'ok') != 'ok':
                raise ValueError(f'{at}: wrong channel or invalid record')
            if 'sequence' in row and int(row['sequence']) != CHANNELS.index(channel) + 1:
                raise ValueError(f'{at}: wrong channel sequence')
            clock = int(row['core_hz'])
            if not i:
                hz = clock
            if clock not in (520000000, 550000000) or clock != hz:
                raise ValueError(f'{at}: invalid or changing core clock')
            if (float(row.get('range_v', cfg.scale)) != cfg.scale
                    or row.get('input_connection', cfg.setup.connection) != cfg.setup.connection
                    or row.get('board', board).lower() != board):
                raise ValueError(f'{at}: expected {board} ±{cfg.scale} V and grounded inputs')
            adc, dac = int(row['adc_raw']), int(row['dac_code'])
            if not cfg.grounded(adc) or not (0 < dac < 65535):
                raise ValueError(f'{at}: invalid code or ADC beyond 100 mV')
            if 'adc_frame_hex' in row and int(row['adc_frame_hex'], 16) != cfg.frame(adc):
                raise ValueError(f'{at}: wrong ADC frame for {board}')
            if 'adc_uV' in row and float(row['adc_uV']) != (adc - MID) * cfg.lsb_uv:
                raise ValueError(f'{at}: inconsistent ADC conversion')
            ref = MID + (0, 1, -1, 0)[phase] * SINE[i % PERIOD]
            if dac != ref:
                raise ValueError(f'{at}: unexpected 160 Hz DAC command')
            for name in CHANNELS:
                key = 'dac_' + name.lower()
                if key in row and int(row[key]) != (dac if channel == name else MID):
                    raise ValueError(f'{at}: wrong {name} DAC command')
            a, d = int(row['adc_ticks']), int(row['dac_ticks'])
            if not cfg.timing_ok(i, hz, d, a):
                raise ValueError(f'{at}: invalid DAC or ADC timestamp')
            samples.append((a, d, adc, dac))
    if len(samples) != SEGMENT * len(PHASES):
        raise ValueError(f'{path.name}: incomplete capture ({len(samples)} rows)')
    return hz, samples


def phasor(values, times, frequency):
    """Mean-removed, rectangular, coherent-window Fourier projection in RMS units."""
    omega = -1j * tau * frequency
    return sqrt(2) / len(values) * sum(v * cmath.exp(omega * t) for v, t in zip(values, times))


def measure(samples, hz, lsb_uv=ADC_UV):
    a, d, adc, dac = zip(*samples)
    ta = [tick / hz for tick in a]
    td = [tick / hz for tick in d]
    center_a, center_d = mean(adc), mean(dac)
    y = [(code - center_a)*lsb_uv for code in adc]
    x = [(code - center_d)*DAC_UV for code in dac]
    tone = phasor(y, ta, TONE)
    drive = phasor(x, td, TONE)
    side = [phasor(y, ta, TONE + k) for k in OFFSETS]
    metrics = dict(mean_uV=(center_a - MID)*lsb_uv, ac_rms_uV=pstdev(y),
                   pp_uV=max(y) - min(y), adc_160Hz_re_uV=tone.real, adc_160Hz_im_uV=tone.imag,
                   adc_160Hz_uV=abs(tone), dac_160Hz_rms_uV=abs(drive),
                   neighbor_median_uV=median(map(abs, side)))
    return tone, drive, side, metrics


def analyze_channel(path, channel, board='self'):
    hz, samples = read_trace(path, channel, board)
    lsb_uv = PROFILES[board].lsb_uv
    meta = dict(channel=channel, source=path.name, core_hz=hz)
    summary = meta.copy()
    windows, segments, tones = [], [], []
    for i, phase in enumerate(PHASES):
        start = i * SEGMENT + SKIP
        kept = samples[start:(i+1)*SEGMENT]
        c, d, neighbors, metrics = measure(kept, hz, lsb_uv)
        segments.append((c, d, neighbors))
        summary[phase + '_ac_rms_uV'] = metrics['ac_rms_uV']
        summary[phase + '_160Hz_uV'] = abs(c)
        summary[phase + '_160Hz_re_uV'] = c.real
        summary[phase + '_160Hz_im_uV'] = c.imag
        window_tones = []
        for j in range(0, len(kept), WINDOW):
            w, _, _, wm = measure(kept[j:j+WINDOW], hz, lsb_uv)
            window_tones.append(w)
            windows.append(dict(**meta, phase=phase, window=j//WINDOW + 1,
                                first_index=start+j, n=WINDOW, **wm))
        tones.append(window_tones)

    before, pos, neg, after = segments
    response = (pos[0] - neg[0]) / 2
    drive = (pos[1] - neg[1]) / 2
    if abs(drive) < DAC_UV:
        raise ValueError(f'{path.name}: no measurable 160 Hz drive command')
    side = [abs(p - n)/2 for p, n in zip(pos[2], neg[2])]
    pairs = [(p - n)/2 for p, n in zip(tones[1], tones[2])]
    center = sum(pairs) / len(pairs)
    scatter = sqrt(sum(abs(x - center)**2 for x in pairs) / (len(pairs) - 1))
    ratio = response / drive
    summary.update(dac_160Hz_rms_uV=abs(drive), response_uV=abs(response),
                   response_re_uV=response.real, response_im_uV=response.imag,
                   common_uV=abs(pos[0] + neg[0])/2,
                   off_residual_uV=abs(before[0] - after[0])/2,
                   neighbor_median_uV=median(side), neighbor_max_uV=max(side),
                   pair_scatter_uV=scatter, pair_min_uV=min(map(abs, pairs)),
                   pair_max_uV=max(map(abs, pairs)),
                   relative_dB=20*log10(abs(ratio)) if ratio else '-inf',
                   phase_deg=degrees(cmath.phase(ratio)) if ratio else '')
    return summary, windows


def write_csv(path, rows):
    with path.open('w', newline='', encoding='utf-8') as f:
        writer = csv.DictWriter(f, fieldnames=list(rows[0]))
        writer.writeheader()
        writer.writerows(rows)


def analyze(folder, board=None):
    cfg = capture_profile(folder, board)
    summaries, windows = [], []
    for i, channel in enumerate(CHANNELS, 1):
        summary, blocks = analyze_channel(folder / f'{i:02d}_{channel}.csv', channel, cfg.board)
        summaries.append(summary)
        windows.extend(blocks)
    out = folder / 'analysis'
    out.mkdir(exist_ok=True)
    write_csv(out / 'windows.csv', windows)
    write_csv(out / 'summary.csv', summaries)
    for row in summaries:
        print('{channel}: differential {response_uV:.3f} µV RMS, '
              'off {off_residual_uV:.3f} µV, nearby median {neighbor_median_uV:.3f} µV, '
              'paired SD {pair_scatter_uV:.3f} µV, {dB:.2f} dB re DAC command'.format(
                  dB=float(row['relative_dB']), **row))
    print('Command-referenced estimates only. Physical output, coupling mechanism and '
          'detection limit are unverified.')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('folder', type=Path)
    parser.add_argument('--board', choices=PROFILES, help='Validate against setup.csv (default: auto)')
    args = parser.parse_args()
    analyze(args.folder, args.board)
