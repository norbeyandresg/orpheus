import Foundation

enum BridgeEvent: Sendable {
    case log(level: String, message: String)
    case progress(JobProgress)
    case result(Data)
}

enum BridgeError: LocalizedError {
    case missingBridge(String)
    case commandFailed(String)
    case invalidOutput(String)

    var errorDescription: String? {
        switch self {
        case .missingBridge(let msg): msg
        case .commandFailed(let msg): msg
        case .invalidOutput(let msg): msg
        }
    }
}

final class BridgeProcessHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?

    func attach(_ process: Process) {
        lock.lock()
        self.process = process
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        let proc = process
        lock.unlock()
        if let proc, proc.isRunning {
            proc.interrupt()
        }
    }
}

struct BridgeClient: Sendable {
    let pythonPath: String
    let repoPath: String

    private var bridgeScriptPath: String {
        (repoPath as NSString).appendingPathComponent("bridge.py")
    }

    func runStreaming(
        _ arguments: [String],
        stdinData: Data? = nil,
        handle: BridgeProcessHandle? = nil
    ) -> AsyncThrowingStream<BridgeEvent, Error> {
        let python = pythonPath
        let repo = repoPath
        let script = bridgeScriptPath

        return AsyncThrowingStream { continuation in
            let worker = Task.detached(priority: .userInitiated) {
                guard FileManager.default.fileExists(atPath: python) else {
                    continuation.finish(throwing: BridgeError.missingBridge(
                        "Python venv not found at \(python). Update it in Settings (⌘,)."
                    ))
                    return
                }
                guard FileManager.default.fileExists(atPath: script) else {
                    continuation.finish(throwing: BridgeError.missingBridge(
                        "bridge.py not found at \(script). Update repo path in Settings (⌘,)."
                    ))
                    return
                }

                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: python)
                proc.arguments = [script] + arguments
                proc.currentDirectoryURL = URL(fileURLWithPath: repo)

                // Finder/Dock launches inherit a minimal launchd PATH without Homebrew or the venv.
                var env = ProcessInfo.processInfo.environment
                let home = NSHomeDirectory()
                let venvBin = (python as NSString).deletingLastPathComponent
                let extraBins = [
                    venvBin,
                    "/opt/homebrew/bin",
                    "/opt/homebrew/sbin",
                    "/usr/local/bin",
                    (home as NSString).appendingPathComponent(".local/bin"),
                ]
                let existingParts = (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
                    .split(separator: ":")
                    .map(String.init)
                var merged: [String] = []
                for p in extraBins + existingParts where !p.isEmpty && !merged.contains(p) {
                    merged.append(p)
                }
                env["PATH"] = merged.joined(separator: ":")
                proc.environment = env

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                proc.standardOutput = stdoutPipe
                proc.standardError = stderrPipe

                var stdinPipe: Pipe?
                if stdinData != nil {
                    let pipe = Pipe()
                    proc.standardInput = pipe
                    stdinPipe = pipe
                }

                handle?.attach(proc)

                do {
                    try proc.run()
                } catch {
                    continuation.finish(throwing: error)
                    return
                }

                if let stdinData, let stdinPipe {
                    stdinPipe.fileHandleForWriting.write(stdinData)
                    try? stdinPipe.fileHandleForWriting.close()
                }

                let readHandle = stdoutPipe.fileHandleForReading
                var buffer = Data()
                var capturedError: String?
                var sawResult = false

                func processLine(_ lineData: Data) {
                    guard !lineData.isEmpty else { return }
                    guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                          let type = obj["type"] as? String
                    else {
                        return
                    }

                    switch type {
                    case "log":
                        let level = obj["level"] as? String ?? "INFO"
                        let message = obj["message"] as? String ?? ""
                        continuation.yield(.log(level: level, message: message))
                    case "progress":
                        let prog = JobProgress(
                            phase: obj["phase"] as? String ?? "",
                            current: obj["current"] as? String ?? "",
                            done: obj["done"] as? Int ?? 0,
                            total: obj["total"] as? Int ?? 0,
                            itemDone: obj["item_done"] as? Int ?? 0,
                            itemTotal: obj["item_total"] as? Int ?? 0
                        )
                        continuation.yield(.progress(prog))
                    case "result":
                        sawResult = true
                        if let dataObj = obj["data"],
                           let encoded = try? JSONSerialization.data(withJSONObject: dataObj) {
                            continuation.yield(.result(encoded))
                        } else {
                            continuation.yield(.result(Data("{}".utf8)))
                        }
                    case "error":
                        capturedError = obj["message"] as? String ?? "Unknown bridge error"
                    default:
                        break
                    }
                }

                while true {
                    let chunk = readHandle.availableData
                    if chunk.isEmpty {
                        break
                    }
                    buffer.append(chunk)
                    while let newlineRange = buffer.firstRange(of: Data([0x0A])) {
                        let lineData = buffer.subdata(in: buffer.startIndex..<newlineRange.lowerBound)
                        buffer.removeSubrange(buffer.startIndex...newlineRange.lowerBound)
                        processLine(lineData)
                    }
                }

                if !buffer.isEmpty {
                    processLine(buffer)
                }

                proc.waitUntilExit()
                let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                let errText = String(data: errData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

                if let msg = capturedError {
                    continuation.finish(throwing: BridgeError.commandFailed(msg))
                } else if proc.terminationStatus != 0 && !sawResult {
                    let fallback = errText.isEmpty
                        ? "Bridge exited with status \(proc.terminationStatus)"
                        : errText
                    continuation.finish(throwing: BridgeError.commandFailed(fallback))
                } else {
                    continuation.finish()
                }
            }

            continuation.onTermination = { _ in
                handle?.cancel()
                worker.cancel()
            }
        }
    }

    func runSingle<T: Decodable>(
        _ arguments: [String],
        as type: T.Type,
        stdinData: Data? = nil,
        onLog: (@Sendable (String, String) -> Void)? = nil
    ) async throws -> T {
        var resultData: Data?
        for try await event in runStreaming(arguments, stdinData: stdinData) {
            switch event {
            case .log(let level, let message):
                onLog?(level, message)
            case .progress:
                break
            case .result(let data):
                resultData = data
            }
        }
        guard let data = resultData else {
            throw BridgeError.invalidOutput("Bridge finished without a result payload")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}
