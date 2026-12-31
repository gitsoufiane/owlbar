import Darwin
import Foundation

private let keepaliveIntervalMs: Int32 = 2000
private let handshakeStepMs: Int32 = 500
private let handshakeVerifyMs: Int32 = 250
private let handshakeTimeoutNs: UInt64 = 10_000_000_000
private let targetToleranceRPM: Float = 50

private var stopRequestedFlag: sig_atomic_t = 0
private var stdinBuffer = Data()

private func handleStopSignal(_: Int32) {
    stopRequestedFlag = 1
}

private func stopRequested() -> Bool {
    stopRequestedFlag != 0
}

private func emit(_ line: String) {
    fputs("\(line)\n", stdout)
    fflush(stdout)
}

private func waitForStop(timeoutMs: Int32) -> Bool {
    if stopRequested() { return true }
    let deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + UInt64(max(0, timeoutMs)) * 1_000_000
    while true {
        if stopRequested() { return true }
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        if now >= deadline { return false }
        let remainingMs = Int32(min(Int64(timeoutMs), Int64((deadline - now + 999_999) / 1_000_000)))
        var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        let ready = poll(&descriptor, 1, remainingMs)
        if ready < 0 {
            if errno == EINTR {
                if stopRequested() { return true }
                continue
            }
            return true
        }
        if ready == 0 {
            return false
        }
        if descriptor.revents & Int16(POLLIN) != 0 {
            var chunk = [UInt8](repeating: 0, count: 64)
            let count = read(STDIN_FILENO, &chunk, chunk.count)
            if count <= 0 {
                return true
            }
            stdinBuffer.append(contentsOf: chunk.prefix(count))
            while let newline = stdinBuffer.firstIndex(of: 0x0a) {
                let line = String(decoding: stdinBuffer[..<newline], as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                stdinBuffer.removeSubrange(...newline)
                if line == "auto" {
                    return true
                }
            }
            if stdinBuffer.count > 1024 {
                stdinBuffer.removeAll(keepingCapacity: false)
            }
        }
        if descriptor.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 {
            return true
        }
    }
}

private func applyFullPower(smc: SMCClient, maxSpeeds: [Float], useTestMode: Bool) -> SMCWriteResult {
    if useTestMode {
        let result = smc.writeUInt8("Ftst", 1)
        if result != .ok && result != .missing {
            return result
        }
    }
    for (index, maxSpeed) in maxSpeeds.enumerated() {
        let modeResult = smc.writeUInt8("F\(index)Md", 1)
        if modeResult != .ok {
            return modeResult
        }
        let targetResult = smc.writeFloat("F\(index)Tg", maxSpeed)
        if targetResult != .ok {
            return targetResult
        }
    }
    return .ok
}

private func isFullPowerApplied(smc: SMCClient, maxSpeeds: [Float], requireTestMode: Bool) -> Bool {
    if requireTestMode, smc.readUInt8("Ftst") != 1 {
        return false
    }
    for (index, maxSpeed) in maxSpeeds.enumerated() {
        guard smc.readUInt8("F\(index)Md") == 1,
              let target = smc.readFloat("F\(index)Tg"),
              abs(target - maxSpeed) <= targetToleranceRPM
        else { return false }
    }
    return true
}

@discardableResult
private func restoreAutomatic(smc: SMCClient, fanCount: Int?, hasTestKey: Bool, resetTestKey: Bool) -> String? {
    var firstError: String?
    if let fanCount {
        for index in 0..<fanCount {
            let result = smc.writeUInt8("F\(index)Md", 0)
            if result != .ok && result != .missing && firstError == nil {
                firstError = "F\(index)Md=0 failed (\(result.description))"
            }
        }
    }
    if hasTestKey && (resetTestKey || smc.readUInt8("Ftst") != 0) {
        var cleared = false
        for attempt in 0..<3 {
            let result = smc.writeUInt8("Ftst", 0)
            if result == .notPrivileged {
                firstError = "Ftst=0 failed (\(result.description))"
                break
            }
            if result == .ok && smc.readUInt8("Ftst") == 0 {
                cleared = true
                firstError = nil
                break
            }
            if attempt < 2 {
                usleep(200_000)
            } else {
                firstError = "Ftst=0 failed (\(result.description))"
            }
        }
        if cleared {
            return nil
        }
    }
    return firstError
}

private func runAuto() -> Int32 {
    guard let smc = SMCClient() else {
        emit("ERROR Cannot open AppleSMC")
        return 1
    }
    let count = smc.fanCount()
    let hasTestKey = smc.readUInt8("Ftst") != nil
    if let error = restoreAutomatic(smc: smc, fanCount: count, hasTestKey: hasTestKey, resetTestKey: hasTestKey) {
        emit("ERROR \(error)")
        return 1
    }
    emit("STATE auto")
    return 0
}

private func runFull() -> Int32 {
    guard let smc = SMCClient() else {
        emit("ERROR Cannot open AppleSMC")
        return 1
    }
    guard let snapshot = smc.fanSnapshot() else {
        emit("ERROR No controllable fans detected")
        return 1
    }
    let maxSpeeds = snapshot.fans.map(\.max)
    let hasTestKey = snapshot.testMode != nil
    var usedTestMode = false
    var attemptedWrite = false

    defer {
        if attemptedWrite {
            _ = restoreAutomatic(smc: smc, fanCount: maxSpeeds.count, hasTestKey: hasTestKey, resetTestKey: usedTestMode)
            emit("STATE auto")
        }
    }

    emit("STATE starting")
    attemptedWrite = true

    var lastError = "thermalmonitord kept automatic mode"
    let direct = applyFullPower(smc: smc, maxSpeeds: maxSpeeds, useTestMode: false)
    if direct == .notPrivileged {
        attemptedWrite = false
        emit("ERROR Root privileges are required to control the fan")
        return 1
    }
    if direct == .ok {
        if waitForStop(timeoutMs: handshakeVerifyMs) { return 0 }
        if isFullPowerApplied(smc: smc, maxSpeeds: maxSpeeds, requireTestMode: false) {
            emit("STATE full")
            while !waitForStop(timeoutMs: keepaliveIntervalMs) {
                if !isFullPowerApplied(smc: smc, maxSpeeds: maxSpeeds, requireTestMode: usedTestMode) {
                    if hasTestKey && !usedTestMode {
                        usedTestMode = true
                    }
                    _ = applyFullPower(smc: smc, maxSpeeds: maxSpeeds, useTestMode: usedTestMode)
                }
            }
            return 0
        }
    } else {
        lastError = direct.description
    }

    guard hasTestKey else {
        emit("ERROR Could not switch fan to full power (\(lastError))")
        return 1
    }

    // M3/M4+ thermalmonitord holds protected mode until Ftst=1 is asserted for a few seconds.
    usedTestMode = true
    let deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + handshakeTimeoutNs
    var verified = false
    while clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < deadline {
        if stopRequested() { return 0 }
        let result = applyFullPower(smc: smc, maxSpeeds: maxSpeeds, useTestMode: true)
        if result == .notPrivileged {
            attemptedWrite = false
            emit("ERROR Root privileges are required to control the fan")
            return 1
        }
        if result == .ok {
            if waitForStop(timeoutMs: handshakeVerifyMs) { return 0 }
            if isFullPowerApplied(smc: smc, maxSpeeds: maxSpeeds, requireTestMode: true) {
                verified = true
                break
            }
            lastError = "fan mode reverted by macOS"
        } else {
            lastError = result.description
        }
        if waitForStop(timeoutMs: handshakeStepMs) { return 0 }
    }

    guard verified else {
        emit("ERROR Could not enable full power (\(lastError))")
        return 1
    }

    emit("STATE full")
    while !waitForStop(timeoutMs: keepaliveIntervalMs) {
        if !isFullPowerApplied(smc: smc, maxSpeeds: maxSpeeds, requireTestMode: true) {
            _ = applyFullPower(smc: smc, maxSpeeds: maxSpeeds, useTestMode: true)
        }
    }
    return 0
}

@main
private enum OwlbarFanMain {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        signal(SIGTERM, handleStopSignal)
        signal(SIGINT, handleStopSignal)
        signal(SIGHUP, handleStopSignal)

        guard CommandLine.arguments.count == 2 else {
            fputs("Usage: OwlbarFan full|auto|version\n", stderr)
            exit(2)
        }

        switch CommandLine.arguments[1] {
        case "full":
            exit(runFull())
        case "auto":
            exit(runAuto())
        case "version":
            print(owlbarHelperVersion)
            exit(0)
        default:
            fputs("Usage: OwlbarFan full|auto|version\n", stderr)
            exit(2)
        }
    }
}
