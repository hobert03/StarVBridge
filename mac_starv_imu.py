#!/usr/bin/env python3
"""
macOS native USB HID + IMU reader for Meizu StarV View AR glasses.
Protocol reverse-engineered from libsv_hid.so.

Requirements on macOS:
    brew install libusb
    pip3 install pyusb
"""

from __future__ import annotations

import argparse
import math
import struct
import sys
import time

import os

try:
    import usb.core
    import usb.util
    import usb.backend.libusb1
except ImportError:
    print("Missing pyusb. Run: brew install libusb && pip3 install pyusb")
    sys.exit(1)


def get_libusb_backend():
    candidates = [
        "/opt/homebrew/lib/libusb-1.0.dylib",
        "/usr/local/lib/libusb-1.0.dylib",
    ]
    for path in candidates:
        if os.path.exists(path):
            backend = usb.backend.libusb1.get_backend(find_library=lambda _: path)
            if backend is not None:
                return backend
    return usb.backend.libusb1.get_backend()


def calc_crc(payload: bytes) -> tuple[int, int]:
    """16-bit byte-sum CRC used by libsv_hid.so (calculate_crc @ 0x41e1c)."""
    s = sum(payload) & 0xFFFF
    return (s >> 8) & 0xFF, s & 0xFF


def build_set_imu_pkt(enable: bool) -> bytes:
    """sv_hid_set_imu(enable) @ 0x4d9d4 -> 64-byte packet."""
    pkt = bytearray(64)
    pkt[0] = 0x42
    pkt[3] = 0x3E
    pkt[4] = 0x03
    pkt[5] = 0x01
    pkt[6] = 1 if enable else 0
    pkt[7] = 0x00
    pkt[8] = 0x01
    pkt[63] = 0xFF
    hi, lo = calc_crc(pkt[3:63])
    pkt[1] = hi
    pkt[2] = lo
    return bytes(pkt)


def build_open_hid_data_pkt(enable: bool) -> bytes:
    """sv_hid_open_hid_data(enable) / cmd 0x6d @ 0x68cb4 -> 8-byte packet."""
    pkt = bytearray(8)
    pkt[0] = 0x42
    pkt[3] = 0x06
    pkt[4] = 0x03
    pkt[5] = 0x07
    pkt[6] = 1 if enable else 0
    pkt[7] = 0xFF
    hi, lo = calc_crc(pkt[3:7])
    pkt[1] = hi
    pkt[2] = lo
    return bytes(pkt)


def build_set_imu_freq_pkt(freq_hz: float) -> bytes:
    """sv_hid_set_imu_frequency(freq) / cmd 0x20 @ 0x69fb0 -> 8-byte packet."""
    if freq_hz >= 500.0:
        code = 0x00
    elif freq_hz >= 200.0:
        code = 0x07
    elif freq_hz >= 100.0:
        code = 0x08
    elif freq_hz >= 50.0:
        code = 0x09
    elif freq_hz >= 25.0:
        code = 0x0A
    elif freq_hz >= 12.5:
        code = 0x0B
    else:
        code = 0x00

    pkt = bytearray(8)
    pkt[0] = 0x42
    pkt[3] = 0x06
    pkt[4] = 0x03
    pkt[5] = 0x05
    pkt[6] = code
    pkt[7] = 0xFF
    hi, lo = calc_crc(pkt[3:7])
    pkt[1] = hi
    pkt[2] = lo
    return bytes(pkt)


def list_usb_devices():
    devs = list(usb.core.find(find_all=True, backend=get_libusb_backend()))
    print(f"Found {len(devs)} USB device(s):")
    for d in devs:
        try:
            mfg = usb.util.get_string(d, d.iManufacturer) or ""
        except Exception:
            mfg = ""
        try:
            prod = usb.util.get_string(d, d.iProduct) or ""
        except Exception:
            prod = ""
        print(f"  VID=0x{d.idVendor:04x} PID=0x{d.idProduct:04x}  {mfg} {prod}".strip())


