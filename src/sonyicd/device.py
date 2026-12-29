"""USB protocol for the Sony ICD-PX720 ("Sony IC Recorder (PX)", 054c:0387).

Reverse engineered from Sony Digital Voice Editor 3 (ICDUSB3.sys, ICDUSB3.dll,
IcdComm4.dll, IcdNStor3.dll).

Transport
  * The device must be put in configuration 1. Windows' ICDUSB3.sys does this on
    plug-in; macOS leaves a vendor-class device unconfigured, which is why it
    misbehaves without this step.
  * Vendor control requests to the interface, wValue=0xABAB, wIndex=0:
      0x01 IN  (4 bytes)  status: "00 00" = ready for a command,
                                  "0F 81 LL LL" = reply of LL bytes waiting
      0x80 OUT            command block
      0x81 IN  (LL bytes) reply block
  * Bulk IN endpoint 0x81 carries data phases.

Command block: 12-byte header, opcode at 0x0C, every unused byte 0xFF, all
multi-byte fields big-endian. Reply byte 0 is 0x09 (done) or 0x0F (a bulk
phase follows, then a second reply).
"""

from __future__ import annotations

import struct
import time
from dataclasses import dataclass, field
from datetime import datetime

import usb.backend.libusb1
import usb.core
import usb.util

VID, PID = 0x054C, 0x0387
HEADER = bytes.fromhex("00E000080046ABAB00000000")
UNIT = 0x400            # voice data is addressed in 1 KiB flash units
TOC_RECORD = 0x200      # size of one message-info record
MAX_MESSAGES = 99

_LIBUSB_PATHS = ("/opt/homebrew/lib/libusb-1.0.dylib", "/usr/local/lib/libusb-1.0.dylib")


class ICDError(RuntimeError):
    pass


class ICDBusy(ICDError):
    """Another program (the IC Recorder app) has the recorder open."""


LOCK_PATH = __import__("pathlib").Path.home() / "Library" / "Caches" / "sonyicd.lock"


def _backend():
    import os
    for p in _LIBUSB_PATHS:
        if os.path.exists(p):
            return usb.backend.libusb1.get_backend(find_library=lambda _: p)
    return usb.backend.libusb1.get_backend()


def find_device():
    return usb.core.find(idVendor=VID, idProduct=PID, backend=_backend())


