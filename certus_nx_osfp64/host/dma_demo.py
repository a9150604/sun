#!/usr/bin/env python3
"""Host access to OSFP64 through an ordered, synchronous local-address DMA adapter."""

import argparse
import importlib
import json
import struct
import time
from dataclasses import dataclass
from itertools import groupby
from typing import Protocol

PORTS = 64
PAGE_BYTES = 128
STAGING = 0x04000
CACHE = 0xA000
SEQUENCE = 0x9000
METADATA = 0x9100
MAILBOX = 0xC000
SLOT_BYTES = 32
MAGIC = 0x4F534631


class Transport(Protocol):
    def read(self, address: int, length: int) -> bytes: ...
    def write(self, address: int, data: bytes) -> None: ...


def chunks(address, length):
    """AXI INCR bursts stay within a 4 KiB page and the 256-beat limit."""
    while length:
        size = min(length, 1024, 4096 - address % 4096)
        yield address, size
        address += size
        length -= size


def runs(ports):
    """Half-open contiguous runs, avoiding separate DMAs for adjacent ports."""
    for _, group in groupby(enumerate(sorted(ports)), lambda pair: pair[1] - pair[0]):
        items = [port for _, port in group]
        yield items[0], items[-1] + 1


def u32(data, offset=0):
    return struct.unpack_from("<I", data, offset)[0]


@dataclass(frozen=True)
class Sample:
    generation: int
    start: int
    data: bytes


@dataclass(frozen=True)
class Command:
    op: int
    offset: int = 0
    length: int = 0
    data: bytes = b""

    def validate(self):
        if self.op not in (0, 1, 2, 3, 4, 6, 7) or not 0 <= self.offset <= 255:
            raise ValueError("invalid operation or offset")
        if self.op in (2, 4) and self.offset != 0:
            raise ValueError("current read and poll pause require offset zero")
        if self.op == 4:
            if self.length != 0:
                raise ValueError("pause requires length zero")
        elif not 1 <= self.length <= PAGE_BYTES:
            raise ValueError("length must be in 1..128")
        if self.op in (0, 1) and self.offset % PAGE_BYTES + self.length > PAGE_BYTES:
            raise ValueError("indexed transfer crosses a 128-byte CMIS segment boundary")
        if self.op == 3 and self.offset + self.length > PAGE_BYTES:
            raise ValueError("poll range exceeds lower memory")
        if self.op in (6, 7) and not (8 <= self.offset < self.offset + self.length <= 14):
            raise ValueError("sticky flag range must be within bytes 8..13")
        if len(self.data) != (self.length if self.op in (1, 7) else 0):
            raise ValueError("payload and write length disagree")


@dataclass(frozen=True)
class Reply:
    status: int
    data: bytes