def find_starv_device(vid: int | None, pid: int | None):
    backend = get_libusb_backend()
    if vid is not None and pid is not None:
        return usb.core.find(idVendor=vid, idProduct=pid, backend=backend)
    # Try matching Meizu / StarV / MYVU in USB string descriptors
    for d in usb.core.find(find_all=True, backend=backend):
        try:
            prod = (usb.util.get_string(d, d.iProduct) or "").lower()
            mfg = (usb.util.get_string(d, d.iManufacturer) or "").lower()
            if any(k in prod or k in mfg for k in ("starv", "meizu", "myvu", "xr", "ar")):
                return d
        except Exception:
            continue
    return None


def parse_imu_packet(data: bytes):
    """
    Parse 64-byte IMU packet (sv_libusb_parse_data @ 0x5c438 + sv_libusb_receive_data @ 0x611d4).
    Header: data[0]==0x42, data[4]==0x03, data[5] in (0x02, 0x11).
    """
    if len(data) < 40 or data[0] != 0x42 or data[4] != 0x03 or data[5] not in (0x02, 0x11):
        return None
    seq = data[6]
    flags = data[7]
    if (flags & 0x01) == 0 and ((flags >> 2) & 0x01) == 0:
        return None
    ax, ay, az, gx, gy, gz = struct.unpack_from("<6f", data, 8)
    usec, sec = struct.unpack_from("<2I", data, 32)
    ts_us = sec * 1_000_000 + usec
    return {
        "seq": seq,
        "flags": flags,
        "accel": (ax, ay, az),
        "gyro": (gx, gy, gz),
        "ts_us": ts_us,
    }


class Madgwick6DoF:
    """Lightweight 6-axis IMU fusion for 3 DoF (Yaw/Pitch/Roll) orientation."""

    def __init__(self, beta: float = 0.08):
        self.beta = beta
        self.q = [1.0, 0.0, 0.0, 0.0]

    def update(self, gx: float, gy: float, gz: float, ax: float, ay: float, az: float, dt: float):
        if dt <= 0.0 or dt > 0.5:
            return
        q0, q1, q2, q3 = self.q
        q_dot1 = 0.5 * (-q1 * gx - q2 * gy - q3 * gz)
        q_dot2 = 0.5 * (q0 * gx + q2 * gz - q3 * gy)
        q_dot3 = 0.5 * (q0 * gy - q1 * gz + q3 * gx)
        q_dot4 = 0.5 * (q0 * gz + q1 * gy - q2 * gx)

        norm = math.sqrt(ax * ax + ay * ay + az * az)
        if norm > 1e-6:
            ax, ay, az = ax / norm, ay / norm, az / norm
            _2q0, _2q1, _2q2, _2q3 = 2.0 * q0, 2.0 * q1, 2.0 * q2, 2.0 * q3
            _4q0, _4q1, _4q2 = 4.0 * q0, 4.0 * q1, 4.0 * q2
            _8q1, _8q2 = 8.0 * q1, 8.0 * q2
            q0q0, q1q1, q2q2, q3q3 = q0 * q0, q1 * q1, q2 * q2, q3 * q3

            s0 = _4q0 * q2q2 + _2q2 * ax + _4q0 * q1q1 - _2q1 * ay
            s1 = _4q1 * q3q3 - _2q3 * ax + 4.0 * q0q0 * q1 - _2q0 * ay - _4q1 + _8q1 * q1q1 + _8q1 * q2q2 + _4q1 * az
            s2 = 4.0 * q0q0 * q2 + _2q0 * ax + _4q2 * q3q3 - _2q3 * ay - _4q2 + _8q2 * q1q1 + _8q2 * q2q2 + _4q2 * az
            s3 = 4.0 * q1q1 * q3 - _2q1 * ax + 4.0 * q2q2 * q3 - _2q2 * ay

            s_norm = math.sqrt(s0 * s0 + s1 * s1 + s2 * s2 + s3 * s3)
            if s_norm > 1e-9:
                s0, s1, s2, s3 = s0 / s_norm, s1 / s_norm, s2 / s_norm, s3 / s_norm
                q_dot1 -= self.beta * s0
                q_dot2 -= self.beta * s1
                q_dot3 -= self.beta * s2
                q_dot4 -= self.beta * s3

        q0 += q_dot1 * dt
        q1 += q_dot2 * dt
        q2 += q_dot3 * dt
        q3 += q_dot4 * dt
        inv = 1.0 / math.sqrt(q0 * q0 + q1 * q1 + q2 * q2 + q3 * q3)
        self.q = [q0 * inv, q1 * inv, q2 * inv, q3 * inv]

    def euler_deg(self) -> tuple[float, float, float]:
        q0, q1, q2, q3 = self.q
        roll = math.degrees(math.atan2(2.0 * (q0 * q1 + q2 * q3), 1.0 - 2.0 * (q1 * q1 + q2 * q2)))
        sinp = max(-1.0, min(1.0, 2.0 * (q0 * q2 - q3 * q1)))
        pitch = math.degrees(math.asin(sinp))
        yaw = math.degrees(math.atan2(2.0 * (q0 * q3 + q1 * q2), 1.0 - 2.0 * (q2 * q2 + q3 * q3)))
        return yaw, pitch, roll


