import Foundation
import IOKit

private let smcCallFunction: UInt32 = 2
private let smcReadKey: UInt8 = 5
private let smcWriteKey: UInt8 = 6
private let smcGetKeyFromIndex: UInt8 = 8
private let smcGetKeyInfo: UInt8 = 9
private let smcKeyNotFound: UInt8 = 132

/// Matches the 80-byte AppleSMC user-client struct layout on Apple silicon.
struct SMCKeyData {
    struct Version {
        var major: UInt8 = 0
        var minor: UInt8 = 0
        var build: UInt8 = 0
        var reserved: UInt8 = 0
        var release: UInt16 = 0
    }

    struct PLimitData {
        var version: UInt16 = 0
        var length: UInt16 = 0
        var cpuPLimit: UInt32 = 0
        var gpuPLimit: UInt32 = 0
        var memPLimit: UInt32 = 0
    }

    struct KeyInfo {
        var dataSize: UInt32 = 0
        var dataType: UInt32 = 0
        var dataAttributes: UInt8 = 0
    }

    typealias Bytes = (
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
    )

    var key: UInt32 = 0
    var version = Version()
    var pLimitData = PLimitData()
    var keyInfo = KeyInfo()
    var padding: UInt16 = 0
    var result: UInt8 = 0
    var status: UInt8 = 0
    var data8: UInt8 = 0
    var data32: UInt32 = 0
    var bytes: Bytes = (
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
    )
}

func fourCC(_ key: String) -> UInt32 {
    key.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
}

func decodeFourCC(_ value: UInt32) -> String {
    let bytes: [UInt8] = [
        UInt8((value >> 24) & 0xff),
        UInt8((value >> 16) & 0xff),
        UInt8((value >> 8) & 0xff),
        UInt8(value & 0xff),
    ]
    return String(bytes: bytes, encoding: .ascii) ?? ""
}

func encodeFloatLE(_ value: Float) -> [UInt8] {
    let bits = value.bitPattern.littleEndian
    return [
        UInt8(bits & 0xff),
        UInt8((bits >> 8) & 0xff),
        UInt8((bits >> 16) & 0xff),
        UInt8((bits >> 24) & 0xff),
    ]
}

func decodeFloatLE(_ bytes: [UInt8]) -> Float? {
    guard bytes.count == 4 else { return nil }
    let bits = UInt32(bytes[0])
        | (UInt32(bytes[1]) << 8)
        | (UInt32(bytes[2]) << 16)
        | (UInt32(bytes[3]) << 24)
    let value = Float(bitPattern: bits)
    return value.isFinite ? value : nil
}

struct SMCKeyInfo {
    let dataType: String
    let dataSize: UInt32
    let attributes: UInt8
}

enum SMCWriteResult: Equatable {
    case ok
    case notPrivileged
    case missing
    case failed(kernReturn: kern_return_t, smcResult: UInt8)

    var description: String {
        switch self {
        case .ok:
            return "ok"
        case .notPrivileged:
            return "root privileges required"
        case .missing:
            return "key not found"
        case let .failed(kernReturn, smcResult):
            return String(format: "kern=0x%x smc=0x%02x", UInt32(bitPattern: kernReturn), smcResult)
        }
    }
}

struct FanReading: Equatable {
    let index: Int
    let actual: Float
    let min: Float
    let max: Float
    let target: Float
    let mode: UInt8
}

struct FanSnapshot: Equatable {
    let fans: [FanReading]
    let testMode: UInt8?

    var averageRPM: Int? {
        guard !fans.isEmpty else { return nil }
        let total = fans.reduce(0.0) { $0 + Double($1.actual) }
        return Int((total / Double(fans.count)).rounded())
    }
}

struct TemperatureSnapshot: Equatable {
    let cpu: Double?
    let gpu: Double?

    var peak: Double? {
        switch (cpu, gpu) {
        case let (c?, g?): return max(c, g)
        case let (c?, nil): return c
        case let (nil, g?): return g
        case (nil, nil): return nil
        }
    }
}

func formatTemp(_ celsius: Double) -> String {
    "\(Int(celsius.rounded())) °C"
}

func formatRPM(_ rpm: Int) -> String {
    "\(rpm.formatted(.number.grouping(.automatic).precision(.fractionLength(0)))) RPM"
}

