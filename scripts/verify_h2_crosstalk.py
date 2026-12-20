#!/usr/bin/env python3
"""Replay H2 USB traffic and verify the corresponding binary and CSV records."""
import argparse
import binascii
from collections import Counter
import csv
from math import sqrt
from pathlib import Path
from statistics import pstdev
import struct

from crosstalk_capture import HEADER, ITEM, unpack_capture
from analyze_h2_crosstalk import CHANNELS, PROFILES, SEGMENT, SKIP, capture_profile, read_trace
from adc_noise_setup import BOARDS


def check(ok, what):
    if not ok:
        raise ValueError(what)


def frames(data):
    pos = 0
    while pos < len(data):
        check(data[pos:pos+2] == b'\xaa\x55' and pos+7 <= len(data), f'Bad frame at {pos}')
        n = data[pos+2]
        end = pos + n + 5
        check(2 <= n <= 240 and end <= len(data), f'Bad length at {pos}')
        check(binascii.crc_hqx(data[pos+2:end-2],65535) == int.from_bytes(data[end-2:end],'little'),
              f'Bad CRC at {pos}')
        yield data[pos+3],data[pos+4],data[pos+5:end-2]
        pos = end


def verify(folder, board=None):
    cfg = capture_profile(folder, board)
    device = BOARDS[cfg.board]
    raw = {'TX':bytearray(), 'RX':bytearray()}
    with (folder/'usb_raw.csv').open(newline='', encoding='utf-8-sig') as f:
        for row in csv.DictReader(f):
            raw[row['direction']].extend(bytes.fromhex(row['bytes_hex']))
    tx = list(frames(raw['TX']))
    rx = list(frames(raw['RX']))
    print('CRC OK, TX',len(tx),'RX',len(rx))
    check([seq for _,seq,_ in tx] == list(range(1,len(tx)+1)),'TX sequence')
    tests = [(seq,p) for kind,seq,p in tx if kind == 0x13]
    check([p for seq,p in tests] == [cfg.request+bytes([ch]) for ch in range(4)],'Drive order')
    allowed = (1,4,5,0x13) if device.mode else (1,4,5,7,0x13)
    check(all(k in allowed for k,_,_ in tx),'Unexpected command')
    check([p for k,_,p in tx if k==1] == [b''] and [p for k,_,p in tx if k==4] == [b'\x01'],
          'Unexpected ping or self-test')
    check([(seq,p) for k,seq,p in rx if k == 0x80] ==
          [(seq,bytes((k,0))) for k,seq,p in tx if k != 1],'ACKs')
    check([(seq,p[:3],len(p)) for k,seq,p in rx if k == 0x81] ==
          [(1,bytes((1,1,device.pinout)),7)],f'Expected {device.name}')
    groups = {seq:bytearray() for seq,p in tests}
    chunks = Counter()
    telemetry = []
    event_index = None
    stream = None
    test_count = 0
    size = HEADER.size + 4*SEGMENT*ITEM.size
    for k,seq,p in rx:
        if k == 0x86:
            check(seq in groups and int.from_bytes(p[:4],'little') == len(groups[seq])
                  and len(p)-4 == min(224, size-len(groups[seq])) > 0,'Chunk offset or length')
            groups[seq].extend(p[4:])
            chunks[seq] += 1
        elif k in (0x82,0x83):
            # A previous session can leave the event counter at a nonzero value.
            check(event_index is None or seq == event_index,'Telemetry sequence')
            event_index = (seq+1)%256
            if k == 0x82:
                fields = struct.unpack('<IHHHHHBiBBB',p)
                check(stream is not None and fields[1:5] == (32768,)*4
                      and fields[8] == fields[10] == 0,'Not streaming, centered or idle')
                check(fields[6] in device.flags and 0 < fields[5] < 65535,'Invalid ADC flags or code')
                stream.append(fields)
            else:
                check(device.valid_test(struct.unpack('<BBBHHHBB',p)),'ADC selftest')
                test_count += 1
        elif k == 0x80 and p[0] == 5:
            enable = tx[seq-1][2]
            if enable == b'\x01\x32\x00':
                check(stream is None,'Duplicate stream start')
                stream = []
            else:
                check(enable == b'\x00\x32\x00' and stream,'Unexpected or empty stream')
                telemetry.append(stream)
                stream = None
        else:
            check(k in (0x80,0x81),'Unexpected event')
    check(test_count == 1 and stream is None and len(telemetry)==7,'Self-test / idle checks')
    check(len({r[7] for batch in telemetry for r in batch})==1, 'Motor position')
    initial = telemetry[0][0][6]
    for batch,flag in zip(telemetry,[initial]+[cfg.flags]*5+[initial]):
        check(all(r[6] == flag for r in batch),'Wrong ADC range or failed restoration')
    if not device.mode:
        check([p for k,_,p in tx if k==7] ==
              [bytes([cfg.range_code]),bytes([device.flags.index(initial)])], 'Range commands')
    rows=[]
    for ch,(seq,_) in enumerate(tests):
        base = folder/f'{ch+1:02d}_{CHANNELS[ch]}'
        data = base.with_suffix('.raw').read_bytes()
        check(data == groups[seq],f'USB and RAW differ for {base.name}')
        h, body, valid = unpack_capture(data,ch,cfg)
        check(valid,'Invalid capture header or start/end tests')
        hz, samples = read_trace(base.with_suffix('.csv'),CHANNELS[ch],cfg.board)
        check(hz == h['core_hz'] and len(samples)*ITEM.size == len(body),'Record size')
        for i,(dt,at,frame,code,idx) in enumerate(ITEM.iter_unpack(body)):
            check((at,dt,frame>>16,code) == samples[i] and idx == i and frame == cfg.frame(samples[i][2]),
                  f'RAW / CSV mismatch at {i}')
        adc = [s[2] for s in samples]
        delta = [(b[0]-a[0])*1e6/hz for a,b in zip(samples,samples[1:])]
        rms = [pstdev(adc[j*SEGMENT+SKIP:(j+1)*SEGMENT])*cfg.lsb_uv for j in range(4)]
        off = sqrt((rms[0]**2+rms[3]**2)/2)
        on = sqrt((rms[1]**2+rms[2]**2)/2)
        rows.append(dict(channel=CHANNELS[ch],count=len(adc),chunks=chunks[seq],raw_min=min(adc),
                         raw_max=max(adc),min_dt_us=min(delta),max_dt_us=max(delta),
                         off_ac_rms_uV=off,on_ac_rms_uV=on,change_uV=on-off))
        print(rows[-1])
    out = folder/'analysis'
    out.mkdir(exist_ok=True)
    with (out/'quality.csv').open('w', newline='', encoding='utf-8') as dest:
        writer=csv.DictWriter(dest,fieldnames=list(rows[0]))
        writer.writeheader()
        writer.writerows(rows)


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('folder',type=Path)
    p.add_argument('--board',choices=PROFILES,help='Validate against setup.csv (default: auto)')
    args = p.parse_args()
    verify(args.folder,args.board)
