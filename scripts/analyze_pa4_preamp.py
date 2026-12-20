#!/usr/bin/env python3
"""Offline audit and cycle statistics for H2 100 Hz / 5 Hz PA4 runs."""
import argparse
from binascii import crc_hqx
import csv
from hashlib import sha256
from pathlib import Path
from statistics import mean, stdev
import struct
from adc_noise_setup import BOARDS

FIELDS = 'ts_ms dac_x dac_y dac_z dac_bias adc_raw adc_flags motor_pos sys_state wave_ch wave_mode'.split()


def require(condition, detail):
    if not condition:
        raise ValueError(detail)


def read(file):
    with file.open(newline='', encoding='utf-8-sig') as handle:
        return list(csv.DictReader(handle))


def write(file, rows):
    with file.open('w', newline='', encoding='utf-8') as handle:
        w = csv.DictWriter(handle, fieldnames=list(rows[0]))
        w.writeheader()
        w.writerows(rows)


def unpack(blocks, direction):
    data = b''.join(bytes.fromhex(r['bytes_hex']) for r in blocks if r['direction'] == direction)
    i = 0
    while i < len(data):
        require(data[i:i+2] == b'\xaa\x55' and i + 7 <= len(data), f'{direction} header at {i}')
        n = data[i+2] + 5
        pkt = data[i:i+n]
        require(7 <= n <= 245 and len(pkt) == n and crc_hqx(pkt[2:-2], 65535) ==
                int.from_bytes(pkt[-2:], 'little'), f'{direction} length or CRC at {i}')
        yield pkt[3], pkt[4], pkt[5:-2]
        i += n


