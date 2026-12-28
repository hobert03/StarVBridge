import Foundation
import simd

/// Parsed StarV View 64-byte IMU HID frame (reverse-engineered from libsv_hid.so).
struct StarVIMUPacket: Sendable {
    let seq: UInt8
    let flags: UInt8
    let accel: SIMD3<Float>   // m/s^2 (or g-scaled per firmware)
    let gyro: SIMD3<Float>    // rad/s
    let timestampUs: UInt64
}

enum StarVProtocol {
    static let headerByte: UInt8 = 0x42
    static let footerByte: UInt8 = 0xFF
    static let meizuVendorID: UInt16 = 0x2A45

    /// 16-bit byte-sum CRC used by libsv_hid.so (calculate_crc @ 0x41e1c).
    @inline(__always)
    static func calculateCRC(_ bytes: [UInt8], range: Range<Int>) -> (UInt8, UInt8) {
        var sum: UInt32 = 0
        for i in range {
            sum = (sum &+ UInt32(bytes[i])) & 0xFFFF
        }
        return (UInt8((sum >> 8) & 0xFF), UInt8(sum & 0xFF))
    }

    /// sv_hid_set_imu(enable) @ 0x4d9d4 -> 64-byte packet.
    static func buildSetIMUPacket(enable: Bool) -> [UInt8] {
        var pkt = [UInt8](repeating: 0, count: 64)
        pkt[0] = headerByte
        pkt[3] = 0x3E
        pkt[4] = 0x03
        pkt[5] = 0x01
        pkt[6] = enable ? 1 : 0
        pkt[7] = 0x00
        pkt[8] = 0x01
        pkt[63] = footerByte
        let (hi, lo) = calculateCRC(pkt, range: 3..<63)
        pkt[1] = hi
        pkt[2] = lo
        return pkt
    }

    /// sv_hid_open_hid_data(enable) / cmd 0x6d @ 0x68cb4 -> 8-byte packet.
    static func buildOpenHIDDataPacket(enable: Bool) -> [UInt8] {
        var pkt = [UInt8](repeating: 0, count: 8)
        pkt[0] = headerByte
        pkt[3] = 0x06
        pkt[4] = 0x03
        pkt[5] = 0x07
        pkt[6] = enable ? 1 : 0
        pkt[7] = footerByte
        let (hi, lo) = calculateCRC(pkt, range: 3..<7)
        pkt[1] = hi
        pkt[2] = lo
        return pkt
    }

    /// sv_hid_set_imu_frequency(freq) / cmd 0x20 @ 0x69fb0 -> 8-byte packet.
    /// 500 Hz -> code 0x00, 200 Hz -> 0x07, 100 Hz -> 0x08, 50 Hz -> 0x09, 25 Hz -> 0x0A, 12.5 Hz -> 0x0B
    static func buildSetIMUFrequencyPacket(freqHz: Float) -> [UInt8] {
        let code: UInt8
        if freqHz >= 500.0 {
            code = 0x00
        } else if freqHz >= 200.0 {
            code = 0x07
        } else if freqHz >= 100.0 {
            code = 0x08
        } else if freqHz >= 50.0 {
            code = 0x09
        } else if freqHz >= 25.0 {
            code = 0x0A
        } else if freqHz >= 12.5 {
            code = 0x0B
        } else {
            code = 0x00
        }

        var pkt = [UInt8](repeating: 0, count: 8)
        pkt[0] = headerByte
        pkt[3] = 0x06
        pkt[4] = 0x03
        pkt[5] = 0x05
        pkt[6] = code
        pkt[7] = footerByte
        let (hi, lo) = calculateCRC(pkt, range: 3..<7)
        pkt[1] = hi
        pkt[2] = lo
        return pkt
    }

    /// Zero-allocation parser for 64-byte IMU packet (sv_libusb_parse_data @ 0x5c438).
    @inline(__always)
    static func parseIMUPacket(ptr: UnsafePointer<UInt8>, length: Int) -> StarVIMUPacket? {
        guard length >= 40 else { return nil }
        guard ptr[0] == headerByte, ptr[4] == 0x03 else { return nil }
        let cmd = ptr[5]
        guard cmd == 0x02 || cmd == 0x11 else { return nil }

        let seq = ptr[6]
        let flags = ptr[7]
        guard (flags & 0x01) != 0 || ((flags >> 2) & 0x01) != 0 else { return nil }

        let raw = UnsafeRawPointer(ptr)
        let ax = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self)))
        let ay = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 12, as: UInt32.self)))
        let az = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 16, as: UInt32.self)))
        let gx = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 20, as: UInt32.self)))
        let gy = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 24, as: UInt32.self)))
        let gz = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 28, as: UInt32.self)))

        guard ax.isFinite, ay.isFinite, az.isFinite,
              gx.isFinite, gy.isFinite, gz.isFinite else {
            return nil
        }
        // Filter StarV firmware startup sentinel (-1000 deg/s = -17.454 rad/s)
        guard abs(gx) <= 15.0, abs(gy) <= 15.0, abs(gz) <= 15.0 else {
            return nil
        }

        let usec = UInt64(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 32, as: UInt32.self)))
        let sec  = UInt64(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 36, as: UInt32.self)))
        let tsUs = sec &* 1_000_000 &+ usec

        return StarVIMUPacket(
            seq: seq,
            flags: flags,
            accel: SIMD3<Float>(ax, ay, az),
            gyro: SIMD3<Float>(gx, gy, gz),
            timestampUs: tsUs
        )
    }
}
