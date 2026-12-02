import Foundation
import IOKit

/// Minimal read-only client for AppleSMC — the chip that exposes temperature and
/// fan telemetry on Intel Macs. Reads only; no key is ever written.
final class SMC {
    private var connection: io_connect_t = 0

    // Selectors understood by AppleSMCUserClient.
    private static let readKey: UInt32 = 5
    private static let getKeyFromIndex: UInt32 = 8
    private static let getKeyInfo: UInt32 = 9

    /// CPU temperature, in preference order — the first key that reads wins.
    /// Intel Macs vary in which of these the SMC actually populates.
    private static let cpuTempKeys = ["TC0P", "TC0D", "TC0E", "TCXC", "TC0F"]

    /// Apple Silicon has none of the Intel keys; it exposes one sensor per CPU core
    /// cluster instead (`Tp…` performance, `Te…` efficiency). Found once by walking
    /// the SMC key table, since the exact names differ between chips.
    private lazy var appleSiliconCPUKeys: [String] = discoverAppleSiliconCPUKeys()

    init?() {
        let service = IOServiceGetMatchingService(
            kIOMainPortDefault, IOServiceMatching("AppleSMC")
        )
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == kIOReturnSuccess else {
            return nil
        }
    }

    deinit {
        if connection != 0 { IOServiceClose(connection) }
    }

    /// CPU temperature, in °C. Intel: the first key that reads. Apple Silicon: the
    /// average of the per-cluster core sensors. nil when no key responds.
    func cpuTemperature() -> Double? {
        for key in Self.cpuTempKeys {
            if let value = read(key), value > 0, value < 125 { return value }
        }
        let readings = appleSiliconCPUKeys
            .compactMap { read($0) }
            .filter { $0 > 0 && $0 < 125 }
        guard !readings.isEmpty else { return nil }
        return readings.reduce(0, +) / Double(readings.count)
    }

    private func discoverAppleSiliconCPUKeys() -> [String] {
        guard let count = read("#KEY"), count > 0 else { return [] }
        var keys: [String] = []
        for index in 0..<UInt32(count) {
            var request = SMCParamStruct()
            request.data8 = UInt8(Self.getKeyFromIndex)
            request.data32 = index
            guard let response = call(request) else { continue }
            let key = String(fourCC: response.key)
            if key.hasPrefix("Tp") || key.hasPrefix("Te") { keys.append(key) }
        }
        return keys
    }

    /// Fan speeds in RPM, one entry per fan.
    func fanSpeeds() -> [Double] {
        guard let count = read("FNum"), count > 0 else { return [] }
        return (0..<Int(count)).compactMap { read("F\($0)Ac") }
    }

    // MARK: - Key access

    private func read(_ key: String) -> Double? {
        guard let keyCode = Self.encode(key) else { return nil }

        // The SMC won't say how wide a key is until you ask, and the payload can't
        // be decoded without both its size and its type.
        var info = SMCParamStruct()
        info.key = keyCode
        info.data8 = UInt8(Self.getKeyInfo)
        guard let described = call(info) else { return nil }

        var request = SMCParamStruct()
        request.key = keyCode
        request.keyInfo.dataSize = described.keyInfo.dataSize
        request.data8 = UInt8(Self.readKey)
        guard let response = call(request) else { return nil }

        return Self.decode(
            bytes: response.bytes,
            size: Int(described.keyInfo.dataSize),
            type: described.keyInfo.dataType
        )
    }

    private func call(_ input: SMCParamStruct) -> SMCParamStruct? {
        var input = input
        var output = SMCParamStruct()
        var outputSize = MemoryLayout<SMCParamStruct>.stride

        let result = IOConnectCallStructMethod(
            connection,
            2, // kSMCHandleYPCEvent
            &input,
            MemoryLayout<SMCParamStruct>.stride,
            &output,
            &outputSize
        )
        guard result == kIOReturnSuccess, output.result == 0 else { return nil }
        return output
    }

    // MARK: - Encoding

    /// SMC keys are FourCC: four ASCII chars packed big-endian into a UInt32.
    private static func encode(_ key: String) -> UInt32? {
        let chars = Array(key.utf8)
        guard chars.count == 4 else { return nil }
        return chars.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    private static func decode(bytes: SMCBytes, size: Int, type: UInt32) -> Double? {
        let b = withUnsafeBytes(of: bytes) { Array($0) }
        guard size > 0, size <= b.count else { return nil }

        switch String(fourCC: type) {
        case "sp78": // signed fixed-point, 7 integer bits + 8 fractional
            guard size >= 2 else { return nil }
            return Double(Int8(bitPattern: b[0])) + Double(b[1]) / 256.0

        case "flt ":
            guard size >= 4 else { return nil }
            let bits = UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
            return Double(Float(bitPattern: bits))

        case "fpe2": // unsigned fixed-point, 14 integer bits + 2 fractional
            guard size >= 2 else { return nil }
            return Double((UInt16(b[0]) << 8 | UInt16(b[1])) >> 2)

        case "ui8 ", "ui16", "ui32":
            return b.prefix(size).reduce(0.0) { $0 * 256 + Double($1) }

        default:
            return nil
        }
    }
}

private extension String {
    init(fourCC: UInt32) {
        let bytes = [
            UInt8((fourCC >> 24) & 0xFF), UInt8((fourCC >> 16) & 0xFF),
            UInt8((fourCC >> 8) & 0xFF), UInt8(fourCC & 0xFF),
        ]
        self = String(decoding: bytes, as: UTF8.self)
    }
}

// MARK: - AppleSMC ABI
//
// These layouts must match AppleSMC's struct exactly — the kernel reads them
// verbatim. Field order and padding are load-bearing; do not reorder.

typealias SMCBytes = (
    UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
    UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
    UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
    UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
)

struct SMCVersion {
    var major: UInt8 = 0
    var minor: UInt8 = 0
    var build: UInt8 = 0
    var reserved: UInt8 = 0
    var release: UInt16 = 0
}

struct SMCPLimitData {
    var version: UInt16 = 0
    var length: UInt16 = 0
    var cpuPLimit: UInt32 = 0
    var gpuPLimit: UInt32 = 0
    var memPLimit: UInt32 = 0
}

struct SMCKeyInfoData {
    var dataSize: IOByteCount32 = 0
    var dataType: UInt32 = 0
    var dataAttributes: UInt8 = 0
}

struct SMCParamStruct {
    var key: UInt32 = 0
    var vers = SMCVersion()
    var pLimitData = SMCPLimitData()
    var keyInfo = SMCKeyInfoData()
    var padding: UInt16 = 0
    var result: UInt8 = 0
    var status: UInt8 = 0
    var data8: UInt8 = 0
    var data32: UInt32 = 0
    var bytes: SMCBytes = (
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
    )
}
