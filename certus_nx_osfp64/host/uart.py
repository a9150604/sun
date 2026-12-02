#!/usr/bin/env python3
"""Exercise the OSFP management firmware over a UART (8N1)."""
import argparse
import time

OPS = {"read": 0, "write": 1, "current": 2, "poll": 3, "pause": 4, "cache": 5,
       "flags": 6, "clear-flags": 7}
ERRORS = {1: "bad arguments", 2: "busy", 3: "no published range",
          4: "bad request CRC"}


def crc8(data):
    crc = 0
    for byte in data:
        crc ^= byte
        for _ in range(8):
            crc = ((crc << 1) ^ (7 if crc & 0x80 else 0)) & 0xff
    return crc


def request(serial, verb, port, offset, length, data=b"", timeout=3.0):
    if not 0 <= port < 64:
        raise ValueError("port must be in 0..63")
    if verb == "pause":
        if offset or length:
            raise ValueError("pause takes only a port")
    elif not 1 <= length <= 128:
        raise ValueError("length must be in 1..128")
    if not 0 <= offset <= 255 or offset + length > (128 if offset < 128 else 256):
        raise ValueError("indexed request crosses a CMIS page boundary")
    if verb in {"poll", "cache"} and offset + length > 128:
        raise ValueError("polling uses lower memory, offsets 0..127")
    if verb == "current" and offset:
        raise ValueError("current address read has no offset")
    if verb in {"flags", "clear-flags"} and not (8 <= offset < offset + length <= 14):
        raise ValueError("sticky flag offsets are 8..13")
    write_payload = verb in {"write", "clear-flags"}
    if (write_payload and len(data) != length) or (not write_payload and data):
        raise ValueError("unexpected data length")
    fields = bytes([OPS[verb], port, offset, length]) + data
    frame = b"\xa5" + fields + bytes([crc8(fields)])
    if serial.write(frame) != len(frame):
        raise IOError("incomplete UART transmission")
    deadline = time.monotonic() + timeout

    def read_exact(n):
        buf = bytearray()
        while len(buf) < n:
            if time.monotonic() >= deadline:
                raise TimeoutError("response incomplete; transaction outcome unknown")
            buf.extend(serial.read(n - len(buf)))
        return bytes(buf)

    while read_exact(1) != b"\x5a":
        pass
    header = read_exact(2)
    status, size = header
    if size > 128:
        raise IOError("invalid response size")
    payload = read_exact(size)
    if crc8(header + payload) != read_exact(1)[0]:
        raise IOError("bad response CRC")
    if status:
        raise RuntimeError(f"firmware status 0x{status:02x}: "
                           f"{ERRORS.get(status, 'I2C transaction failed')}")
    if size != (length if verb in {"read", "current", "cache", "flags"} else 0):
        raise IOError("unexpected response length")
    return payload


def main():
    number = lambda value: int(value, 0)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("device", help="serial port path or COM number, e.g. COM3")
    parser.add_argument("--baud", type=int, default=115200)
    parser.add_argument("--timeout", type=float, default=3.0)
    subs = parser.add_subparsers(dest="verb", required=True)
    for name in OPS:
        sub = subs.add_parser(name)
        sub.add_argument("port", type=number)
        if name in {"read", "write", "poll", "cache", "flags", "clear-flags"}:
            sub.add_argument("offset", type=number)
        if name in {"read", "poll", "cache", "current", "flags"}:
            sub.add_argument("length", type=number)
        if name in {"write", "clear-flags"}:
            sub.add_argument("hexdata", type=bytes.fromhex)
    args = parser.parse_args()
    import serial
    data = getattr(args, "hexdata", b"")
    with serial.Serial(args.device, args.baud, timeout=0.05,
                       write_timeout=args.timeout) as device:
        result = request(device, args.verb, args.port, getattr(args, "offset", 0),
                         getattr(args, "length", len(data)), data, args.timeout)
    print(result.hex(" ") if result else "OK")


if __name__ == "__main__":
    main()