def audit(folder):
    sums = {p: h for h, p in (line.split() for line in (folder/'SHA256SUMS').read_text(encoding='utf-8').splitlines())}
    for name in ('usb_raw.csv', 'adc.csv', 'events.csv'):
        require(sha256((folder/name).read_bytes()).hexdigest() == sums[name], name)
    blocks = read(folder/'usb_raw.csv')
    tx, rx = (list(unpack(blocks, d)) for d in ('TX', 'RX'))
    a = read(folder/'adc.csv')
    require(a and tx and rx, 'empty recording')
    require(a[0]['board'].lower() in BOARDS, 'unknown board')
    board = BOARDS[a[0]['board'].lower()]
    group = a[0]['group']
    require(group in tuple(board.groups), 'board and range mismatch')
    index = board.groups.index(group)
    flag, scale = board.flags[index], board.scales[index]
    count = int(a[0]['cycles'])
    code = int(a[0]['pa4_peak_code'])
    mv = int(a[0]['pa4_peak_mv_requested'])
    require(1 <= count <= 300 and 1 <= mv <= 3300 and code == round(mv*4095/3300), 'PA4 parameters')
    require(tx[0][0] == 1 and rx[0][:2] == (0x81, tx[0][1]) and
            len(rx[0][2]) == 7 and rx[0][2][:3] == bytes((1,1,board.pinout)), 'board handshake')
    tests = [struct.unpack('<BBBHHHBB', b) for k, _, b in rx if k == 0x83]
    require(len(tests) == 1 and board.valid_test(tests[0]), 'ADC self-test')
    on, off = (5, b'\x01\x64\x00'), (5, b'\x00\x64\x00')
    select = [(7, bytes([index]))] if not board.mode and any(k==7 for k,_,_ in tx) else []
    expected = [(1, b''), (4, b'\x01'), on, off, *select, on, off,
                (0x14, struct.pack('<4sHH', b'PA4S', code, count)), on, off]
    require([(k,b) for k,_,b in tx] == expected, 'unexpected commands or board/range change')
    require([(q, b) for k, q, b in rx if k == 0x80] ==
            [(q, bytes([k, 0])) for k, q, b in tx[1:]], 'command ACKs')
    require(all(k in (0x80,0x82,0x83) for k,_,_ in rx[1:]), 'unexpected USB event')
    events = [q for k, q, _ in rx if k in (0x82, 0x83)]
    require(all((b-a) % 256 == 1 for a, b in zip(events, events[1:])), 'event sequence')
    frames = [(q, struct.unpack('<IHHHHHBiBBB', b)) for k, q, b in rx if k == 0x82]
    # The ADC-only preflight precedes any requested range change.
    require(frames and (frames[0][1][0], frames[0][0]) !=
            (int(a[0]['ts_ms']), int(a[0]['event_seq'])), 'missing preflight')
    initial = frames[0][1]
    require(initial[6] in board.flags and (select or initial[6]==flag), 'preflight flags')
    # Stream stops may leave extra idle samples in the USB queue before each ACK.
    i = 0
    for seq, fields in frames:
        if i == len(a) or (fields[0],seq) != (int(a[i]['ts_ms']),int(a[i]['event_seq'])):
            require((i==0 or i==len(a) or a[i-1]['action']=='baseline' and a[i]['action']=='pa4_sawtooth')
                    and fields[1:5]==(32768,)*4 and 0 < fields[5] < 65535
                    and fields[6]==(initial[6] if i==0 else flag)
                    and fields[7]==initial[7] and fields[8]==fields[10]==0, 'unexpected queued telemetry')
            continue
        r = a[i]
        require(seq == int(r['event_seq']) and fields == tuple(int(r[k]) for k in FIELDS),
                f'USB/CSV mismatch index {i}')
        raw = fields[5]
        active = r['action'] == 'pa4_sawtooth'
        require(fields[1:5] == (32768,)*4 and fields[7] == frames[0][1][7] and
                (fields[8:] == (2,4,1) if active else fields[8] == fields[10] == 0),
                f'controller status index {i}')
        identity = (1, 1, board.pinout)
        if board.mode or 'pinout' in r:  # Original H2 recordings had only the PONG.
            require(tuple(int(r[k]) for k in ('fw_major','fw_minor','pinout')) == identity, 'CSV pinout')
        require(r['board']==board.name and fields[6] == flag and r['group'] == group and float(r['range_v']) == scale
                and 0 < raw < 65535 and r['record_status'] == 'ok' and r['adc_valid'] == '1'
                and abs(float(r['adc_volts']) - (raw-32768)*scale/32768) < 1e-9,
                f'ADC range, status or voltage index {i}')
        require(int(r['requested_hz']) == 100 and int(r['pa4_hz']) == 5 and int(r['cycles']) == count
                and int(r['pa4_peak_mv_requested']) == mv and int(r['pa4_peak_code']) == code
                and r['input_network'] == a[0]['input_network'], f'experiment metadata index {i}')
        if i and (r['action'] == a[i-1]['action'] or r['action']=='after_stop'):
            require((fields[0] - int(a[i-1]['ts_ms'])) % 2**32 == 10, f'sample spacing index {i}')
        i += 1
    require(i == len(a) and len(frames)>i, 'ADC frame count or missing preflight')
    pre, drive, post = ([r for r in a if r['action'] == act]
                        for act in ('baseline','pa4_sawtooth','after_stop'))
    require(pre + drive + post == a and len(pre)==len(post)==101 and len(drive) == 20 * count, 'phase sizes')
    volts = [float(r['adc_volts']) for r in drive]
    cycles = []
    for i in range(0, len(drive), 20):
        y = volts[i:i+20]
        # Use 10..190 ms, omitting the first point near the flyback.
        slope = sum((j-10)*y[j] for j in range(1,20)) / (0.01*sum(j*j for j in range(-9,10)))
        cycles.append(dict(board=board.name, group=group, cycle=i//20+1, ts_ms=drive[i]['ts_ms'], host_time=drive[i]['host_time'],
                           min_V=min(y), max_V=max(y), sampled_Vpp=max(y)-min(y),
                           slope_V_s=slope, descending=int(all(b<a for a,b in zip(y,y[1:])))))
    jumps = [i for i in range(1,len(volts)) if volts[i]-volts[i-1] > (max(volts)-min(volts))/2]
    pp = [c['sampled_Vpp'] for c in cycles]
    summary = dict(board=board.name, pinout=board.pinout, group=group, range_V=scale, flags=hex(flag),
                   tx_crc_ok=len(tx), rx_crc_ok=len(rx),
                   adc_rows_matched=len(a), pre=len(pre), drive=len(drive), post=len(post),
                   raw_min=min(int(r['adc_raw']) for r in drive), raw_max=max(int(r['adc_raw']) for r in drive),
                   min_V=min(volts), max_V=max(volts), cycles=count,
                   descending_cycles=sum(r['descending'] for r in cycles), jumps=len(jumps),
                   jump_frequency_Hz=(len(jumps)-1)*100/(jumps[-1]-jumps[0]) if len(jumps)>1 else '',
                   mean_sampled_Vpp=mean(pp), sd_sampled_Vpp=stdev(pp) if count>1 else '',
                   mean_slope_V_s=mean(c['slope_V_s'] for c in cycles))
    out = folder/'analysis'
    out.mkdir(exist_ok=True)
    write(out/'cycles.csv', cycles)
    write(out/'summary.csv', [summary])
    print(folder.name, summary)
    return summary


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('folders', type=Path, nargs='+')
    for directory in parser.parse_args().folders:
        audit(directory)