class Client:
    def __init__(self, transport: Transport):
        self.transport = transport

    def _read(self, address, length):
        # Lattice DMA descriptors require 32-byte-aligned local bases.
        prefix = address % 32
        base, total = address - prefix, length + prefix
        if getattr(self.transport, "supports_large_descriptors", False):
            transfers = ((base, total),)
        else:
            transfers = chunks(base, total)
        output = bytearray()
        for addr, size in transfers:
            block = self.transport.read(addr, size)
            if len(block) != size:
                raise IOError(f"short DMA read at {addr:#x}: {len(block)} of {size} bytes")
            output.extend(block)
        return bytes(output[prefix:])

    def snapshot(self, ports=range(PORTS), attempts=8):
        """Return one coherent latest sample per port. Ports publish independently."""
        pending = set(ports)
        self._validate_ports(pending)
        result = {}
        for _ in range(attempts):
            for first, end in list(runs(pending)):
                count = end - first
                before = self._read(SEQUENCE + 4 * first, count * 4)
                image = self._read(CACHE + PAGE_BYTES * first, count * PAGE_BYTES)
                meta = self._read(METADATA + 4 * first, count * 4)
                after = self._read(SEQUENCE + 4 * first, count * 4)
                for i in range(count):
                    generation = u32(before, i * 4)
                    descriptor = u32(meta, i * 4)
                    if generation != u32(after, i * 4) or not descriptor & 0x80000000:
                        continue
                    length = (descriptor >> 8) & 0x1FF
                    start = descriptor & 0xFF
                    if not 1 <= length <= PAGE_BYTES or start + length > PAGE_BYTES:
                        raise ValueError(f"invalid published poll descriptor {descriptor:#x}")
                    result[first+i] = Sample(generation, start, image[i*PAGE_BYTES:i*PAGE_BYTES+length])
                    pending.remove(first+i)
            if not pending:
                return result
        raise TimeoutError(f"no stable published sample for ports {sorted(pending)} after {attempts} attempts")

    @staticmethod
    def _validate_ports(ports):
        if any(not isinstance(p, int) or not 0 <= p < PORTS for p in ports):
            raise ValueError("port must be in 0..63")

    def commands(self, commands: dict[int, Command], timeout=1.0):
        """Submit up to one command per port, then reap independently completed replies."""
        self._validate_ports(commands)
        for command in commands.values():
            command.validate()
        if u32(self._read(MAILBOX + 0xFFC, 4)) != MAGIC:
            raise RuntimeError("PicoRV32 firmware has not published its ABI-ready word")
        sequences = {}
        for first, end in runs(commands):
            slots = self._read(MAILBOX + SLOT_BYTES * first, SLOT_BYTES * (end - first))
            for port in range(first, end):
                req, ack = struct.unpack_from("<II", slots, SLOT_BYTES * (port - first))
                if req != ack:
                    raise RuntimeError(f"port {port} already has outstanding request {req}")
                sequences[port] = (ack + 1) & 0xFFFFFFFF
        for port, command in commands.items():
            slot = MAILBOX + port * SLOT_BYTES
            if command.op in (1, 7):
                padded = command.data + bytes((-command.length) % 4)
                self.transport.write(STAGING + port * 256, padded)
            previous = (sequences[port] - 1) & 0xFFFFFFFF
            self.transport.write(slot, struct.pack("<IIIII", previous, previous, command.op,
                                                   command.offset, command.length))
            self.transport.write(slot, struct.pack("<I", sequences[port]))
        pending = set(commands)
        replies = {}
        deadline = time.monotonic() + timeout
        while pending:
            for first, end in list(runs(pending)):
                slots = self._read(MAILBOX + SLOT_BYTES * first, SLOT_BYTES * (end - first))
                for port in range(first, end):
                    offset = (port - first) * SLOT_BYTES
                    if u32(slots, offset + 4) != sequences[port]:
                        continue
                    status = u32(slots, offset + 20)
                    data = b""
                    command = commands[port]
                    if status == 0 and command.op in (0, 2, 6):
                        padded = (command.length + 3) & ~3
                        data = self._read(STAGING + port * 256, padded)[:command.length]
                    replies[port] = Reply(status, data)
                    pending.remove(port)
            if pending:
                if time.monotonic() >= deadline:
                    outstanding = {p: sequences[p] for p in sorted(pending)}
                    raise TimeoutError(f"completion unknown for port/sequence {outstanding}")
                time.sleep(0.0001)
        return replies


def number(value):
    return int(value, 0)


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--adapter", required=True, metavar="MODULE:FACTORY",
                        help="importable factory returning a completed-transfer DMA transport")
    ops = parser.add_subparsers(dest="verb", required=True)
    snap = ops.add_parser("snapshot", help="read all 64 coherent lower-memory images")
    snap.add_argument("--attempts", type=int, default=8)
    for name in ["read", "current", "write", "poll", "pause", "flags", "clear-flags"]:
        sub = ops.add_parser(name)
        sub.add_argument("port", type=number)
        if name in ("read", "write", "poll", "flags", "clear-flags"):
            sub.add_argument("offset", type=number)
        if name in ("read", "current", "poll", "flags"):
            sub.add_argument("length", type=number)
        if name in ("write", "clear-flags"):
            sub.add_argument("hexdata", type=bytes.fromhex)
    return parser.parse_args()


def main():
    args = parse_args()
    module, factory = args.adapter.split(":", 1)
    transport = getattr(importlib.import_module(module), factory)()
    try:
        client = Client(transport)
        if args.verb == "snapshot":
            samples = client.snapshot(attempts=args.attempts)
            print(json.dumps({p: {"seq": s.generation, "start": s.start, "data": s.data.hex()}
                              for p, s in sorted(samples.items())}))
            return
        ops = {"read": 0, "write": 1, "current": 2, "poll": 3, "pause": 4, "flags": 6, "clear-flags": 7}
        data = getattr(args, "hexdata", b"")
        command = Command(ops[args.verb], getattr(args, "offset", 0),
                          getattr(args, "length", len(data)), data)
        reply = client.commands({args.port: command})[args.port]
        if reply.status:
            raise SystemExit(f"firmware status {reply.status:#04x}")
        print(reply.data.hex() if reply.data else "OK")
    finally:
        if hasattr(transport, "close"):
            transport.close()


if __name__ == "__main__":
    main()
