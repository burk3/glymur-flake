import os
import struct

import pytest

from a16_ir_bridge import flash


def entity(eid, name, function):
    return struct.pack(flash._ENTITY, eid, name.encode(), function, 0)


def subdev_intf(iid, major, minor):
    return struct.pack(flash._INTF, iid, flash.MEDIA_INTF_T_V4L_SUBDEV, 0, 0, major, minor)


def link(lid, src, sink, flags):
    return struct.pack(flash._LINK, lid, src, sink, flags)


# The A16's graph with irEmitter.v4l2Flash, reduced to what matters: the two
# sensors, csiphy0 and the flash entity, their sub-device nodes, and the
# ancillary link hm1092 -> ir:flash (v4l2_async_create_ancillary_links()).
ENTITIES = b"".join(
    [
        entity(1, "msm_csiphy0", 0),
        entity(61, "ov02c10 23-0036", 0x00020001),
        entity(63, "hm1092 20-0024", 0x00020001),
        entity(70, "ir:flash", flash.MEDIA_ENT_F_FLASH),
    ]
)
INTERFACES = b"".join([subdev_intf(100, 81, 12), subdev_intf(101, 81, 13), subdev_intf(102, 81, 14)])
LINKS = b"".join(
    [
        link(200, 100, 63, flash.MEDIA_LNK_FL_INTERFACE_LINK),
        link(201, 101, 61, flash.MEDIA_LNK_FL_INTERFACE_LINK),
        link(202, 102, 70, flash.MEDIA_LNK_FL_INTERFACE_LINK),
        link(203, 63, 70, flash.MEDIA_LNK_FL_ANCILLARY_LINK),
        link(204, 1, 2, 0),  # a data link (pads), ignored
    ]
)


def test_layouts_match_uapi():
    # include/uapi/linux/media.h, 64-bit
    assert struct.calcsize(flash._ENTITY) == 96
    assert struct.calcsize(flash._INTF) == 112
    assert struct.calcsize(flash._LINK) == 40
    assert flash.MEDIA_IOC_G_TOPOLOGY == 0xC0487C04
    assert flash.VIDIOC_QUERYCTRL == 0xC0445624


def test_find_flash_from_sensor():
    ents, nodes, anc = flash.parse_topology(ENTITIES, INTERFACES, LINKS)
    assert anc == [(63, 70)]
    assert flash.find_flash(ents, nodes, anc, "hm1092") == ("ir:flash", (81, 14))


def test_no_flash_for_other_sensor():
    ents, nodes, anc = flash.parse_topology(ENTITIES, INTERFACES, LINKS)
    with pytest.raises(flash.FlashError):
        flash.find_flash(ents, nodes, anc, "ov02c10")


def test_find_subdev_skips_media_directory(tmp_path, monkeypatch):
    # /dev/media/by-path/ next to /dev/media0: the directory must not be
    # opened as a media device (MEDIA_IOC_G_TOPOLOGY would fail ENOTTY).
    (tmp_path / "media" / "by-path").mkdir(parents=True)
    (tmp_path / "media0").touch()
    opened = []

    def read_topology(fd):
        opened.append(os.readlink(f"/proc/self/fd/{fd}"))
        return flash.parse_topology(ENTITIES, INTERFACES, LINKS)

    monkeypatch.setattr(flash, "read_topology", read_topology)
    monkeypatch.setattr(flash, "devnode", lambda major, minor: f"/dev/char/{major}:{minor}")
    for pattern in ("media[0-9]*", "media*"):
        opened.clear()
        assert flash.find_flash_subdev("hm1092", str(tmp_path / pattern)) == "/dev/char/81:14"
        assert opened == [str(tmp_path / "media0")]


class FakeSubdev:
    """Records control writes; torch range as leds-qcom-flash reports it for
    two channels and led-max-microamp 100000."""

    def __init__(self):
        self.ctrls = {flash.V4L2_CID_FLASH_LED_MODE: flash.V4L2_FLASH_LED_MODE_NONE}
        self.open_fds = 0

    def open(self, path):
        self.open_fds += 1
        return 3

    def close(self, fd):
        self.open_fds -= 1

    def query(self, fd, cid):
        assert cid == flash.V4L2_CID_FLASH_TORCH_INTENSITY
        return 10000, 100000, 10000

    def set(self, fd, cid, value):
        self.ctrls[cid] = value


class Clock:
    t = 50.0

    def __call__(self):
        return self.t


def test_torch_session_and_cap():
    dev, clock = FakeSubdev(), Clock()
    t = flash.FlashTorch("/dev/v4l-subdev14", 255, 15, lambda m: None, clock=clock, ops=dev)
    t.off()  # known state before on(), as the bridge does
    assert dev.open_fds == 0
    t.on()
    assert dev.ctrls[flash.V4L2_CID_FLASH_LED_MODE] == flash.V4L2_FLASH_LED_MODE_TORCH
    assert dev.ctrls[flash.V4L2_CID_FLASH_TORCH_INTENSITY] == 100000
    assert dev.open_fds == 1  # held for the session
    clock.t += 15.0
    t.tick()
    assert dev.ctrls[flash.V4L2_CID_FLASH_LED_MODE] == flash.V4L2_FLASH_LED_MODE_NONE
    assert dev.open_fds == 0 and not t.lit


def test_intensity_never_above_range_and_on_steps():
    dev = FakeSubdev()
    t = flash.FlashTorch("x", 999, 15, lambda m: None, ops=dev)
    t.on()
    assert dev.ctrls[flash.V4L2_CID_FLASH_TORCH_INTENSITY] == 100000
    t.set(128)
    assert dev.ctrls[flash.V4L2_CID_FLASH_TORCH_INTENSITY] == 50000
    t.set(1)
    assert dev.ctrls[flash.V4L2_CID_FLASH_TORCH_INTENSITY] == 10000
    t.off("session end")


def test_set_ignored_when_off():
    dev = FakeSubdev()
    t = flash.FlashTorch("x", 255, 15, lambda m: None, ops=dev)
    t.set(100)
    assert flash.V4L2_CID_FLASH_TORCH_INTENSITY not in dev.ctrls
