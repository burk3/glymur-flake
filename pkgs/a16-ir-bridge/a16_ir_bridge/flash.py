"""The IR flood emitter through its V4L2 flash sub-device (torch mode).

With hardware.asus-zenbook-a16.irEmitter.v4l2Flash the DT names the emitter as
the HM1092's flash LED (`flash-leds`), so leds-qcom-flash's V4L2 flash
sub-device ("ir:flash") sits in the CAMSS media graph with an ancillary link
from the sensor. This module finds it from the sensor (MEDIA_IOC_G_TOPOLOGY)
and drives it with the V4L2 flash controls, with the same interface and the
same bounds as emitter.Emitter (the sysfs LED class version):

- brightness is given in LED class units (0..255 = 0..led-max-microamp) and
  mapped onto V4L2_CID_FLASH_TORCH_INTENSITY (microamps, in steps of 5 mA
  per channel), never above the control's maximum (the DT's led-max-microamp);
- on() selects V4L2_FLASH_LED_MODE_TORCH, off() V4L2_FLASH_LED_MODE_NONE;
- the caller's time cap applies as before (tick()).

Kernel behaviour this relies on (drivers/media/v4l2-core/v4l2-flash-led-class.c):
while the sub-device is open, /sys/class/leds/ir:flash is read-only. Closing it
does NOT switch the torch off, and the next open re-applies the cached torch
mode, so a holder that died with the torch on leaves it on until someone sets
LED_MODE to NONE: run `a16-ir-bridge emitter-off` after every session
(ExecStopPost), which does exactly that.
"""

import ctypes
import fcntl
import glob
import os
import struct
import time

from . import v4l2

# include/uapi/linux/v4l2-controls.h
V4L2_CID_FLASH_LED_MODE = 0x009C0901
V4L2_CID_FLASH_TORCH_INTENSITY = 0x009C0908
V4L2_CID_FLASH_FAULT = 0x009C090A
V4L2_FLASH_LED_MODE_NONE = 0
V4L2_FLASH_LED_MODE_TORCH = 2

# include/uapi/linux/media.h
MEDIA_ENT_F_FLASH = 0x00020002
MEDIA_INTF_T_V4L_SUBDEV = 0x00000203
MEDIA_LNK_FL_LINK_TYPE = 0xF << 28
MEDIA_LNK_FL_INTERFACE_LINK = 1 << 28
MEDIA_LNK_FL_ANCILLARY_LINK = 2 << 28

# struct media_v2_topology and its arrays (64-bit layouts)
_TOPO = "QIIQIIQIIQIIQ"
_ENTITY = "I64sII20x"
_INTF = "IIII32xII56x"  # id, intf_type, flags, reserved[9] (36 bytes: 4 + 32), devnode.major/minor, rest of the union
_PAD = "IIII16x"
_LINK = "IIII24x"
assert struct.calcsize(_TOPO) == 72
assert struct.calcsize(_ENTITY) == 96
assert struct.calcsize(_INTF) == 112
assert struct.calcsize(_PAD) == 32
assert struct.calcsize(_LINK) == 40
# _IOWR('|', 0x04, struct media_v2_topology)
MEDIA_IOC_G_TOPOLOGY = (3 << 30) | (72 << 16) | (ord("|") << 8) | 0x04
# _IOWR('V', 36, struct v4l2_queryctrl): id, type, name[32], min, max, step,
# default, flags, reserved[2]
VIDIOC_QUERYCTRL = (3 << 30) | (68 << 16) | (ord("V") << 8) | 36
_QUERYCTRL = "II32siiiiI8x"
assert struct.calcsize(_QUERYCTRL) == 68


class FlashError(Exception):
    pass


