"""SayoDevice O3C screen layers over the pad's vendor HID interface (Linux hidraw).

Format learned from the official Sayo_CLI source and a read-only probe on 2026-11-05:

  read  request : [2][cmd][2][0][layer]              checksum, padded to 64 bytes
  read  reply   : [2][0][58][0][layer][type][55 data bytes][checksum]
  write request : [2][cmd][58][1][layer][type][55 data bytes][checksum]

The main screen is cmd 0x32 (shown while the pad is in use) and the sleep screen is cmd 0x33 (shown
when idle). Layer 1 of the main screen is a text layer; on both screens layers 8 to 15 are empty
(type 0). A text layer's 55 data bytes: x = bytes 7-8, y = bytes 9-10 (little-endian), color =
bytes 11-12 (RGB565, little-endian), text from byte 19 (NUL padded, 35 characters at most).

Safety rails enforced here, not just by convention:
  * only the main (0x32) and sleep (0x33) screen commands can be sent;
  * writes go only to the free layers 8 to 15, and only as a null layer or a text layer;
  * Save, bootloader and every other command are refused. Nothing in this module saves to the pad.
"""
import glob
import os
import select
import time

VID_PID = "00008089:00000009"
SCREENS = {"main": 0x32, "sleep": 0x33}
FREE_LAYERS = tuple(range(8, 16))
TYPE_NULL = 0x00
TYPE_TEXT = 0x04
WRITE_TYPES = (TYPE_NULL, TYPE_TEXT)
DATA_LEN = 55
TEXT_START = 19
TEXT_MAX = 35
TIMEOUT = 1.0


class ScreenError(Exception):
    pass


def find_vendor_node():
    for node in sorted(glob.glob("/sys/class/hidraw/hidraw*")):
        base = os.path.join(node, "device")
        try:
            with open(os.path.join(base, "uevent")) as handle:
                text = handle.read()
            with open(os.path.join(base, "report_descriptor"), "rb") as handle:
                descriptor = handle.read(4)
        except OSError:
            continue
        if VID_PID in text.upper() and descriptor[:3] == b"\x06\x00\xff":
            return "/dev/" + os.path.basename(node)
    return None


def _finish(body):
    body = bytearray(body)
    body.append(sum(body) & 0xFF)
    return bytes(body.ljust(64, b"\x00"))


def _cmd(screen):
    if screen not in SCREENS:
        raise ScreenError("unknown screen %r (use main or sleep)" % (screen,))
    return SCREENS[screen]


def read_packet(screen, layer):
    if not 0 <= layer <= 15:
        raise ScreenError("layer out of range")
    return _finish([2, _cmd(screen), 2, 0, layer])


def write_packet(screen, layer, layer_type, data):
    if layer not in FREE_LAYERS:
        raise ScreenError("refusing to write layer %r: only layers 8 to 15 may be written" % (layer,))
    if layer_type not in WRITE_TYPES:
        raise ScreenError("refusing to write layer type 0x%02X" % layer_type)
    if len(data) != DATA_LEN:
        raise ScreenError("layer data must be exactly %d bytes" % DATA_LEN)
    return _finish([2, _cmd(screen), DATA_LEN + 3, 1, layer, layer_type] + list(data))


def text_layer(template, x, y, text, color=None):
    """Build the 55 data bytes of a text layer from a template (a real text layer's data)."""
    if len(template) != DATA_LEN:
        raise ScreenError("template must be %d bytes" % DATA_LEN)
    if not text or len(text) > TEXT_MAX or not all(32 <= ord(c) <= 126 for c in text):
        raise ScreenError("text must be 1 to %d printable ASCII characters" % TEXT_MAX)
    if not (0 <= x < 160 and 0 <= y < 80):
        raise ScreenError("position outside the 160 x 80 screen")
    data = bytearray(template)
    data[7:9] = x.to_bytes(2, "little")
    data[9:11] = y.to_bytes(2, "little")
    if color is not None:
        data[11:13] = color.to_bytes(2, "little")
    data[TEXT_START:] = bytes(DATA_LEN - TEXT_START)
    data[TEXT_START:TEXT_START + len(text)] = text.encode("ascii")
    return bytes(data)


class Pad:
    def __init__(self, node=None, fd=None):
        if fd is not None:
            self.node, self.fd = "fd:%d" % fd, fd
            return
        node = node or find_vendor_node()
        if not node:
            raise ScreenError("could not find the pad's vendor interface (usage page 0xFF00)")
        self.node = node
        self.fd = os.open(node, os.O_RDWR)

    def close(self):
        os.close(self.fd)

    def _drain(self):
        while select.select([self.fd], [], [], 0)[0]:
            os.read(self.fd, 64)

    def _exchange(self, packet):
        """Send one packet and return its reply. The pad also sends its own unprompted reports (for
        example when the knob turns, report id 0x21); those are skipped, only report id 2 is a reply."""
        self._drain()
        os.write(self.fd, packet)
        deadline = time.monotonic() + TIMEOUT
        while True:
            left = deadline - time.monotonic()
            if left <= 0 or not select.select([self.fd], [], [], left)[0]:
                raise ScreenError("no reply from the pad")
            reply = os.read(self.fd, 64)
            if reply[:1] == b"\x02":
                return reply

    def read_layer(self, screen, layer):
        reply = self._exchange(read_packet(screen, layer))
        if reply[0] != 2 or reply[1] != 0 or reply[4] != layer:
            raise ScreenError("unexpected reply: %s" % reply[:8].hex(" "))
        return reply[5], bytes(reply[6:6 + DATA_LEN])

    def write_layer(self, screen, layer, layer_type, data):
        reply = self._exchange(write_packet(screen, layer, layer_type, data))
        if reply[0] != 2 or reply[1] != 0:
            raise ScreenError("the pad rejected the write: %s" % reply[:8].hex(" "))
        back = self.read_layer(screen, layer)
        if back != (layer_type, bytes(data)):
            raise ScreenError("read-back does not match what was written")
        return back
