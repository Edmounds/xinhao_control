#!/usr/bin/env python3
"""Validate H2 noise trials and regenerate tables. No hardware access."""
import argparse
import binascii
from collections import Counter
import csv
from hashlib import sha256
from os.path import relpath
from pathlib import Path
from statistics import mean, pstdev, median
import struct
from adc_noise_setup import BOARDS, SETUPS_BY_BOARD

# Existing H2 open-input comparisons iterate these four groups only.
SCALES = dict(zip(BOARDS['self'].groups, BOARDS['self'].scales))
FLAGS = dict(zip(BOARDS['self'].groups, BOARDS['self'].flags))
FIELDS = 'ts_ms dac_x dac_y dac_z dac_bias adc_raw adc_flags motor_pos sys_state wave_ch wave_mode'.split()


def require(ok, message):
    if not ok:
        raise ValueError(message)


def csv_rows(path):
    with path.open(newline='', encoding='utf-8-sig') as f:
        yield from csv.DictReader(f)


def dump(path, rows):
    if not rows:
        return
    with path.open('w', newline='', encoding='utf-8') as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0]))
        w.writeheader()
        for row in rows:
            w.writerow({k: round(v, 9) if isinstance(v, float) else v for k, v in row.items()})


def wire(path, board=BOARDS['self'], floating=False):
    """Replay every byte in both directions including data outside the test windows."""
    buffers = {'TX': bytearray(), 'RX': bytearray()}
    telem = {}
    ack = {}
    counts = Counter()
    previous = None
    selected_range = None
    for item in csv_rows(path):
        direction = item['direction']
        buf = buffers[direction]
        buf.extend(bytes.fromhex(item['bytes_hex']))
        while len(buf) >= 3 and len(buf) >= buf[2]+5:
            data = bytes(buf[:buf[2]+5])
            del buf[:len(data)]
            require(data[:2]==b'\xaa\x55' and len(data)>=7, 'framing error')
            require(binascii.crc_hqx(data[2:-2], 65535)==int.from_bytes(data[-2:],'little'), 'CRC mismatch')
            cmd, seq, payload = data[3], data[4], data[5:-2]
            counts[cmd] += 1
            if direction=='TX':
                require((cmd==1 and not payload) or (cmd==4 and payload==b'\x01')
                        or (cmd==5 and payload in (b'\x00\x32\x00', b'\x01\x32\x00'))
                        or (cmd==7 and not board.mode and len(payload)==1 and payload[0]<4),
                        'non-ADC control or invalid board command')
                require(seq not in ack, 'outstanding request')
                ack[seq] = cmd, payload
            elif cmd in (128,129):
                req, arg = ack.pop(seq)
                if cmd==129:
                    require(req==1 and len(payload)==7 and payload[:3]==bytes((1,1,board.pinout)),
                            'wrong pinout or firmware')
                else:
                    require(payload==bytes([req, 0]), 'command failure')
                    if req==7:
                        selected_range = arg[0]
            elif cmd in (130,131):
                require(previous is None or seq==(previous+1)%256, 'missing USB event')
                previous = seq
                if cmd==131:
                    require(board.valid_test(struct.unpack('<BBBHHHBB',payload),floating), 'ADC self-test')
                else:
                    values = struct.unpack('<IHHHHHBiBBB',payload)
                    key = (values[0],seq)
                    require(key not in telem, 'duplicate sample')
                    require(values[6] in board.flags, 'ADC flags / board mismatch')
                    if selected_range is not None:
                        require(values[6]==board.flags[selected_range], 'ADC flags / range ACK mismatch')
                    telem[key] = values
            else:
                raise ValueError(f'unknown event {cmd}')
    require(not any(buffers.values()) and not ack, 'incomplete USB transaction')
    require(counts[129]==1 and counts[131]==1, 'missing identity/self-test')
    return telem, dict(file=path.name,frames=sum(counts.values()),telemetry=counts[130],
                        range_commands=counts[7],acks=counts[128],crc_errors=0,event_gaps=0)


def check_manifest(folder, create=False):
    sources = sorted(folder.glob('*.csv'))
    hashes = ''.join(f'{sha256(path.read_bytes()).hexdigest()}  {path.name}\n' for path in sources)
    manifest = folder/'SHA256SUMS'
    if create and not manifest.exists():
        with manifest.open('x', encoding='utf-8') as f:
            f.write(hashes)
    require(manifest.read_text(encoding='utf-8')==hashes, f'source hash mismatch in {folder}')


