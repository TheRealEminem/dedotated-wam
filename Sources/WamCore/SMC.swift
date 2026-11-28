import Foundation
import IOKit

/// Which SMC temperature keys mean something we are sure of. Key meanings vary from model to
/// model, so this list is short on purpose: anything not named here is never given a role.
enum SMCKeyCatalog {
    /// Fixed keys with a meaning that holds across Intel and Apple silicon Macs.
    static let fixedKeys: [(key: String, role: TemperatureRole)] = [
        // Battery cells.
        ("TB0T", .battery), ("TB1T", .battery), ("TB2T", .battery), ("TB3T", .battery),
        // Palm rest (the enclosure surface where the hands rest).
        ("Ts0P", .enclosure), ("Ts1P", .enclosure),
        // Ambient air.
        ("TA0P", .ambient), ("TA1P", .ambient),
        // SSD (NAND).
        ("TH0x", .ssd), ("TH0a", .ssd), ("TH0b", .ssd),
    ]

    /// Intel Macs: CPU die, PECI and per-core keys, then the GPU.
    static let intelKeys: [(key: String, role: TemperatureRole)] = {
        var keys: [(String, TemperatureRole)] = [("TC0D", .cpu), ("TC0E", .cpu), ("TC0F", .cpu), ("TCXC", .cpu)]
        for core in 0...9 { keys.append(("TC\(core)C", .cpu)) }
        keys += [("TG0D", .gpu), ("TG0P", .gpu)]
        return keys
    }()

    /// Intel: CPU proximity, used for the CPU headline only when no die or core key exists.
    static let intelCPUProximity = "TC0P"

    /// The role of a key found by walking the key list. Only Apple silicon uses prefixes:
    /// `Tp` (performance cores), `Te` (efficiency cores) and `Tg` (GPU). On Intel Macs the same
    /// prefixes mean other things (`Tp0P` is the power supply), so nothing is matched there.
    static func prefixRole(forKey key: String, appleSilicon: Bool) -> TemperatureRole? {
        guard appleSilicon, key.utf8.count == 4 else { return nil }
        if key.hasPrefix("Tp") || key.hasPrefix("Te") { return .cpu }
        if key.hasPrefix("Tg") { return .gpu }
        return nil
    }

    /// Decodes a temperature value. `flt ` is a native float (Apple silicon), `sp78` a signed
    /// big-endian 8.8 fixed-point number (Intel). Anything else is not a temperature we read.
    static func decode(type: String, bytes: [UInt8]) -> Double? {
        switch type {
        case "flt " where bytes.count == 4:
            let bits = UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
            let value = Double(Float(bitPattern: bits))
            return value.isFinite ? value : nil
        case "sp78" where bytes.count == 2:
            return Double(Int16(bitPattern: UInt16(bytes[0]) << 8 | UInt16(bytes[1]))) / 256
        default:
            return nil
        }
    }
}

/// A read-only connection to the `AppleSMC` user client. Every failure means "no reading".
final class SMCClient {
    private struct KeyInfo {
        var dataSize: UInt32 = 0
        var dataType: UInt32 = 0
        var dataAttributes: UInt8 = 0
        // Swift lays out a nested struct by its size, not its stride; the C struct is padded to 12.
        var padding: (UInt8, UInt8, UInt8) = (0, 0, 0)
    }

    /// Mirrors the kernel's `SMCParamStruct` (80 bytes).
    private struct Param {
        var key: UInt32 = 0
        var version: (UInt8, UInt8, UInt8, UInt8, UInt16) = (0, 0, 0, 0, 0)
        var powerLimit: (UInt16, UInt16, UInt32, UInt32, UInt32) = (0, 0, 0, 0, 0)
        var keyInfo = KeyInfo()
        var result: UInt8 = 0
        var status: UInt8 = 0
        var command: UInt8 = 0
        var data32: UInt32 = 0
        var bytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                    UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
            (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    }

    private enum Command: UInt8 {
        case readBytes = 5
        case keyAtIndex = 8
        case keyInfo = 9
    }

    /// A key that exists, with what is needed to read it in one call.
    struct Key {
        let code: UInt32
        let name: String
        fileprivate let size: UInt32
        fileprivate let type: String
    }

    private var connection: io_connect_t = 0

    init?() {
        guard MemoryLayout<Param>.stride == 80 else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS, connection != 0 else { return nil }
    }

    deinit {
        if connection != 0 { IOServiceClose(connection) }
    }

    static func code(_ name: String) -> UInt32 { name.utf8.reduce(0) { $0 << 8 | UInt32($1) } }

    static func name(_ code: UInt32) -> String {
        String(bytes: [24, 16, 8, 0].map { UInt8((code >> $0) & 0xff) }, encoding: .ascii) ?? ""
    }

    private func call(_ input: Param) -> Param? {
        var input = input
        var output = Param()
        var size = MemoryLayout<Param>.stride
        let status = IOConnectCallStructMethod(connection, 2, &input, MemoryLayout<Param>.stride, &output, &size)
        guard status == KERN_SUCCESS, output.result == 0 else { return nil }
        return output
    }

    /// The key if it exists and holds a temperature type we can decode.
    func key(_ name: String) -> Key? {
        key(code: SMCClient.code(name))
    }

    private func key(code: UInt32) -> Key? {
        var input = Param()
        input.key = code
        input.command = Command.keyInfo.rawValue
        guard let output = call(input), output.keyInfo.dataSize > 0, output.keyInfo.dataSize <= 32 else { return nil }
        let type = SMCClient.name(output.keyInfo.dataType)
        guard type == "flt " || type == "sp78" else { return nil }
        return Key(code: code, name: SMCClient.name(code), size: output.keyInfo.dataSize, type: type)
    }

    /// Every key name the SMC lists. Slow (one call per key, a few thousand keys): do it once.
    func allKeyNames() -> [String] {
        var input = Param()
        input.key = SMCClient.code("#KEY")
        input.command = Command.keyInfo.rawValue
        guard let info = call(input), info.keyInfo.dataSize == 4 else { return [] }
        var read = Param()
        read.key = input.key
        read.keyInfo.dataSize = 4
        read.command = Command.readBytes.rawValue
        guard let countOutput = call(read) else { return [] }
        let count = withUnsafeBytes(of: countOutput.bytes) { Array($0.prefix(4)) }.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        guard count > 0, count < 20_000 else { return [] }
        var names: [String] = []
        for index in 0..<count {
            var query = Param()
            query.command = Command.keyAtIndex.rawValue
            query.data32 = index
            if let output = call(query) { names.append(SMCClient.name(output.key)) }
        }
        return names
    }

    /// Degrees Celsius, or nil when the read fails or the value cannot be decoded.
    func temperature(_ key: Key) -> Double? {
        var input = Param()
        input.key = key.code
        input.keyInfo.dataSize = key.size
        input.command = Command.readBytes.rawValue
        guard let output = call(input) else { return nil }
        let bytes = withUnsafeBytes(of: output.bytes) { Array($0.prefix(Int(key.size))) }
        return SMCKeyCatalog.decode(type: key.type, bytes: bytes)
    }
}
