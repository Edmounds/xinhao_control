"""USBTMC transport for the DS1000Z USB device. Requires libusb-1.0 only."""
import ctypes as c
import ctypes.util
from contextlib import contextmanager, ExitStack
from pathlib import Path
import struct
import time


def _library():
    paths = [c.util.find_library("usb-1.0"), "/opt/homebrew/lib/libusb-1.0.dylib",
             "/usr/local/lib/libusb-1.0.dylib"]
    path = next((p for p in paths if p and (not p.startswith("/") or Path(p).exists())), None)
    if not path:
        raise OSError("找不到 libusb-1.0。macOS 可用 brew install libusb 安装。")
    lib = c.CDLL(path)
    ptr, byte, word = c.c_void_p, c.c_uint8, c.c_uint16

    def bind(name, result, *args):
        fn = getattr(lib, "libusb_" + name)
        fn.argtypes, fn.restype = args, result
        setattr(lib, name, fn)

    bind("error_name", c.c_char_p, c.c_int)
    bind("init", c.c_int, c.POINTER(ptr))
    bind("exit", None, ptr)
    bind("get_device_list", c.c_ssize_t, ptr, c.POINTER(c.POINTER(ptr)))
    bind("free_device_list", None, c.POINTER(ptr), c.c_int)
    bind("get_device_descriptor", c.c_int, ptr, ptr)
    bind("open", c.c_int, ptr, c.POINTER(ptr))
    bind("close", None, ptr)
    bind("control_transfer", c.c_int, ptr, byte, byte, word, word, ptr, word, c.c_uint)
    bind("claim_interface", c.c_int, ptr, c.c_int)
    bind("release_interface", c.c_int, ptr, c.c_int)
    bind("bulk_transfer", c.c_int, ptr, byte, ptr, c.c_int, c.POINTER(c.c_int), c.c_uint)
    return lib


def _check(lib, code, action):
    if code < 0:
        raise OSError(f"{action}: {lib.error_name(code).decode()}")
    return code


def _endpoints(config):
    """Parse the wire-format USB configuration, ignoring interrupt endpoints."""
    if len(config) < 9 or int.from_bytes(config[2:4], "little") != len(config):
        raise ValueError("USB 配置描述符不完整")
    endpoints = {}
    offset = 0
    interface = None
    while offset < len(config):
        length = config[offset]
        if length < 2 or offset + length > len(config):
            raise ValueError("USB 描述符长度异常")
        d = config[offset:offset + length]
        if d[1] == 4 and length >= 9:
            interface = d[2] if d[3] == 0 and d[5:7] == b"\xfe\x03" else None
        elif d[1] == 5 and length >= 7 and interface is not None and d[3] & 3 == 2:
            endpoints.setdefault(interface, {})[bool(d[2] & 128)] = d[2]
        offset += length
    pairs = [(i, ep[True], ep[False]) for i, ep in endpoints.items() if len(ep) == 2]
    if len(pairs) != 1:
        raise OSError("未找到唯一 USBTMC 接口，检查 Utility → 接口设置 → USB 设备 → 计算机")
    return pairs[0]


@contextmanager
def connect():
    """Claim exactly one matching instrument. Never reset or detach another driver."""
    lib = _library()
    with ExitStack() as stack:
        ctx, handle = c.c_void_p(), c.c_void_p()
        devices = c.POINTER(c.c_void_p)()
        _check(lib, lib.init(c.byref(ctx)), "libusb 初始化")
        stack.callback(lib.exit, ctx)
        count = _check(lib, lib.get_device_list(ctx, c.byref(devices)), "USB 枚举")
        stack.callback(lib.free_device_list, devices, 1)
        matches = []
        for i in range(count):
            descriptor = c.create_string_buffer(18)
            if lib.get_device_descriptor(devices[i], descriptor) == 0:
                if struct.unpack_from("=HH", descriptor, 8) == (0x1AB1, 0x04CE):
                    matches.append(devices[i])
        if not matches:
            raise OSError("未发现 RIGOL 1ab1:04ce。用 ioreg -p IOUSB -w0 检查接线、配件授权和沙盒 USB 权限。")
        if len(matches) != 1:
            raise OSError("检测到多台 DS1000Z，请只保留目标示波器的 USB 连接")
        _check(lib, lib.open(matches[0], c.byref(handle)), "打开 RIGOL")
        stack.callback(lib.close, handle)
        # Standard GET_DESCRIPTOR for configuration 0, without changing it.
        config = c.create_string_buffer(1024)
        size = _check(lib, lib.control_transfer(handle, 0x80, 6, 0x0200, 0, config,
                                               len(config), 2000), "读取 USB 配置")
        interface, ep_in, ep_out = _endpoints(config.raw[:size])
        _check(lib, lib.claim_interface(handle, interface), "占用 USBTMC 接口")
        stack.callback(lib.release_interface, handle, interface)

        def bulk(ep, buf, size):
            count = c.c_int()
            _check(lib, lib.bulk_transfer(handle, ep, buf, size, c.byref(count), 4000),
                   f"USB 端点 0x{ep:02x}")
            return count.value

        def send(data):
            if bulk(ep_out, data, len(data)) != len(data):
                raise OSError("USB 写入不完整")

        buffer = c.create_string_buffer(8192 + 512)

        def receive():
            n = bulk(ep_in, buffer, len(buffer))
            return buffer[:n]

        yield USBTMC(send, receive)