def analyze(folder, final=False, combine=None):
    rows, hist, blocks, groups = [], [], [], []
    sessions = combine or [folder]
    if combine:
        final = True
        require(all(s.resolve() != folder.resolve() for s in sessions), 'use a separate output folder')
        for session in sessions:
            check_manifest(session)
    dest = folder/'analysis'
    dest.mkdir(parents=True, exist_ok=True)
    files = [p for s in sessions for p in sorted([*s.glob('*_60s_idle_ok.csv'), *s.glob('*_60s_idle_rail.csv')])]
    require(files, 'no complete windows')
    first = next(csv_rows(files[0]))
    board_key = first['board'].lower()
    board = BOARDS[board_key]
    connection = first['input_connection']
    scope = first.get('scope_power', 'unknown')
    setup = next((x for x in SETUPS_BY_BOARD[board_key].values() if x.connection == connection), None)
    require(setup is not None, 'unknown input connection')
    setup = setup.with_scope(scope)
    require(all(p.name[3:].startswith(setup.tag + '_noise_') for p in files),
            'wiring or scope state mismatch: analyze different setups separately')
    wire_reports, events, main_report = [], {}, {}
    if final:
        for session in sessions:
            events[session], result = wire(session/'usb_raw.csv', board, setup.floating)
            result['file'] = relpath(session/'usb_raw.csv', folder)
            main_report[session] = result
            wire_reports.append(result)
            if (session/'finish_usb_raw.csv').exists():
                _, result = wire(session/'finish_usb_raw.csv', board, setup.floating)
                result['file'] = relpath(session/'finish_usb_raw.csv', folder)
                result['outside_trial_csv_n'] = result['telemetry']
                wire_reports.append(result)
    used = set()
    for path in files:
        raw = list(csv_rows(path))
        data = [s for s in raw if s['action']=='recording']
        require(data, f'no recording samples: {path}')
        group, run = data[0]['requested_group'], int(data[0]['run'])
        require((group,run) not in used, 'duplicate trial')
        used.add((group,run))
        require(group in tuple(board.groups), 'wrong group for board')
        index = board.groups.index(group)
        full, flags = board.scales[index], board.flags[index]
        lsb = full*1e6/32768
        t0 = int(data[0]['ts_ms'])
        prev = None
        require(raw[-1]['action']=='boundary' and raw[0]['action']=='settling', path)
        require(''.join(s['action'][0] for s in raw)=='s'*(len(raw)-len(data)-1)+'r'*len(data)+'b', path)
        require(2999<=len(data)<=3001, path)
        rails = 0
        for s in raw:
            v = tuple(int(s[k]) for k in FIELDS)
            require(v[1:5]==(32768,)*4 and v[7:9]==(0,0) and v[10]==0, 'non-idle output')
            require(v[6]==flags and s['requested_group']==group and s['input_connection']==connection
                    and s.get('scope_power','unknown')==scope
                    and int(s['run'])==run and s['board']==board.name and int(s['requested_hz'])==50
                    and (int(s['fw_major']),int(s['fw_minor']),int(s['pinout']))==(1,1,board.pinout), path)
            if v[5] in (0, 65535):
                require(setup.floating and s['adc_valid']=='0' and s['record_status']=='endpoint'
                        and not s['adc_volts'] and not s['current_nA'], path)
                rails += 1
            else:
                require(s['adc_valid']=='1' and s['record_status']=='ok' and s['group']==group
                        and float(s['range_v'])==full, path)
                require(abs(float(s['adc_volts'])*1e6-(v[5]-32768)*lsb)<0.0001, 'conversion mismatch')
            key = v[0], int(s['event_seq'])
            if final:
                require(events[path.parent].pop(key)==v, 'raw trace mismatch')
            if prev is not None:
                dt = (key[0]-prev[0])%2**32
                require((key[1]-prev[1])%256==1 and dt==int(s['dt_ms']) and 0<dt<=30, path)
            if s['action']=='recording':
                require(0<=round(float(s['rel_sec'])*1000)==(v[0]-t0)%2**32<60000,path)
            prev = key
        require(bool(rails)==path.name.endswith('_rail.csv'), 'endpoint file label mismatch')
        require(60000<=(int(raw[-1]['ts_ms'])-t0)%2**32<60031, 'incomplete window')
        require(2000<=(t0-int(raw[0]['ts_ms']))%2**32<2031, 'settling interval')
        codes = [int(s['adc_raw']) for s in data]
        dt = [int(s['dt_ms']) for s in data[1:]]
        offset = (mean(codes)-32768)*lsb
        rms = pstdev(codes)*lsb
        pp = (max(codes)-min(codes))*lsb
        info = dict(slot=len(rows)+1 if combine else int(path.name[:2]),run=run,group=group,range_v=full)
        rows.append(dict(**info,first_host_time=data[0]['host_time'],ts_start_ms=t0,
                         ts_last_ms=int(data[-1]['ts_ms']),ts_boundary_ms=int(raw[-1]['ts_ms']),
                         n=len(data),settling_n=len(raw)-len(data)-1,dt_min_ms=min(dt),dt_max_ms=max(dt),
                         dt_not_20ms=sum(d!=20 for d in dt),adc_flags=flags,lsb_uV=lsb,
                         code_min=min(codes),code_max=max(codes),mean_code=mean(codes),rms_code=pstdev(codes),
                         offset_uV=offset,rms_uV=rms,pp_uV=pp,equivalent_rms_pA=rms/100,source=relpath(path,folder)))
        for code,count in sorted(Counter(codes).items()):
            hist.append(dict(**info,adc_raw=code,voltage_uV=(code-32768)*lsb,n=count,fraction=count/len(data)))
        seconds = [[] for _ in range(60)]
        for s, code in zip(data, codes):
            seconds[int(float(s['rel_sec']))].append((code-32768)*lsb)
        for i, vals in enumerate(seconds):
            blocks.append(dict(**info,sec=i,n=len(vals),offset_uV=mean(vals),rms_uV=pstdev(vals),
                               min_uV=min(vals),max_uV=max(vals)))
        if setup.floating:
            # Partition the observed code variance exactly, including any endpoint codes.
            # Weight by count so a 1 ms tick variation cannot skew either component.
            within = sum(len(b)*pstdev(b)**2 for b in seconds)/len(codes)
            between = sum(len(b)*(mean(b)-offset)**2 for b in seconds)/len(codes)
            require(abs(within+between-rms**2)<1e-8*max(1,rms**2), 'variance mismatch')
            rows[-1].update(input_connection=connection,input_valid=0,endpoint_n=codes.count(0)+codes.count(65535),
                            endpoint_all_n=rails,within_1s_rms_uV=within**0.5,
                            between_1s_rms_uV=between**0.5,
                            between_1s_variance_pct=100*between/(rms**2) if rms else '')
    for g,full in zip(board.groups,board.scales):
        trials = [r for r in rows if r['group']==g]
        if not trials:
            continue
        rms = [r['rms_uV'] for r in trials]
        groups.append(dict(group=g,range_v=full,lsb_uV=full*1e6/32768,runs=len(rms),
                           n=sum(r['n'] for r in trials),rms_mean_uV=mean(rms),
                           rms_median_uV=median(rms),rms_min_uV=min(rms),rms_max_uV=max(rms),
                           rms_span_uV=max(rms)-min(rms),offset_mean_uV=mean(r['offset_uV'] for r in trials),
                           pp_mean_uV=mean(r['pp_uV'] for r in trials),pp_max_uV=max(r['pp_uV'] for r in trials),
                           equivalent_rms_mean_pA=mean(rms)/100))
    for line in groups:
        line['reduction_vs_B_pct']=100*(1-line['rms_mean_uV']/groups[0]['rms_mean_uV']) if groups[0]['group']=='B' and groups[0]['rms_mean_uV'] else ''
        print(line['group'],line['runs'],*[f"{line[k]:.3f}" for k in ('rms_mean_uV','offset_mean_uV','pp_mean_uV')])
    if final:
        for session in sessions:
            for path in sorted(session.glob('*_partial.csv')):
                for s in csv_rows(path):
                    key = int(s['ts_ms']), int(s['event_seq'])
                    require(events[session].pop(key)==tuple(int(s[k]) for k in FIELDS), 'partial trace mismatch')
            main_report[session]['outside_trial_csv_n'] = len(events[session])
            check_manifest(session, create=not combine)
        dump(dest/'usb_integrity.csv', wire_reports)
        label = 'open_input' if setup.floating else 'noise'
        with (dest/f'{setup.tag}_{label}_60s_idle_recording.csv').open('w', newline='', encoding='utf-8') as f:
            writer = csv.writer(f)
            columns = list(next(csv_rows(files[0])))
            writer.writerow(['source', *columns] + (['input_valid'] if setup.floating else []))
            for path in files:
                source = relpath(path,folder)
                for sample in csv_rows(path):
                    if sample['action']=='recording':
                        writer.writerow([source, *(sample[key] for key in columns)] + ([0] if setup.floating else []))
    if setup.floating:
        # No calibrated voltage, bias error or transimpedance gain is implied.
        for row in rows + blocks:
            row['code_mean_uV'] = row.pop('offset_uV')
            row.pop('equivalent_rms_pA',None)
        for row in groups:
            row['code_mean_uV'] = row.pop('offset_mean_uV')
            row['input_connection'] = connection
            row['input_valid'] = 0
            row['endpoint_n'] = sum(t['endpoint_n'] for t in rows if t['group']==row['group'])
            row.pop('equivalent_rms_mean_pA')
            row.pop('reduction_vs_B_pct')
    for name, table in [('trials',rows), ('by_range',groups), ('code_histogram',hist), ('per_second',blocks)]:
        if board.mode:
            for row in table:
                row.update(board=board.name,pinout=board.pinout)
                row.pop('reduction_vs_B_pct',None)
        if 'scope_power' in first:
            for row in table:
                row['input_connection'] = connection
                row['scope_power'] = scope
        dump(dest/(name+'.csv'),table)


if __name__=='__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('folder', type=Path)
    parser.add_argument('--final',action='store_true',help='Require finished USB logs, replay and hash all raw CSVs')
    parser.add_argument('--combine',type=Path,nargs='+',help='Read finalized sessions in order, verifying their original hashes. The positional folder is the new output.')
    args = parser.parse_args()
    analyze(args.folder, args.final, args.combine)
