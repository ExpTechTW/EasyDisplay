import Foundation
import IOKit

/// Read-only access to AppleSMC float sensors through its user client (no root needed).
///
/// Requests use the classic 80-byte SMCKeyData struct, here as 20 words: the key in word 0, keyInfo.dataSize in 7,
/// keyInfo.dataType in 8, the result in byte 0 and the command in byte 2 of 10, data32 in 11, and the value from 12 on.
final class SMC: Sendable {
    struct Key: Sendable, Hashable {
        let name: String
        let code: UInt32
    }

    private enum Command: UInt32 {
        case readBytes = 5
        case readIndex = 8
        case readKeyInfo = 9
    }

    private typealias Message = InlineArray<20, UInt32>

    private let connection: io_connect_t

    init?() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        var connection: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS else { return nil }
        self.connection = connection
    }

    deinit {
        IOServiceClose(connection)
    }

    /// The key if it exists and holds a 4-byte float.
    func floatKey(named name: String) -> Key? {
        let key = Key(name: name, code: Self.fourCC(name))
        guard let info = request(.readKeyInfo, code: key.code), info[8] == Self.fourCC("flt "), info[7] == 4 else { return nil }
        return key
    }

    /// Every float key whose name starts with `prefix`. Enumerates all SMC keys, so call it once.
    func floatKeys(prefix: String) -> [Key] {
        guard let count = request(.readBytes, code: Self.fourCC("#KEY"), dataSize: 4) else { return [] }
        return (0..<UInt32(bigEndian: count[12])).compactMap { index in
            guard let entry = request(.readIndex, index: index) else { return nil }
            let name = withUnsafeBytes(of: entry[0].bigEndian) { String(decoding: $0, as: UTF8.self) }
            return name.hasPrefix(prefix) ? floatKey(named: name) : nil
        }
    }

    func read(_ key: Key) -> Double? {
        request(.readBytes, code: key.code, dataSize: 4).map { Double(Float(bitPattern: $0[12])) }
    }

    private func request(_ command: Command, code: UInt32 = 0, index: UInt32 = 0, dataSize: UInt32 = 0) -> Message? {
        var input = Message(repeating: 0), output = Message(repeating: 0)
        input[0] = code
        input[7] = dataSize
        input[10] = command.rawValue << 16
        input[11] = index
        var size = MemoryLayout<Message>.size
        let result = IOConnectCallStructMethod(connection, 2, &input, size, &output, &size)
        return result == KERN_SUCCESS && output[10] & 0xFF == 0 ? output : nil
    }

    private static func fourCC(_ string: String) -> UInt32 {
        string.utf8.reduce(0) { $0 << 8 | UInt32($1) }
    }
}
