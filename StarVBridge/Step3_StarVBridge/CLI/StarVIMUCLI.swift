import Foundation
import Darwin
import simd

/// Standalone Swift 500Hz USB IMU CLI for Meizu / MYVU StarV View AR Glasses.
/// Direct native Swift replacement for `mac_starv_imu.py` (zero Python, zero libusb).
///
/// Usage:
///   starv-imu [--list] [--vid 0x2a45] [--pid 0x2050] [--freq 500] [--udp-port 29555]
@main
struct StarVIMUCLI {
    struct CLIArgs {
        var listOnly = false
        var vid: UInt16 = 0
        var pid: UInt16 = 0
        var freq: IMUTargetFrequency = .hz500
        var udpPort: UInt16 = IMUMapping.udpPort
    }

    static func parseArgs() -> CLIArgs {
        var out = CLIArgs()
        let args = CommandLine.arguments
        var i = 1
        while i < args.count {
            switch args[i] {
            case "--list", "-l":
                out.listOnly = true
            case "--vid":
                if i + 1 < args.count {
                    i += 1
                    let s = args[i].lowercased().replacingOccurrences(of: "0x", with: "")
                    out.vid = UInt16(s, radix: args[i].lowercased().hasPrefix("0x") ? 16 : 10) ?? 0
                }
            case "--pid":
                if i + 1 < args.count {
                    i += 1
                    let s = args[i].lowercased().replacingOccurrences(of: "0x", with: "")
                    out.pid = UInt16(s, radix: args[i].lowercased().hasPrefix("0x") ? 16 : 10) ?? 0
                }
            case "--freq":
                if i + 1 < args.count {
                    i += 1
                    let f = Int(Double(args[i]) ?? 500)
                    if f >= 500 { out.freq = .hz500 }
                    else if f >= 200 { out.freq = .hz200 }
                    else { out.freq = .hz100 }
                }
            case "--udp-port":
                if i + 1 < args.count {
                    i += 1
                    out.udpPort = UInt16(Int(args[i]) ?? 29555)
                }
            case "--help", "-h":
                print("""
                StarV View Native Swift 500Hz IMU CLI (replaces mac_starv_imu.py)
                Usage: starv-imu [options]
                  --list              List all attached USB devices and exit
                  --vid 0xXXXX        Filter USB Vendor ID (default: auto 0x2A45 / StarV)
                  --pid 0xYYYY        Filter USB Product ID (default: any)
                  --freq 500|200|100  Target IMU sampling frequency in Hz (default: 500)
                  --udp-port PORT     Stream (w,x,y,z) float32 quaternions to 127.0.0.1:PORT (0 to disable, default: 29555)
                """)
                exit(0)
            default:
                break
            }
            i += 1
        }
        return out
    }

    static func main() {
        let cfg = parseArgs()

        if cfg.listOnly {
            print("Attached USB devices (IOKit):")
            print(StarVNativeIMU.listUSBDevices(), terminator: "")
            exit(0)
        }

        var udpFD: Int32 = -1
        var udpAddr = sockaddr_in()
        if cfg.udpPort > 0 {
            udpFD = socket(AF_INET, SOCK_DGRAM, 0)
            udpAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            udpAddr.sin_family = sa_family_t(AF_INET)
            udpAddr.sin_port = cfg.udpPort.bigEndian
            udpAddr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            print("Streaming 3DoF quaternions to UDP 127.0.0.1:\(cfg.udpPort)")
        }

        print("Starting native Swift IOKit USB IMU driver at \(cfg.freq.title) (Ctrl+C to stop)...")

        let sendFD = udpFD
        let sendAddr = udpAddr
        let imu = StarVNativeIMU(
            filterVID: cfg.vid,
            filterPID: cfg.pid,
            initialFrequency: cfg.freq,
            onSample: { quat, _, _ in
                if sendFD >= 0 {
                    var payload = (quat.x, quat.y, quat.z, quat.w)
                    var dst = sendAddr
                    withUnsafeBytes(of: &payload) { rawBuf in
                        withUnsafePointer(to: &dst) { addrPtr in
                            addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                                _ = sendto(sendFD, rawBuf.baseAddress, 16, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                    }
                }
            }
        )

        imu.start()

        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler {
            let t = imu.telemetrySnapshot()
            if t.connected {
                print(String(
                    format: "[EP 0x%02x] %.1f/%dHz pkts=%llu drop=%llu | YPR=(%+7.2f, %+7.2f, %+7.2f)° | bias=%@",
                    t.activeEndpoint, t.measuredHz, t.targetHz, t.packetCount, t.droppedPackets,
                    t.eulerDeg.x, t.eulerDeg.y, t.eulerDeg.z,
                    t.calibrated ? "LOCKED" : String(format: "%.0f%%", t.calibProgress * 100)
                ))
            } else {
                print("[Waiting] \(t.sourceLabel)")
            }
        }
        timer.resume()

        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)

        let shutdown: () -> Void = {
            print("\nStopping StarV 500Hz IMU...")
            timer.cancel()
            imu.stop()
            if sendFD >= 0 { close(sendFD) }
            exit(0)
        }
        sigInt.setEventHandler(handler: shutdown)
        sigTerm.setEventHandler(handler: shutdown)
        sigInt.resume()
        sigTerm.resume()

        dispatchMain()
    }
}
