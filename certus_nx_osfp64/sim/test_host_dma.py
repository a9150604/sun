"""DMA client contract tests against a synchronous, byte-addressed endpoint model."""
import struct
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "host"))
from dma_demo import CACHE, MAGIC, MAILBOX, METADATA, SEQUENCE, STAGING, Client, Command, chunks


class Endpoint:
    def __init__(self):
        self.memory = bytearray(65536)
        self.reads = []
        self.writes = []
        self.change_once = None
        self.fail = {}
        self.hold = set()
        self.word(MAILBOX + 0xFFC, MAGIC)
        for p in range(64):
            self.publish(p, p + 1, p % 8, bytes([p]) * (128 - p % 8))

    def word(self, address, value):
        struct.pack_into("<I", self.memory, address, value)

    def value(self, address):
        return struct.unpack_from("<I", self.memory, address)[0]

    def publish(self, p, generation, start, data):
        base = CACHE + p * 128
        self.memory[base:base+len(data)] = data
        self.word(SEQUENCE + p * 4, generation)
        self.word(METADATA + p * 4, 0x80000000 | len(data) << 8 | start)

    @staticmethod
    def check(address, length):
        if address < 0 or address + length > 65536:
            raise AssertionError("outside 64 KiB local aperture")
        if address % 32 or length % 4 or not 4 <= length <= 1024:
            raise AssertionError("invalid DMA burst")
        if address // 4096 != (address + length - 1) // 4096:
            raise AssertionError("crosses page boundary")

    def read(self, address, length):
        self.check(address, length)
        self.reads.append((address, length))
        data = bytes(self.memory[address:address+length])
        if self.change_once is not None and CACHE <= address < CACHE + 64 * 128:
            p = self.change_once
            self.publish(p, 99, 18, bytes(range(9)))
            self.change_once = None
        return data

    def write(self, address, data):
        self.check(address, len(data))
        self.memory[address:address+len(data)] = data
        self.writes.append((address, bytes(data)))
        p, field = divmod(address - MAILBOX, 32)
        if (0 <= p < 64 and field == 0 and p not in self.hold and
                self.value(address) != self.value(address + 4)):
            op = self.value(address + 8)
            length = self.value(address + 16)
            if op in (0, 2, 6):
                base = STAGING + p * 256
                self.memory[base:base+length] = bytes(range(length))
            self.word(address + 20, self.fail.get(p, 0))
            self.word(address + 4, self.value(address))


class DmaClientTest(unittest.TestCase):
    def setUp(self):
        self.hw = Endpoint()
        self.client = Client(self.hw)

    def test_bulk_snapshot_retries_only_the_changed_port(self):
        self.hw.change_once = 0
        samples = self.client.snapshot()
        self.assertEqual(set(samples), set(range(64)))
        for p, sample in samples.items():
            if p == 0:
                self.assertEqual((sample.start, sample.generation, sample.data), (18, 99, bytes(range(9))))
            else:
                self.assertEqual(sample.data, bytes([p]) * (128 - p % 8))
        self.assertEqual(sum(size for _, size in self.hw.reads), 8960 + 140)
        self.assertEqual(self.hw.reads[-4:], [(SEQUENCE, 4), (CACHE, 128), (METADATA, 4), (SEQUENCE, 4)])

    def test_large_descriptor_four_requests_per_sweep(self):
        calls = []
        hw = self.hw

        class DescriptorDriver:
            supports_large_descriptors = True

            def read(self, address, size):
                calls.append((address, size))
                return b"".join(hw.read(a, n) for a, n in chunks(address, size))

        samples = Client(DescriptorDriver()).snapshot()
        self.assertEqual(len(samples), 64)
        self.assertEqual(calls, [(SEQUENCE, 256), (CACHE, 8192), (METADATA, 256), (SEQUENCE, 256)])

    def test_invalid_snapshot_is_not_reported(self):
        self.hw.word(METADATA + 63 * 4, 0)
        with self.assertRaisesRegex(TimeoutError, "63"):
            self.client.snapshot([63], attempts=2)

    def test_parallel_write_read_current_and_error(self):
        self.hw.fail[5] = 0x11
        self.hw.word(MAILBOX + 3 * 32, 0xFFFFFFFF)
        self.hw.word(MAILBOX + 3 * 32 + 4, 0xFFFFFFFF)
        reply = self.client.commands({3: Command(1, 19, 3, b"abc"), 4: Command(2, 0, 7), 5: Command(0, 5, 1)})
        self.assertEqual(self.hw.writes[:3], [
            (STAGING + 3*256, b"abc\x00"),
            (MAILBOX + 3*32, struct.pack("<IIIII", 0xFFFFFFFF, 0xFFFFFFFF, 1, 19, 3)),
            (MAILBOX + 3*32, bytes(4))])
        self.assertEqual(reply[3].status, 0)
        self.assertEqual(reply[4].data, bytes(range(7)))
        self.assertEqual((reply[5].status, reply[5].data), (0x11, b""))

    def test_validate_batch_before_any_doorbell(self):
        with self.assertRaises(ValueError):
            self.client.commands({0: Command(4), 1: Command(3, 100, 50)})
        for invalid in (Command(4, 1), Command(2, 5, 1)):
            with self.assertRaisesRegex(ValueError, "offset zero"):
                self.client.commands({0: invalid})
        self.hw.word(MAILBOX + 32, 2)
        with self.assertRaisesRegex(RuntimeError, "outstanding"):
            self.client.commands({0: Command(4), 1: Command(3, 5, 50)})
        self.assertFalse(self.hw.writes)

    def test_timed_out_write_is_submitted_once(self):
        self.hw.hold.add(3)
        with self.assertRaisesRegex(TimeoutError, "completion unknown"):
            self.client.commands({3: Command(1, 120, 1, b"X")}, timeout=0)
        with self.assertRaisesRegex(RuntimeError, "outstanding"):
            self.client.commands({3: Command(1, 120, 1, b"X")})
        self.assertEqual(sum(a == MAILBOX + 3*32 and len(payload)==4 for a, payload in self.hw.writes), 1)

    def test_flag_read_and_masked_clear(self):
        result = self.client.commands({0: Command(6, 8, 6), 63: Command(7, 13, 1, b"\x80")})
        self.assertEqual(result[0].data, bytes(range(6)))
        self.assertEqual(result[63].status, 0)
        self.assertIn((STAGING + 63 * 256, b"\x80\x00\x00\x00"), self.hw.writes)
        with self.assertRaisesRegex(ValueError, "8..13"):
            self.client.commands({0: Command(6, 13, 2)})

    def test_missing_firmware_magic(self):
        self.hw.word(MAILBOX + 0xFFC, 0)
        with self.assertRaisesRegex(RuntimeError, "ABI-ready"):
            self.client.commands({0: Command(4)})
        self.assertFalse(self.hw.writes)


if __name__ == "__main__":
    unittest.main()