@dataclass
class Message:
    folder: int             # 1-based
    number: int             # 1-based, order on the device
    title: str
    recorded: datetime | None
    codec: int
    extents: list[tuple[int, int]] = field(repr=False)   # inclusive flash byte ranges

    @property
    def size(self) -> int:
        return sum(e - s + 1 for s, e in self.extents)

    @property
    def units(self) -> int:
        return sum(e // UNIT - s // UNIT + 1 for s, e in self.extents)

    @property
    def filename(self) -> str:
        safe = "".join(c if c.isalnum() or c in "-_ ." else "_" for c in self.title).strip()
        return f"{safe or f'message_{self.number:03d}'}.mp3"


@dataclass
class Folder:
    number: int
    name: str
    count: int
    messages: list[Message] = field(default_factory=list)


class ICD:
    def __init__(self, dev=None):
        import fcntl
        LOCK_PATH.parent.mkdir(parents=True, exist_ok=True)
        self._lock = open(LOCK_PATH, "a+")
        try:
            fcntl.flock(self._lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            self._lock.close()
            raise ICDBusy("the recorder is in use by the IC Recorder app")
        self.dev = dev or find_device()
        if self.dev is None:
            self._lock.close()
            raise ICDError("Sony IC Recorder (054c:0387) not found. Is it plugged in and showing PC LINK?")
        if self.dev.ctrl_transfer(0x80, 0x08, 0, 0, 1)[0] != 1:
            self.dev.set_configuration(1)
        usb.util.claim_interface(self.dev, 0)
        self._drain()

    def close(self):
        try:
            usb.util.release_interface(self.dev, 0)
            usb.util.dispose_resources(self.dev)
        finally:
            self._lock.close()

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()

    # ---- transport -------------------------------------------------------
    def _status(self) -> bytes:
        return bytes(self.dev.ctrl_transfer(0xC1, 0x01, 0xABAB, 0, 4, timeout=5000))

    def _wait(self, want: bytes, what: str, limit=6.0) -> bytes:
        t0 = time.monotonic()
        while True:
            st = self._status()
            if st[:2] == want:
                return st
            if time.monotonic() - t0 > limit:
                raise ICDError(f"timeout waiting for {what} (status {st.hex(' ')})")
            time.sleep(0.01)

    def _drain(self):
        """Discard a reply left over from an interrupted earlier session."""
        st = self._status()
        if st[:2] == b"\x0f\x81":
            self.dev.ctrl_transfer(0xC1, 0x81, 0xABAB, 0, int.from_bytes(st[2:4], "big"), timeout=5000)

    def _send(self, block: bytes):
        self._wait(b"\x00\x00", "device ready")
        self.dev.ctrl_transfer(0x41, 0x80, 0xABAB, 0, block, timeout=5000)

    def _recv(self) -> bytes:
        st = self._wait(b"\x0f\x81", "reply")
        n = int.from_bytes(st[2:4], "big")
        return bytes(self.dev.ctrl_transfer(0xC1, 0x81, 0xABAB, 0, n, timeout=5000))

    def _bulk_in(self, n: int, sink=None) -> bytes:
        out = bytearray()
        got = 0
        while got < n:
            chunk = bytes(self.dev.read(0x81, min(n - got, 0x40000), timeout=30000))
            if not chunk:
                raise ICDError("empty bulk read")
            got += len(chunk)
            if sink:
                sink(chunk)
            else:
                out += chunk
        return bytes(out)

    @staticmethod
    def _block(length: int, opcode: int) -> bytearray:
        b = bytearray(b"\xff" * length)
        b[:12] = HEADER
        b[12] = opcode
        if length >= 0x18:
            b[0x10:0x18] = bytes(8)
        return b

    @staticmethod
    def _check(reply: bytes, status_at: int, what: str):
        if reply[status_at] not in (0x00,):
            raise ICDError(f"{what} failed, device status {reply[status_at]:#04x}")

    def _query(self, sub: int) -> bytes:
        b = self._block(0x18, 0x09)
        b[0x0D:0x0F] = sub.to_bytes(2, "big")
        self._send(b)
        return self._recv()

    # ---- commands --------------------------------------------------------
    def identify(self) -> dict:
        r = self._query(0x0001)
        self._check(r, 0x0F, "GetTargetIdentifier")
        cstr = lambda b: b.split(b"\0")[0].decode("ascii", "replace")
        return {"model": cstr(r[0x24:0x34]), "id": r[0x54:0x5C].hex()}

    def folders(self) -> list[Folder]:
        r = self._query(0x2000)
        self._check(r, 0x0F, "GetFolderCount")
        n = int.from_bytes(r[0x20:0x22], "big")
        out = []
        for k in range(n):
            e = r[0x24 + k * 0x40: 0x24 + (k + 1) * 0x40]
            out.append(Folder(k + 1, e[2:].split(b"\0")[0].decode("ascii", "replace"),
                              int.from_bytes(e[:2], "big")))
        return out

    def toc(self, folder: int) -> bytes:
        """Raw message table of a folder (index, extents, info records)."""
        r = self._query(0x1000 | folder)
        if r[0] != 0x0F:
            self._check(r, 0x0F, "GetMessageInfoSize")
            raise ICDError("message table: device sent no data phase")
        size = int.from_bytes(r[0x10:0x14], "big")
        data = self._bulk_in(size)
        fin = self._recv()
        self._check(fin, 0x0F, "GetMessageInfo")
        return data

    def messages(self, folder: Folder) -> list[Message]:
        if folder.count == 0:
            return []
        t = self.toc(folder.number)
        msgs = []
        for m in range(1, folder.count + 1):
            ext_idx = struct.unpack_from(">H", t, (m - 1) * 4)[0]
            rec_idx = t[0xA00 + (folder.number - 1) * 100 + (m - 1)]
            extents = []
            i = ext_idx
            while True:
                s, e = struct.unpack_from(">QQ", t, 0xE00 + i * 16)
                extents.append((s, e & ~(1 << 63)))
                if e >> 63 or i > 0xFF:
                    break
                i += 1
            rec = t[0x1E00 + rec_idx * TOC_RECORD: 0x1E00 + (rec_idx + 1) * TOC_RECORD]
            title = rec[0x04:0x106].split(b"\0")[0].decode("shift_jis", "replace")
            codec = struct.unpack_from(">H", rec, 0x182)[0]
            y, mo, d, h, mi, s = struct.unpack_from(">HBBBBB", rec, 0x1C4)
            try:
                when = datetime(y, mo, d, h, mi, s)
            except ValueError:
                when = None
            msgs.append(Message(folder.number, m, title, when, codec, extents))
        folder.messages = msgs
        return msgs

    def read_units(self, folder: int, message: int, first: int, last: int, sink=None) -> bytes:
        """Read 1 KiB units first..last (1-based, inclusive) of a message."""
        size = (last - first + 1) * UNIT
        b = self._block(0x28, 0x11)
        b[0x0E:0x10] = folder.to_bytes(2, "big")
        b[0x10:0x12] = message.to_bytes(2, "big")
        b[0x12:0x14] = bytes(2)
        b[0x14:0x18] = first.to_bytes(4, "big")
        b[0x18:0x1C] = last.to_bytes(4, "big")
        b[0x20:0x28] = size.to_bytes(8, "big")
        self._send(b)
        r = self._recv()
        if r[0] != 0x0F:
            self._check(r, 0x0D, "GetVoiceData")
            raise ICDError("voice data: device sent no data phase")
        data = self._bulk_in(size, sink)
        fin = self._recv()
        self._check(fin, 0x0D, "GetVoiceData")
        return data

    def download(self, msg: Message, out, chunk_units=4096, progress=None):
        """Write the MP3 data of msg to the binary file object out."""
        # Each extent occupies whole units; trim to the exact byte range.
        unit_no = 1
        done = 0
        for s, e in msg.extents:
            n_units = e // UNIT - s // UNIT + 1
            head = s % UNIT
            total = e - s + 1
            written = 0
            u = 0
            while u < n_units:
                k = min(chunk_units, n_units - u)
                data = self.read_units(msg.folder, msg.number, unit_no + u, unit_no + u + k - 1)
                if u == 0:
                    data = data[head:]
                data = data[: total - written]
                out.write(data)
                written += len(data)
                done += len(data)
                u += k
                if progress:
                    progress(done, msg.size)
            unit_no += n_units