def main():
    import socket
    import threading

    parser = argparse.ArgumentParser(description="StarV View macOS 3DoF IMU reader")
    parser.add_argument("--vid", type=lambda x: int(x, 0), help="USB Vendor ID (e.g. 0x2a45)")
    parser.add_argument("--pid", type=lambda x: int(x, 0), help="USB Product ID (e.g. 0x1234)")
    parser.add_argument("--freq", type=float, default=100.0, help="IMU frequency in Hz (default: 100)")
    parser.add_argument("--udp-port", type=int, default=29555, help="UDP port to stream quaternions (default: 29555, 0 to disable)")
    parser.add_argument("--list", action="store_true", help="List all USB devices and exit")
    args = parser.parse_args()

    if args.list:
        list_usb_devices()
        return

    dev = find_starv_device(args.vid, args.pid)
    if dev is None:
        print("StarV View USB device not found. Run with --list to inspect VID/PID, then pass --vid 0xXXXX --pid 0xYYYY.")
        list_usb_devices()
        sys.exit(1)

    print(f"Opened USB device: VID=0x{dev.idVendor:04x} PID=0x{dev.idProduct:04x}")
    cfg = dev.get_active_configuration()
    num_ifaces = cfg.bNumInterfaces
    print(f"bNumInterfaces = {num_ifaces}")

    # Inspect all interfaces & endpoints
    iface_eps = {}
    for intf in cfg:
        eps = [(ep.bEndpointAddress, ep.bmAttributes & 0x3, ep.wMaxPacketSize) for ep in intf]
        iface_eps[intf.bInterfaceNumber] = eps
        ep_str = ", ".join(f"0x{addr:02x}({'IN' if addr & 0x80 else 'OUT'},sz={sz})" for addr, _, sz in eps)
        print(f"  Interface {intf.bInterfaceNumber} (class=0x{intf.bInterfaceClass:02x}): {ep_str}")

    # Match create_device() logic in libsv_hid.so:
    # >= 2 interfaces -> claim 3 and 4, OUT EP 0x03; < 2 -> claim 0, OUT EP 0x01
    target_ifaces = [3, 4] if num_ifaces >= 2 else [0]
    ep_out = 0x03 if num_ifaces >= 2 else 0x01

    # Collect all IN endpoints on claimed interfaces (e.g. 0x83 on IF3, 0x85 on IF4)
    in_endpoints = []
    for ifn in target_ifaces:
        for addr, _, sz in iface_eps.get(ifn, []):
            if addr & 0x80:
                in_endpoints.append((ifn, addr, sz))
    if not in_endpoints:
        in_endpoints = [(target_ifaces[0], 0x81, 64)]

    print(f"Using ep_out=0x{ep_out:02x}, ep_in={[f'0x{a:02x}' for _, a, _ in in_endpoints]}")

    for iface_num in target_ifaces:
        if iface_num < num_ifaces:
            try:
                if dev.is_kernel_driver_active(iface_num):
                    dev.detach_kernel_driver(iface_num)
            except (usb.core.USBError, NotImplementedError):
                pass
            try:
                usb.util.claim_interface(dev, iface_num)
                print(f"Claimed interface {iface_num}")
            except usb.core.USBError as e:
                print(f"Warning: could not claim interface {iface_num}: {e}")

    for ep in [ep_out] + [a for _, a, _ in in_endpoints]:
        try: dev.clear_halt(ep)
        except Exception: pass

    # Send IMU enable + open HID data + frequency
    for label, pkt in [
        ("set_imu(1)", build_set_imu_pkt(True)),
        ("open_hid_data(1)", build_open_hid_data_pkt(True)),
        (f"set_imu_frequency({args.freq})", build_set_imu_freq_pkt(args.freq)),
    ]:
        try:
            written = dev.write(ep_out, pkt, timeout=2000)
            print(f"Sent {label} ({written} bytes) -> EP 0x{ep_out:02x}")
        except usb.core.USBError as e:
            print(f"Failed sending {label} to EP 0x{ep_out:02x}: {e}")
            sys.exit(1)

    udp_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM) if args.udp_port > 0 else None
    if udp_sock:
        print(f"Streaming 3DoF quaternions to UDP 127.0.0.1:{args.udp_port}")

    stop_event = threading.Event()
    print_lock = threading.Lock()

    def reader_loop(ep_addr: int, pkt_sz: int):
        raw_printed = 0
        ahrs = Madgwick6DoF()
        last_ts = None
        count = 0
        calib_samples = []
        bias = [0.0, 0.0, 0.0]
        calibrated = False

        while not stop_event.is_set():
            try:
                raw = bytes(dev.read(ep_addr, pkt_sz, timeout=500))
                parsed = parse_imu_packet(raw)
                if parsed:
                    ax, ay, az = parsed["accel"]
                    gx, gy, gz = parsed["gyro"]
                    # Filter startup sentinel (-1000 deg/s = -17.454 rad/s)
                    if abs(gx) > 15.0 or abs(gy) > 15.0 or abs(gz) > 15.0:
                        continue
                    ts = parsed["ts_us"]

                    if not calibrated:
                        if gx * gx + gy * gy + gz * gz < 0.06:
                            calib_samples.append((gx, gy, gz))
                            if len(calib_samples) >= 40:
                                n = len(calib_samples)
                                bias = [
                                    sum(s[0] for s in calib_samples) / n,
                                    sum(s[1] for s in calib_samples) / n,
                                    sum(s[2] for s in calib_samples) / n,
                                ]
                                calibrated = True
                                with print_lock:
                                    print(f"[EP 0x{ep_addr:02x}] Gyro bias calibrated: ({bias[0]:+.4f}, {bias[1]:+.4f}, {bias[2]:+.4f})")
                        else:
                            calib_samples.clear()

                    gx -= bias[0]
                    gy -= bias[1]
                    gz -= bias[2]

                    if last_ts is not None:
                        dt = (ts - last_ts) / 1_000_000.0
                        ahrs.update(gx, gy, gz, ax, ay, az, dt)
                    last_ts = ts

                    if udp_sock:
                        q0, q1, q2, q3 = ahrs.q
                        udp_sock.sendto(struct.pack("<4f", q0, q1, q2, q3), ("127.0.0.1", args.udp_port))

                    count += 1
                    if count % 25 == 0:
                        yaw, pitch, roll = ahrs.euler_deg()
                        with print_lock:
                            print(
                                f"[EP 0x{ep_addr:02x}] seq={parsed['seq']:3d} | "
                                f"YPR=({yaw:+7.2f}, {pitch:+7.2f}, {roll:+7.2f}) deg"
                            )
                elif raw_printed < 5:
                    raw_printed += 1
                    with print_lock:
                        print(f"[EP 0x{ep_addr:02x}] raw({len(raw)}): {raw[:40].hex(' ')}")
            except usb.core.USBTimeoutError:
                continue
            except usb.core.USBError as e:
                if not stop_event.is_set():
                    with print_lock:
                        print(f"[EP 0x{ep_addr:02x}] USBError: {e}")
                break

    print("Streaming IMU packets (Ctrl+C to stop)...")
    threads = [
        threading.Thread(target=reader_loop, args=(addr, sz), daemon=True)
        for _, addr, sz in in_endpoints
    ]
    for t in threads:
        t.start()

    try:
        while any(t.is_alive() for t in threads):
            time.sleep(0.2)
    except KeyboardInterrupt:
        print("\nStopping IMU stream...")
        stop_event.set()
        for t in threads:
            t.join(timeout=1.0)
        try:
            dev.write(ep_out, build_open_hid_data_pkt(False), timeout=1000)
            dev.write(ep_out, build_set_imu_pkt(False), timeout=1000)
        except Exception:
            pass
        for iface_num in target_ifaces:
            try:
                usb.util.release_interface(dev, iface_num)
            except Exception:
                pass


if __name__ == "__main__":
    main()
