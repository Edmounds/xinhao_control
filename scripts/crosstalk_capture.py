"""Binary capture format shared by the recorder and offline USB replay."""
import struct

from analyze_h2_crosstalk import CHANNELS, FS, SEGMENT, TONE

HEADER = struct.Struct('<16I')
ITEM = struct.Struct('<IIIHH')
FIELDS = ('magic tone_hz state error core_hz channel count range_code start_test end_test '
          'zero_mask fnv1a rate_hz late_ticks failure_index version').split()


def checksum(data):
    value = 2166136261
    for byte in data:
        value = ((value ^ byte) * 16777619) & 0xffffffff
    return value


def unpack_capture(data, ch, cfg):
    h = dict(zip(FIELDS, HEADER.unpack_from(data)))
    payload = data[HEADER.size:]
    if (len(payload) != ITEM.size*h['count'] or h['count'] > 4*SEGMENT
            or h['magic'] != cfg.magic or h['version'] != cfg.version or h['channel'] != ch
            or h['rate_hz'] != FS or h['range_code'] != cfg.range_code or h['tone_hz'] != TONE
            or h['zero_mask'] != 15 or checksum(payload) != h['fnv1a']):
        raise ValueError(f'Bad {cfg.board} header, length or checksum for {CHANNELS[ch]}: {h}')
    hz = h['core_hz']
    if hz not in (520000000,550000000):
        raise ValueError(f'Unexpected clock {hz}')
    valid = (h['state'] == 3 and h['error'] == 0 and h['count'] == 4*SEGMENT and
             h['failure_index'] == 0 and h['late_ticks'] <= 2*(hz//1000000) and
             all(v >> 16 == cfg.flags and cfg.grounded(v & 65535)
                 for v in (h['start_test'], h['end_test'])))
    return h, payload, valid
