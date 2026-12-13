import Darwin
import Foundation

struct LiveStreamDestination: Sendable {
    let url: URL
    let streamKey: String
    let application: String
    let usesTLS: Bool

    init?(server: String, streamKey: String) {
        let server = server.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = streamKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: server),
              let scheme = components.scheme?.lowercased(), scheme == "rtmp" || scheme == "rtmps",
              let host = components.host, !host.isEmpty, components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.port.map({ (1...65535).contains($0) }) ?? true,
              let url = components.url,
              !key.isEmpty, key.utf8.count <= 2048,
              key.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
        let app = components.percentEncodedPath.drop(while: { $0 == "/" }).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !app.isEmpty else { return nil }
        self.url = url
        self.streamKey = key
        application = app
        usesTLS = scheme == "rtmps"
    }
}

enum LiveStreamFailure: Error, Equatable, Sendable {
    case transportUnavailable, transportFailed, stalled, encoderFailed, microphoneUnavailable, microphoneDenied, preflightFailed
}

/// FFmpeg remuxes already encoded fragments to RTMP. It does not render or encode frames.
final class RTMPPublisher: @unchecked Sendable {
    enum State: Equatable { case connecting, publishing, stopped, failed(LiveStreamFailure) }

    static var executable: URL? {
        ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first {
            FileManager.default.isExecutableFile(atPath: $0)
        }.map { URL(fileURLWithPath: $0) }
    }

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let writerQueue = DispatchQueue(label: "studio.vpx.rtmp-writer", qos: .userInitiated)
    private let slots = DispatchSemaphore(value: 4)
    private let lock = NSLock()
    private var storedState: State = .connecting
    private var progressBytes = Data()
    private var reportedFrames = 0
    private var lastProgress = ContinuousClock.now
    private let credentials: URL

    var state: State {
        lock.withLock {
            switch storedState {
            case .connecting, .publishing:
                return ContinuousClock.now - lastProgress < .seconds(15) ? storedState : .failed(.stalled)
            case .stopped, .failed:
                return storedState
            }
        }
    }

    init(destination: LiveStreamDestination, executable: URL) throws {
        let files = FileManager.default
        credentials = files.temporaryDirectory.appendingPathComponent("VPX-RTMP-\(UUID().uuidString)", isDirectory: true)
        do {
            try files.createDirectory(at: credentials, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let preset = credentials.appendingPathComponent("output.ffpreset")
            // The key is passed in a private preset rather than a process argument.
            guard files.createFile(atPath: preset.path, contents: Data("rtmp_playpath=\(destination.streamKey)\n".utf8),
                                   attributes: [.posixPermissions: 0o600]) else { throw LiveStreamFailure.transportFailed }
            let fd = input.fileHandleForWriting.fileDescriptor
            guard fcntl(fd, F_SETNOSIGPIPE, 1) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
                throw LiveStreamFailure.transportFailed
            }
            process.executableURL = executable
            var environment = ProcessInfo.processInfo.environment
            environment.removeValue(forKey: "FFREPORT")
            process.environment = environment
            process.arguments = [
                "-hide_banner", "-nostdin", "-loglevel", "error", "-progress", "pipe:1",
                "-f", "mov", "-analyzeduration", "1000000", "-i", "pipe:0",
                "-map", "0:v:0", "-map", "0:a:0", "-c", "copy", "-f", "flv",
                "-flvflags", "no_duration_filesize", "-rw_timeout", "5000000",
                "-rtmp_app", destination.application, "-fpre", preset.path
            ] + (destination.usesTLS ? ["-tls_verify", "1", "-ca_file", "/etc/ssl/cert.pem"] : []) + [destination.url.absoluteString]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { [weak self, credentials] _ in
                try? FileManager.default.removeItem(at: credentials)
                self?.failed(.transportFailed)
            }
            output.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                } else {
                    self?.observeProgress(chunk)
                }
            }
            try process.run()
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            try? files.removeItem(at: credentials)
            throw LiveStreamFailure.transportFailed
        }
    }

    func enqueue(_ segment: Data) {
        guard state == .connecting || state == .publishing else { return }
        guard segment.count <= 4 * 1024 * 1024, slots.wait(timeout: .now()) == .success else {
            failed(.stalled)
            return
        }
        writerQueue.async { [self] in
            defer { slots.signal() }
            guard state == .connecting || state == .publishing else { return }
            if !write(segment) { failed(.transportFailed) }
        }
    }

    func stop() {
        lock.withLock { storedState = .stopped }
        if process.isRunning { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [process] in
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        writerQueue.async { [self] in try? input.fileHandleForWriting.close() }
        output.fileHandleForReading.readabilityHandler = nil
    }

    private func failed(_ reason: LiveStreamFailure) {
        lock.withLock {
            if storedState == .connecting || storedState == .publishing { storedState = .failed(reason) }
        }
    }

    private func observeProgress(_ chunk: Data) {
        let beganPublishing = lock.withLock {
            guard storedState == .connecting || storedState == .publishing else { return false }
            let wasConnecting = storedState == .connecting
            progressBytes.append(chunk)
            while let end = progressBytes.firstIndex(of: 0x0a) {
                let line = String(decoding: progressBytes.prefix(upTo: end), as: UTF8.self)
                progressBytes.removeSubrange(...end)
                guard line.hasPrefix("frame="), let count = Int(line.dropFirst(6)), count > reportedFrames else { continue }
                reportedFrames = count
                lastProgress = ContinuousClock.now
                storedState = .publishing
            }
            if progressBytes.count > 4_096 { progressBytes.removeAll(keepingCapacity: true) }
            return wasConnecting && storedState == .publishing
        }
        if beganPublishing { try? FileManager.default.removeItem(at: credentials) }
    }

    private func write(_ data: Data) -> Bool {
        let deadline = ContinuousClock.now + .seconds(4)
        let fd = input.fileHandleForWriting.fileDescriptor
        return data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return true }
            var offset = 0
            while offset < bytes.count {
                guard ContinuousClock.now < deadline, state == .connecting || state == .publishing else { return false }
                let count = Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
                if count > 0 {
                    offset += count
                } else if count < 0 && (errno == EAGAIN || errno == EINTR) {
                    var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&descriptor, 1, 100)
                } else {
                    return false
                }
            }
            return true
        }
    }
}