def parse_topology(entities, interfaces, links):
    """From the raw arrays of MEDIA_IOC_G_TOPOLOGY: {entity id: (name,
    function)}, {entity id: (major, minor) of its sub-device node}, and
    the ancillary links as (primary entity id, ancillary entity id)."""
    ents = {}
    for i in range(0, len(entities), struct.calcsize(_ENTITY)):
        eid, name, function, _flags = struct.unpack_from(_ENTITY, entities, i)
        ents[eid] = (name.split(b"\0", 1)[0].decode(), function)
    intfs = {}
    for i in range(0, len(interfaces), struct.calcsize(_INTF)):
        iid, itype, _flags, _r, major, minor = struct.unpack_from(_INTF, interfaces, i)
        if itype == MEDIA_INTF_T_V4L_SUBDEV:
            intfs[iid] = (major, minor)
    nodes, ancillary = {}, []
    for i in range(0, len(links), struct.calcsize(_LINK)):
        _lid, src, sink, flags = struct.unpack_from(_LINK, links, i)
        kind = flags & MEDIA_LNK_FL_LINK_TYPE
        if kind == MEDIA_LNK_FL_INTERFACE_LINK and src in intfs:
            nodes[sink] = intfs[src]
        elif kind == MEDIA_LNK_FL_ANCILLARY_LINK:
            ancillary.append((src, sink))
    return ents, nodes, ancillary


def find_flash(ents, nodes, ancillary, sensor_prefix):
    """(name, (major, minor)) of the flash entity linked to the sensor."""
    for primary, anc in ancillary:
        pname = ents.get(primary, ("", 0))[0]
        name, function = ents.get(anc, ("", 0))
        if pname.startswith(sensor_prefix) and function == MEDIA_ENT_F_FLASH:
            if anc not in nodes:
                raise FlashError(f"flash entity {name!r} has no sub-device node")
            return name, nodes[anc]
    raise FlashError(f"no flash entity linked to a sensor named {sensor_prefix}* (is irEmitter.v4l2Flash on?)")


def read_topology(media_fd):
    topo = bytearray(72)
    fcntl.ioctl(media_fd, MEDIA_IOC_G_TOPOLOGY, topo)
    _ver, ne, _r1, _pe, ni, _r2, _pi, np, _r3, _pp, nl, _r4, _pl = struct.unpack(_TOPO, topo)
    bufs = [bytearray(n * struct.calcsize(f)) for n, f in ((ne, _ENTITY), (ni, _INTF), (np, _PAD), (nl, _LINK))]
    ptrs = [ctypes.addressof((ctypes.c_char * max(1, len(b))).from_buffer(b)) if b else 0 for b in bufs]
    struct.pack_into(_TOPO, topo, 0, 0, ne, 0, ptrs[0], ni, 0, ptrs[1], np, 0, ptrs[2], nl, 0, ptrs[3])
    fcntl.ioctl(media_fd, MEDIA_IOC_G_TOPOLOGY, topo)
    return parse_topology(bytes(bufs[0]), bytes(bufs[1]), bytes(bufs[3]))


def devnode(major, minor):
    """/dev path of a character device, from its uevent."""
    with open(f"/sys/dev/char/{major}:{minor}/uevent") as f:
        for line in f:
            k, _, v = line.strip().partition("=")
            if k == "DEVNAME":
                return "/dev/" + v
    raise FlashError(f"no DEVNAME for char device {major}:{minor}")


def find_flash_subdev(sensor_prefix="hm1092", media_glob="/dev/media[0-9]*"):
    """The /dev/v4l-subdevN of the flash LED linked to the sensor."""
    for media in sorted(glob.glob(media_glob)):
        # udev's /dev/media/by-path/ is a directory: opening it works, the
        # topology ioctl then fails with ENOTTY.
        if os.path.isdir(media):
            continue
        fd = os.open(media, os.O_RDONLY | os.O_CLOEXEC)
        try:
            ents, nodes, anc = read_topology(fd)
        finally:
            os.close(fd)
        if not any(n.startswith(sensor_prefix) for n, _ in ents.values()):
            continue
        _name, (major, minor) = find_flash(ents, nodes, anc, sensor_prefix)
        return devnode(major, minor)
    raise FlashError(f"no media device with a sensor named {sensor_prefix}*")