func formatRPM(_ rpm: Float) -> String {
    formatRPM(Int(max(0, rpm).rounded()))
}

final class SMCClient {
    private var connection: io_connect_t
    private var discoveredSensors = false
    private var cpuSummaryKey: UInt32?
    private var cpuFallbackKeys: [UInt32] = []
    private var gpuKeys: [UInt32] = []

    init?() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        var conn: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, 0, &conn) == kIOReturnSuccess else { return nil }
        connection = conn
    }

    deinit {
        IOServiceClose(connection)
    }

    private func call(_ input: inout SMCKeyData) -> (kern_return_t, SMCKeyData) {
        var output = SMCKeyData()
        var outputSize = MemoryLayout<SMCKeyData>.size
        let status = IOConnectCallStructMethod(
            connection,
            smcCallFunction,
            &input,
            MemoryLayout<SMCKeyData>.size,
            &output,
            &outputSize
        )
        return (status, output)
    }

    func keyInfo(_ name: String) -> SMCKeyInfo? {
        var input = SMCKeyData()
        input.key = fourCC(name)
        input.data8 = smcGetKeyInfo
        let (status, output) = call(&input)
        guard status == kIOReturnSuccess, output.result == 0 else { return nil }
        return SMCKeyInfo(
            dataType: decodeFourCC(output.keyInfo.dataType),
            dataSize: output.keyInfo.dataSize,
            attributes: output.keyInfo.dataAttributes
        )
    }

    func readKey(_ name: String) -> (type: String, bytes: [UInt8])? {
        guard let info = keyInfo(name), info.dataSize > 0, info.dataSize <= 32 else { return nil }
        var input = SMCKeyData()
        input.key = fourCC(name)
        input.keyInfo.dataSize = info.dataSize
        input.data8 = smcReadKey
        let (status, output) = call(&input)
        guard status == kIOReturnSuccess, output.result == 0 else { return nil }
        let bytes = withUnsafeBytes(of: output.bytes) { Array($0.prefix(Int(info.dataSize))) }
        return (info.dataType, bytes)
    }

    func readUInt8(_ name: String) -> UInt8? {
        guard let value = readKey(name), value.bytes.count == 1 else { return nil }
        return value.bytes[0]
    }

    func readFloat(_ name: String) -> Float? {
        guard let value = readKey(name), value.type == "flt " else { return nil }
        return decodeFloatLE(value.bytes)
    }

    func writeKey(_ name: String, expectedType: String? = nil, bytes: [UInt8]) -> SMCWriteResult {
        var infoInput = SMCKeyData()
        infoInput.key = fourCC(name)
        infoInput.data8 = smcGetKeyInfo
        let (infoStatus, infoOutput) = call(&infoInput)
        if infoStatus == kIOReturnNotPrivileged { return .notPrivileged }
        if infoOutput.result == smcKeyNotFound { return .missing }
        guard infoStatus == kIOReturnSuccess, infoOutput.result == 0 else {
            return .failed(kernReturn: infoStatus, smcResult: infoOutput.result)
        }
        if let expectedType, decodeFourCC(infoOutput.keyInfo.dataType) != expectedType {
            return .failed(kernReturn: kIOReturnBadArgument, smcResult: 0)
        }
        let expectedSize = Int(infoOutput.keyInfo.dataSize)
        guard expectedSize == bytes.count, expectedSize <= 32 else {
            return .failed(kernReturn: kIOReturnBadArgument, smcResult: 0)
        }

        var input = SMCKeyData()
        input.key = fourCC(name)
        input.keyInfo.dataSize = infoOutput.keyInfo.dataSize
        input.data8 = smcWriteKey
        withUnsafeMutableBytes(of: &input.bytes) { buffer in
            for (index, byte) in bytes.enumerated() {
                buffer[index] = byte
            }
        }
        let (status, output) = call(&input)
        if status == kIOReturnNotPrivileged { return .notPrivileged }
        if output.result == smcKeyNotFound { return .missing }
        if status == kIOReturnSuccess, output.result == 0 { return .ok }
        return .failed(kernReturn: status, smcResult: output.result)
    }

    func writeUInt8(_ name: String, _ value: UInt8) -> SMCWriteResult {
        writeKey(name, expectedType: "ui8 ", bytes: [value])
    }

    func writeFloat(_ name: String, _ value: Float) -> SMCWriteResult {
        guard value.isFinite else { return .failed(kernReturn: kIOReturnBadArgument, smcResult: 0) }
        return writeKey(name, expectedType: "flt ", bytes: encodeFloatLE(value))
    }

    func fanCount() -> Int? {
        guard let raw = readUInt8("FNum") else { return nil }
        let count = Int(raw)
        return (1...16).contains(count) ? count : nil
    }

    func fanSnapshot() -> FanSnapshot? {
        guard let count = fanCount() else { return nil }
        var fans: [FanReading] = []
        fans.reserveCapacity(count)
        for index in 0..<count {
            guard let actual = readFloat("F\(index)Ac"),
                  let min = readFloat("F\(index)Mn"),
                  let max = readFloat("F\(index)Mx"),
                  let target = readFloat("F\(index)Tg"),
                  let mode = readUInt8("F\(index)Md"),
                  max > 0
            else { return nil }
            fans.append(FanReading(index: index, actual: actual, min: min, max: max, target: target, mode: mode))
        }
        return FanSnapshot(fans: fans, testMode: readUInt8("Ftst"))
    }

    private func readFloat(rawKey: UInt32) -> Float? {
        var input = SMCKeyData()
        input.key = rawKey
        input.keyInfo.dataSize = 4
        input.data8 = smcReadKey
        let (status, output) = call(&input)
        guard status == kIOReturnSuccess, output.result == 0 else { return nil }
        let bytes = withUnsafeBytes(of: output.bytes) { Array($0.prefix(4)) }
        return decodeFloatLE(bytes)
    }

    private func discoverTemperatureSensorsIfNeeded() {
        guard !discoveredSensors else { return }
        discoveredSensors = true

        if let info = keyInfo("TCMz"), info.dataType == "flt ", info.dataSize == 4 {
            cpuSummaryKey = fourCC("TCMz")
        }

        guard let keyCount = readKey("#KEY"), keyCount.bytes.count == 4 else { return }
        let total = (UInt32(keyCount.bytes[0]) << 24)
            | (UInt32(keyCount.bytes[1]) << 16)
            | (UInt32(keyCount.bytes[2]) << 8)
            | UInt32(keyCount.bytes[3])
        guard total > 0, total <= 20_000 else { return }

        let fltType = fourCC("flt ")
        for index in 0..<total {
            var keyInput = SMCKeyData()
            keyInput.data8 = smcGetKeyFromIndex
            keyInput.data32 = index
            let (status, output) = call(&keyInput)
            guard status == kIOReturnSuccess, output.result == 0 else { continue }
            let name = decodeFourCC(output.key)
            let isCPU = cpuSummaryKey == nil && name.hasPrefix("Tp")
            let isGPU = name.hasPrefix("Tg")
            guard isCPU || isGPU else { continue }

            var infoInput = SMCKeyData()
            infoInput.key = output.key
            infoInput.data8 = smcGetKeyInfo
            let (infoStatus, infoOutput) = call(&infoInput)
            guard infoStatus == kIOReturnSuccess,
                  infoOutput.result == 0,
                  infoOutput.keyInfo.dataType == fltType,
                  infoOutput.keyInfo.dataSize == 4
            else { continue }

            if isCPU {
                cpuFallbackKeys.append(output.key)
            } else {
                gpuKeys.append(output.key)
            }
        }
    }

    private func validTemperature(_ value: Float?) -> Double? {
        guard let value, value > 10, value < 130 else { return nil }
        return Double(value)
    }

    private func maxTemperature(of keys: [UInt32]) -> Double? {
        var highest: Double?
        for key in keys {
            guard let temp = validTemperature(readFloat(rawKey: key)) else { continue }
            highest = highest.map { max($0, temp) } ?? temp
        }
        return highest
    }

    func temperatureSnapshot() -> TemperatureSnapshot? {
        discoverTemperatureSensorsIfNeeded()
        let cpu: Double?
        if let summaryKey = cpuSummaryKey, let temp = validTemperature(readFloat(rawKey: summaryKey)) {
            cpu = temp
        } else {
            cpu = maxTemperature(of: cpuFallbackKeys)
        }
        let gpu = maxTemperature(of: gpuKeys)
        guard cpu != nil || gpu != nil else { return nil }
        return TemperatureSnapshot(cpu: cpu, gpu: gpu)
    }
}