class USBTMC:
    def __init__(self, send, receive):
        self.send, self.receive = send, receive
        self.tag = 0

    def _header(self, kind, size):
        self.tag = self.tag % 255 + 1
        return struct.pack("<BBBBIB3x", kind, self.tag, self.tag ^ 255, 0, size, int(kind == 1))

    def write(self, command):
        if any(x in command for x in "\r\n;"):
            raise ValueError("一次仅允许一条 SCPI 命令")
        data = (command + "\n").encode("ascii")
        self.send(self._header(1, len(data)) + data + bytes(-len(data) % 4))

    def _read(self, command, delay=0):
        self.write(command)
        screen = command.startswith(":DISP:DATA?")
        if delay:
            time.sleep(delay)
        request = 8192 if "DATA?" in command else 1024
        limit = 1_200_000 if screen else 16_384
        deadline = time.monotonic() + (20 if screen else 6)
        reply = bytearray()
        suspect = False
        while time.monotonic() < deadline:
            self.send(self._header(2, request))
            # A full transfer can end in a zero-length packet. On the tested Mac,
            # libusb also returns short 64-byte fragments within a single message.
            frame = bytearray(self.receive() or self.receive())
            if len(frame) < 12 or frame[:3] != bytes([2, self.tag, self.tag ^ 255]):
                raise OSError(f"{command} 返回了异常 USBTMC 帧头")
            size, flags = struct.unpack_from("<IB", frame, 4)
            if not 0 < size <= request or len(reply) + size > limit:
                raise OSError(f"{command} 返回了异常长度 {size}")
            # DS1104Z Plus 00.04.05.SP2: a premature IN request can yield a
            # 500-byte first payload and corrupt both traces and bitmaps while
            # preserving the total byte count. Drain to EOM before any retry.
            if not reply and delay and size == 500 and not flags & 1:
                suspect = True
            while len(frame) < 12 + size:
                chunk = self.receive()
                if not chunk or time.monotonic() > deadline:
                    raise OSError(f"{command} 的 USBTMC 数据不完整")
                frame.extend(chunk)
            reply.extend(frame[12:12 + size])
            if flags & 1:
                return bytes(reply), suspect
        raise TimeoutError(f"{command} 未收到 USBTMC 结束标记")

    def query(self, command):
        data, _ = self._read(command)
        return data.decode("ascii").strip()

    def block(self, command):
        delay = 0.6 if command.startswith(":DISP:DATA?") else 0.15
        for wait in (delay, 2 * delay):
            data, suspect = self._read(command, wait)
            if not suspect:
                return parse_block(data)
        raise OSError(f"{command} 连续两次收到可疑的 500 字节首帧，未导出数据")


def parse_block(reply):
    """SCPI definite-length block. A final LF may also be a real sample."""
    if len(reply) < 2 or reply[0] != ord("#") or not 49 <= reply[1] <= 57:
        raise ValueError("缺少 SCPI 二进制块头")
    start = 2 + int(reply[1:2])
    if len(reply) < start or not reply[2:start].isdigit():
        raise ValueError("SCPI 二进制块长度无效")
    end = start + int(reply[2:start])
    if end > len(reply) or reply[end:] not in (b"", b"\n", b"\r\n"):
        raise ValueError("SCPI 二进制块长度与实收数据不符")
    return reply[start:end]