def query_ctrl(fd, cid):
    buf = bytearray(struct.pack(_QUERYCTRL, cid, 0, b"", 0, 0, 0, 0, 0))
    fcntl.ioctl(fd, VIDIOC_QUERYCTRL, buf)
    _id, _type, _name, lo, hi, step, _default, _flags = struct.unpack(_QUERYCTRL, buf)
    return lo, hi, step


class FlashTorch:
    """emitter.Emitter's interface on the V4L2 flash sub-device. Keeps the
    sub-device open from on() to off(), which also locks the LED class sysfs
    against other writers for the session."""

    LED_FULL = 255

    def __init__(self, path, brightness, max_seconds, log, clock=time.monotonic, ops=None):
        self.path = path
        self.brightness = brightness
        self.max_seconds = max_seconds
        self.log = log
        self.clock = clock
        self.ops = ops or _Ioctls()
        self.fd = None
        self.on_since = None
        self.top = self.LED_FULL
        self.value = 0
        self.range = None

    def _intensity(self, brightness):
        lo, hi, step = self.range
        ua = brightness * hi // self.LED_FULL
        ua -= (ua - lo) % step if ua >= lo else 0
        return max(lo, min(hi, ua))

    def on(self):
        if self.fd is None:
            self.fd = self.ops.open(self.path)
        self.range = self.ops.query(self.fd, V4L2_CID_FLASH_TORCH_INTENSITY)
        value = max(0, min(self.brightness, self.top))
        if value == 0:
            return
        self.ops.set(self.fd, V4L2_CID_FLASH_TORCH_INTENSITY, self._intensity(value))
        self.ops.set(self.fd, V4L2_CID_FLASH_LED_MODE, V4L2_FLASH_LED_MODE_TORCH)
        self.value = value
        self.on_since = self.clock()
        self.log(f"IR emitter on ({self.path}, torch {self._intensity(value)} uA, cap {self.max_seconds:g} s)")

    @property
    def lit(self):
        return self.on_since is not None

    def set(self, value):
        if not self.lit:
            return
        value = max(1, min(int(value), self.brightness, self.top))
        if value != self.value:
            self.ops.set(self.fd, V4L2_CID_FLASH_TORCH_INTENSITY, self._intensity(value))
            self.value = value

    def tick(self):
        if self.on_since is not None and self.clock() - self.on_since >= self.max_seconds:
            self.off(f"emitter cap ({self.max_seconds:g} s); going on with ambient light")

    def off(self, why=None):
        """LED_MODE NONE, then close: the sub-device is held only from on()
        to off(). Idempotent; also the "known state" call before on()."""
        try:
            fd = self.fd if self.fd is not None else self.ops.open(self.path)
            self.fd = None
            try:
                self.ops.set(fd, V4L2_CID_FLASH_LED_MODE, V4L2_FLASH_LED_MODE_NONE)
            finally:
                self.ops.close(fd)
        except OSError as e:
            self.log(f"IR emitter off failed: {e}")
            return
        self.value = 0
        if self.on_since is not None:
            self.log(f"IR emitter off after {self.clock() - self.on_since:.1f} s" + (f" ({why})" if why else ""))
        self.on_since = None

    def close(self):
        if self.fd is not None:
            self.ops.close(self.fd)
            self.fd = None


class _Ioctls:
    def open(self, path):
        return os.open(path, os.O_RDWR | os.O_CLOEXEC)

    def close(self, fd):
        os.close(fd)

    def query(self, fd, cid):
        return query_ctrl(fd, cid)

    def set(self, fd, cid, value):
        v4l2.set_ctrl(fd, cid, value)


def emitter_off(path, log):
    """Switch the torch off whatever state a previous holder left it in
    (ExecStopPost). Opening re-applies a cached torch mode for an instant;
    LED_MODE NONE follows immediately."""
    fd = os.open(path, os.O_RDWR | os.O_CLOEXEC)
    try:
        v4l2.set_ctrl(fd, V4L2_CID_FLASH_LED_MODE, V4L2_FLASH_LED_MODE_NONE)
    finally:
        os.close(fd)
    log(f"IR emitter off ({path})")
