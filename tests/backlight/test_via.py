import errno
import runpy
import unittest
from unittest.mock import patch, Mock

via = runpy.run_path('system_files/common/usr/libexec/gelatinous-via-backlight')
detect = via['detect']
exchange = via['exchange']


class ViaTests(unittest.TestCase):
    def test_descriptor(self):
        desc = bytes.fromhex('0660ff0961a1010962150026ff009520750881020963150026ff00952075089102c0')
        self.assertTrue(via['candidate'](desc))
        for invalid in (desc[1:], desc[:8], desc + b'\x85\x01', desc.replace(b'\x20', b'\x40')):
            self.assertFalse(via['candidate'](invalid))

    def probe(self, version, available, forced=0):
        def reply(h, cmd, *args):
            if cmd == 1:
                return bytes([1, 0, version])
            self.assertEqual(cmd, 8)
            if args[0] in available:
                return bytes([8, args[0], 1, 213])
        with patch.dict(detect.__globals__, exchange=reply):
            return detect(None, forced)

    def test_channels(self):
        for version in (12, 13):
            for channel in (1, 2, 3, 5):
                self.assertEqual(self.probe(version, [channel]), (version, channel, 213))
        self.assertEqual(self.probe(12, [2, 3], 2), (12, 2, 213))
        self.assertEqual(self.probe(12, [2, 3]), (12, 3, 213))
        self.assertIsNone(self.probe(11, [3]))
        self.assertIsNone(self.probe(13, []))

    @patch('select.select')
    def test_transport(self, wait):
        h = Mock()
        h.write.return_value = 33
        wait.return_value = ([h], [], [])
        good = bytes([8, 3, 1, 191]).ljust(32, b'\0')
        h.read.side_effect = [b'bad', bytes(32), good, bytes([255])*32, b'']
        self.assertEqual(exchange(h, 8, 3, 1), good)
        self.assertIsNone(exchange(h, 8, 3, 1))
        with self.assertRaises(OSError) as error:
            exchange(h, 1)
        self.assertEqual(error.exception.errno, errno.ENODEV)
        wait.return_value = ([], [], [])
        with self.assertRaises(TimeoutError):
            exchange(h, 1)


if __name__ == '__main__':
    unittest.main()
