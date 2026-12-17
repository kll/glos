"""Run only in the disposable hardware-free guest as root."""
from pathlib import Path
import struct
import subprocess
import time

root = '/org/freedesktop/UPower'


def call(path, interface, method, *args):
    return subprocess.check_output(
        ['busctl', '--timeout=3s', 'call', 'org.freedesktop.UPower',
         root + path, 'org.freedesktop.UPower' + interface, method, *args],
        text=True).strip()


def enumerate_leds():
    return call('', '', 'EnumerateKbdBacklights').split()[2:]


def wait_count(n):
    for _ in range(50):
        if len(enumerate_leds()) == n:
            return
        time.sleep(.1)
    raise RuntimeError(enumerate_leds())


def register(dev, index):
    name = f'via-test{index}::kbd_backlight'
    dev.write(struct.pack('64si', name.encode(), 255))
    path = Path('/sys/class/leds') / name / 'brightness'
    path.write_text(str(50 * index))
    return path


if enumerate_leds():
    raise RuntimeError('Expected a VM without keyboard backlights')
with open('/dev/uleds', 'r+b', buffering=0) as first:
    a = register(first, 1)
    wait_count(1)
    with open('/dev/uleds', 'r+b', buffering=0) as second:
        b = register(second, 2)
        wait_count(2)
        call('/KbdBacklight', '.KbdBacklight', 'SetBrightness', 'i', '128')
        levels = [int(p.read_text()) for p in (a, b)]
        print('UPower legacy slider with two keyboards', levels)
        assert 128 in levels
    wait_count(1)
wait_count(0)
