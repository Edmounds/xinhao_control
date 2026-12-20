"""Experiment labels describe wiring reported at the bench, never inferred from USB."""
from typing import NamedTuple


class Board(NamedTuple):
    name: str
    mode: int
    pinout: int
    groups: str
    scales: tuple
    flags: tuple

    def valid_test(self, test, floating=False):
        good = test[:4] == (3, 0, 1, 10) and not test[4] & 0xc0c0
        return good and test[6:] == (0, 0) and (floating or test[5] not in (0, 65535))


BOARDS = {
    'self': Board('SELF', 0, 2, 'BCDE', (12.288, 10.24, 6.144, 5.12), (1, 9, 17, 25)),
}


class Setup(NamedTuple):
    tag: str
    connection: str
    floating: bool = False
    scope_power: str = 'unknown'

    def with_scope(self, state):
        if state == 'unknown':
            return self
        if state not in ('on','off'):
            raise ValueError('unknown oscilloscope state')
        return self._replace(tag=f'{self.tag}_Scope-{state.upper()}', scope_power=state)


SETUPS = {
    'direct': Setup('H2_PREAMPplus-AGND', 'PREAMP+_AGND'),
    'shield-box': Setup('H2_ShieldBox_PREAMPplus-GND', 'PREAMP+_GND_via_shield_box'),
    'shield-preamp': Setup('H2_ShieldBox_PreampInput-GND', 'shield_box_preamp_input_GND_output_to_ADC'),
    'open-case-ground': Setup('H2_PREAMPplus-OPEN_PreampCase-GND', 'PREAMP+_open_preamp_case_GND', True),
    'ground-case-ground': Setup('H2_PREAMPplus-GND_PreampCase-GND', 'PREAMP+_GND_preamp_case_GND'),
}

SETUPS_BY_BOARD = {'self': SETUPS}
