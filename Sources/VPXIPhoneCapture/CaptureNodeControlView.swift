#if os(iOS)
import Observation
import SwiftUI
import UIKit
import VisionKit
import AVFoundation
import CoreMotion
import VPXCaptureProtocol

public enum CaptureNodeLanguage: String, CaseIterable, Identifiable {
    case english = "en"
    case japanese = "ja"
    case chineseSimplified = "zh-Hans"

    public var id: String { rawValue }

    var name: String {
        switch self {
        case .english: "English"
        case .japanese: "日本語"
        case .chineseSimplified: "简体中文"
        }
    }
}

public enum CaptureNodeConnectionStatus: Equatable {
    case idle
    case discovering
    case pairingReady
    case connecting
    case connected
    case capturing
    case failed(String)
}

@MainActor @Observable
public final class CaptureNodeSessionModel {
    public var language: CaptureNodeLanguage = {
        switch Locale.current.language.languageCode?.identifier {
        case "ja": return .japanese
        case "zh": return .chineseSimplified
        default: return .english
        }
    }()
    public var hosts: [CaptureNodeDiscoveredHost] = []
    public var selectedHostID: String?
    public var pairingPayload = ""
    public private(set) var verificationCode: String?
    public private(set) var status: CaptureNodeConnectionStatus = .idle
    public private(set) var isCapturing = false
    public private(set) var errorMessage: String?
    public var enableTracking = IPhoneCaptureCoordinator.supportsTracking
    public var enableDepth = IPhoneCaptureCoordinator.supportsDepth
    public var supportsDepth: Bool { IPhoneCaptureCoordinator.supportsDepth && enableTracking }
    public var usesExternalInput: Bool { externalCapabilities != nil }
    public var configurationLocked: Bool { channel != nil }
    public private(set) var telemetryReady = false
    public private(set) var requestingCamera = false
    public private(set) var cameraDenied = false

    private let nodeID: UUID
    private let displayName: String
    private var submittedExternalHEVC = false
    private var externalVideoInput: ExternalVideoInput?
    private let motionManager: CMMotionManager?
    private var motionTask: Task<Void, Never>?
    private let externalCapabilities: Set<CaptureNodeCapability>?
    public private(set) var externalCaptureID: UUID?
    /// Notify the native producer to force a new HEVC key frame.
    public var onExternalKeyFrameRequested: (() -> Void)?

    private let coordinator = IPhoneCaptureCoordinator()
    private let discovery = CaptureNodeHostDiscovery()
    private let networkQueue = DispatchQueue(label: "com.vpxstudio.capture-node")
    private var credential: CapturePairingCredential?
    private var channel: CaptureSecureChannel?
    private let transport = CaptureNodeTransport()
    private var captureGeneration = UUID()
    private var statusTask: Task<Void, Never>?
    private var previousBatteryMonitoring: Bool?

    private func stopStatusMonitoring() {
        statusTask?.cancel(); statusTask = nil
        if let previousBatteryMonitoring { UIDevice.current.isBatteryMonitoringEnabled = previousBatteryMonitoring }
        previousBatteryMonitoring = nil
    }

    private func startStatusMonitoring() {
        stopStatusMonitoring()
        previousBatteryMonitoring = UIDevice.current.isBatteryMonitoringEnabled
        UIDevice.current.isBatteryMonitoringEnabled = true
        statusTask = Task { @MainActor [weak self] in
            var sequence: UInt64 = 0
            while !Task.isCancelled {
                guard self != nil else { return }
                self?.sendStatus(sequence: sequence)
                sequence &+= 1
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    private func sendStatus(sequence: UInt64) {
        let battery: CaptureNodeStatus.BatteryState
        switch UIDevice.current.batteryState {
        case .unplugged: battery = .unplugged
        case .charging: battery = .charging
        case .full: battery = .full
        default: battery = .unknown
        }
        let thermal: CaptureNodeStatus.ThermalState
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = .nominal
        case .fair: thermal = .fair
        case .serious: thermal = .serious
        case .critical: thermal = .critical
        @unknown default: thermal = .unknown
        }
        let level = Double(UIDevice.current.batteryLevel)
        transport.sendStatus(CaptureNodeStatus(sequence: sequence,
            captureTimeNanoseconds: DispatchTime.now().uptimeNanoseconds,
            batteryFraction: (0...1).contains(level) ? level : nil,
            batteryState: battery, thermalState: thermal, isCapturing: isCapturing))
    }

    private let supportsExternalAdaptiveVideo: Bool
    private var negotiatedVideoQuality = CaptureVideoQuality.standard

    public init(nodeID: UUID? = nil, displayName: String = UIDevice.current.name,
                externalCapabilities: Set<CaptureNodeCapability>? = nil, sendDeviceMotion: Bool = false,
                supportsExternalAdaptiveVideo: Bool = false) {
        self.supportsExternalAdaptiveVideo = supportsExternalAdaptiveVideo
        let motion = sendDeviceMotion && externalCapabilities != nil ? CMMotionManager() : nil
        motionManager = motion?.isDeviceMotionAvailable == true ? motion : nil
        self.externalCapabilities = externalCapabilities?.union(motion?.isDeviceMotionAvailable != true ? [.video, .timeSync] : [.video, .timeSync, .imu])
        self.nodeID = nodeID ?? Self.persistentNodeID(externalInput: externalCapabilities != nil)
        self.displayName = displayName
        discovery.onHostsChanged = { [weak self] hosts in
            Task { @MainActor [weak self] in
                self?.hosts = hosts
                if self?.selectedHostID == nil {
                    self?.selectedHostID = hosts.first?.id
                }
            }
        }
        discovery.onFailure = { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                errorMessage=networkPermissionHint + "\n" + error.localizedDescription
                if channel == nil { status = .failed(error.localizedDescription) }
            }
        }
        let transport=self.transport
        coordinator.onEncodedVideoFrame = { [weak self] frame in
            do {
                try transport.sendVideo(frame)
            } catch {
                self?.failFromAnyQueue(error)
            }
        }
        coordinator.onPose = { pose in
            transport.sendPose(pose)
        }
        coordinator.onDepthPacket = { [weak self] packet in
            do { try transport.sendDepth(packet) } catch { self?.failFromAnyQueue(error) }
        }
        coordinator.onQualityEvent = { [weak self] event in
            do { try transport.sendQuality(event) } catch { self?.failFromAnyQueue(error) }
        }
        // A probe is answered on the same encrypted channel. Dispatch uptime
        // uses the device monotonic clock domain used by ARKit timestamps.
        // This supplies the Node-side timestamps of the four-timestamp exchange.
        coordinator.onEncodingError = { [weak self] error in
            self?.failFromAnyQueue(error)
        }
    }

    private static func persistentNodeID(externalInput: Bool) -> UUID {
        let key = externalInput ? "vpx.externalCaptureNodeID" : "vpx.captureNodeID"
        let defaults = UserDefaults.standard
        if let stored = defaults.string(forKey: key), let id = UUID(uuidString: stored) {
            return id
        }
        let id = UUID()
        defaults.set(id.uuidString, forKey: key)
        return id
    }

    public func startDiscovery() {
        status = .discovering
        errorMessage = nil
        discovery.start(on: networkQueue)
    }

    public func applyPairingPayload(_ payload: String) {
        do {
            let credential = try CapturePairingCredential(qrPayload: payload)
            try CapturePairingCredentialStore.save(credential)
            self.credential = credential
            pairingPayload = payload
            verificationCode = credential.verificationCode
            status = .pairingReady
            errorMessage = nil
        } catch {
            fail(error)
        }
    }

    public func connectSelectedHost() {
        guard let credential else {
            fail(CapturePairingError.invalidCredential)
            return
        }
        guard let host = hosts.first(where: { $0.id == selectedHostID }) else {
            fail(CaptureNodeSessionError.hostNotSelected)
            return
        }

        stopCapture(); stopStatusMonitoring()
        negotiatedVideoQuality = .standard
        transport.setTelemetry(nil); telemetryReady=false
        channel?.cancel()
        let channel = CaptureSecureChannel(endpoint: host.endpoint, credential: credential)
        channel.onStateChanged = { [weak self, weak channel] state in
            Task { @MainActor [weak self] in
                self?.handleChannelState(state, channel: channel)
            }
        }
        channel.onFailure = { [weak self, weak channel] error in
            Task { @MainActor [weak self, weak channel] in
                guard let self, let channel, self.channel === channel else { return }
                fail(error)
            }
        }
        channel.onClockProbe = { [weak channel] probe in
            let receivedAt = DispatchTime.now().uptimeNanoseconds
            let reply = CaptureClockReply(
                hostSendNanoseconds: probe.hostSendNanoseconds,
                nodeReceiveNanoseconds: receivedAt,
                nodeSendNanoseconds: DispatchTime.now().uptimeNanoseconds
            )
            try? channel?.sendClockReply(reply)
        }
        channel.onControlPacket = { [weak self, weak channel] envelope in
            if envelope.kind == .control,
               let command = try? envelope.decodePayload(CaptureNodeControlCommand.self),
               command.action == .suspendMedia || command.action == .resumeMedia {
                Task { @MainActor [weak self, weak channel] in
                    guard let self, let channel, self.channel === channel else { return }
                    do {
                        if command.action == .resumeMedia { requestVideoKeyFrame() }
                        try transport.applyMediaCommand(command)
                    } catch { fail(error) }
                }
                return
            }
            if envelope.kind == .control,
               let command = try? envelope.decodePayload(CaptureNodeControlCommand.self),
               command.action == .setVideoProfile, let quality = command.videoQuality {
                Task { @MainActor [weak self, weak channel] in
                    guard let self, let channel, self.channel === channel else { return }
                    let accepted = externalCapabilities == nil ? coordinator.setVideoQuality(quality)
                        : externalVideoInput?.setVideoQuality(quality) == true
                    if accepted { negotiatedVideoQuality = quality }
                    let result = CaptureMediaControlResult(commandID: command.commandID,
                        suspended: false, videoQuality: quality, accepted: accepted)
                    try? channel.sendControl(CaptureMessageEnvelope(kind: .mediaControlResult, payload: result))
                }
                return
            }
            if envelope.kind == .control,
               let command=try? envelope.decodePayload(CaptureNodeControlCommand.self), command.action == .requestKeyFrame {
                Task { @MainActor [weak self, weak channel] in
                    guard let self, let channel, self.channel === channel else { return }
                    requestVideoKeyFrame()
                }
                return
            }
            guard envelope.kind == .telemetryOffer,
                  let offer=try? envelope.decodePayload(CaptureTelemetryOffer.self) else { return }
            Task { @MainActor [weak self, weak channel] in
                guard let self, let channel, self.channel === channel, let host=channel.remoteHost, offer.port != 0 else { return }
                if !telemetryReady { negotiatedVideoQuality = offer.initialVideoQuality ?? .standard }
                let udp=CaptureDatagramChannel(host: host, port: offer.port, credential: credential,
                    nodeID: nodeID, connectionID: offer.connectionID, queue: networkQueue)
                udp.onFailure = { [weak self, weak channel] error in
                    Task { @MainActor [weak self, weak channel] in
                        guard let self, let channel, self.channel === channel else { return }
                        fail(error)
                    }
                }
                transport.setTelemetry(udp); udp.start(); telemetryReady=true
            }
        }
        self.channel = channel
        transport.setStream(channel)
        status = .connecting
        channel.start(on: networkQueue)
    }

    public func startCapture() {
        guard channel != nil, telemetryReady else {
            fail(CaptureNodeSessionError.notConnected)
            return
        }
        guard !requestingCamera, !isCapturing else { return }
        if externalCapabilities != nil {
            externalCaptureID = UUID()
            startExternalMotion()
            isCapturing = true
            status = .capturing
            requestVideoKeyFrame()
            return
        }
        let generation=UUID(); captureGeneration=generation; requestingCamera=true
        Task { @MainActor [weak self] in
            let granted = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
                ? true : await AVCaptureDevice.requestAccess(for: .video)
            guard let self, captureGeneration == generation else { return }
            requestingCamera=false; cameraDenied = !granted
            guard granted else { errorMessage=permissionText; return }
            do {
                try coordinator.startHEVCEncoding()
                _ = coordinator.setVideoQuality(negotiatedVideoQuality)
                coordinator.start(enableDepth: enableDepth && supportsDepth, enableTracking: enableTracking)
                isCapturing=true; status = .capturing
            } catch { fail(error) }
        }
    }

    private func requestVideoKeyFrame() {
        if externalCapabilities != nil {
            externalVideoInput?.requestKeyFrame()
            onExternalKeyFrameRequested?()
        }
        else { coordinator.requestVideoKeyFrame() }
    }

    /// Creates a bounded VideoToolbox input for native frames in this capture.
    /// Use either this input or submitExternalVideo for the capture's sequence.
    public func makeExternalVideoInput(profile: CaptureVideoProfile = .uhd60HEVC) throws -> ExternalVideoInput {
        guard externalCaptureID != nil, !submittedExternalHEVC else { throw CaptureNodeSessionError.notConnected }
        if let externalVideoInput { return externalVideoInput }
        let transport = self.transport
        let captureID = externalCaptureID
        let input = try ExternalVideoInput(profile: profile, send: { frame in
            try transport.sendVideo(frame)
        }, onError: { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, externalCaptureID == captureID else { return }
                fail(error)
            }
        })
        _ = input.setVideoQuality(negotiatedVideoQuality)
        externalVideoInput = input
        return input
    }

    /// Submit length-prefixed HEVC from the native producer using the device
    /// monotonic clock. The ID is invalidated on stop or loss of connection.
    public func submitExternalVideo(_ frame: CaptureEncodedVideoFrame, captureID: UUID) throws {
        guard externalCaptureID == captureID, externalVideoInput == nil else { return }
        submittedExternalHEVC = true
        try transport.sendVideo(frame)
    }

    public func submitExternalPose(_ pose: CapturePosePacket, captureID: UUID) {
        guard externalCaptureID == captureID, externalCapabilities?.contains(.pose) == true else { return }
        transport.sendPose(pose)
    }

    public func submitExternalDepth(_ depth: CaptureDepthPacket, captureID: UUID) throws {
        guard externalCaptureID == captureID, externalCapabilities?.contains(.depth) == true else { return }
        try transport.sendDepth(depth)
    }

    public func submitExternalQuality(_ event: CaptureQualityEvent, captureID: UUID) throws {
        guard externalCaptureID == captureID, externalCapabilities?.contains(.pose) == true else { return }
        try transport.sendQuality(event)
    }

    private func startExternalMotion() {
        guard let manager = motionManager else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 30
        manager.startDeviceMotionUpdates(using: .xArbitraryZVertical)
        motionTask = Task { @MainActor [weak self] in
            var previous: UInt64 = 0
            while !Task.isCancelled {
                guard let self else { return }
                if let motion = manager.deviceMotion,
                   let time = UInt64(exactly: (motion.timestamp * 1e9).rounded(.towardZero)), time > previous {
                    let q = motion.attitude.quaternion
                    let rate = motion.rotationRate
                    let sample = CaptureMotionSample(captureTimeNanoseconds: time,
                        attitudeQuaternion: [q.x, q.y, q.z, q.w],
                        angularVelocityRadiansPerSecond: [rate.x, rate.y, rate.z])
                    if sample.isValid {
                        transport.sendMotion(sample)
                        previous = time
                    }
                }
                do { try await Task.sleep(for: .milliseconds(33)) } catch { return }
            }
        }
    }

    public func stopCapture() {
        motionTask?.cancel()
        motionTask = nil
        motionManager?.stopDeviceMotionUpdates()
        captureGeneration=UUID(); requestingCamera=false
        submittedExternalHEVC = false
        externalVideoInput?.stop()
        externalVideoInput = nil
        externalCaptureID = nil
        if externalCapabilities == nil {
            coordinator.stop()
            coordinator.stopHEVCEncoding()
        }
        isCapturing = false
        status = channel == nil ? .idle : .connected
    }

    public func stop() {
        stopCapture(); stopStatusMonitoring()
        channel?.cancel()
        channel = nil
        transport.setStream(nil); transport.setTelemetry(nil); telemetryReady=false
        discovery.stop()
        status = .idle
    }

    private func handleChannelState(
        _ state: CaptureSecureChannelState,
        channel: CaptureSecureChannel?
    ) {
        guard let channel, self.channel === channel else { return }
        switch state {
        case .ready:
            do {
                let hello = CaptureNodeHello(
                    nodeID: nodeID,
                    displayName: displayName,
                    capabilities: capabilities, supportsAdaptiveVideo: externalCapabilities == nil || supportsExternalAdaptiveVideo
                )
                try channel.sendControl(CaptureMessageEnvelope(kind: .hello, payload: hello))
                status = .connected
                startStatusMonitoring()
            } catch {
                fail(error)
            }
        case .failed(let message), .waiting(let message):
            fail(CaptureNodeSessionError.connection(message))
        case .cancelled:
            stopCapture(); stopStatusMonitoring(); transport.setTelemetry(nil); telemetryReady=false
            self.channel=nil; transport.setStream(nil); status = .idle
        case .setup, .preparing:
            status = .connecting
        }
    }

    private nonisolated func failFromAnyQueue(_ error: Error) {
        Task { @MainActor [weak self] in
            self?.fail(error)
        }
    }

    private func fail(_ error: Error) {
        stopCapture(); stopStatusMonitoring()
        let old=channel; channel=nil; transport.setStream(nil); transport.setTelemetry(nil); telemetryReady=false; old?.cancel()
        errorMessage = error.localizedDescription
        status = .failed(error.localizedDescription)
    }
    private var capabilities: Set<CaptureNodeCapability> {
        if let externalCapabilities { return externalCapabilities }
        var result: Set<CaptureNodeCapability> = [.video, .timeSync, .lensMetadata]
        if enableTracking && IPhoneCaptureCoordinator.supportsTracking {
            result.insert(.pose)
            if coordinator.supportsMotion { result.insert(.imu) }
            if enableDepth && supportsDepth { result.insert(.depth) }
        }
        return result
    }
    private var permissionText: String {
        switch language {
        case .english: "Allow Camera in Settings to capture video. Motion is optional. Allow Local Network to find and connect to your Mac."
        case .japanese: "撮影には設定でカメラを許可してください。モーションは任意です。Macの検索・接続にはローカルネットワークを許可してください。"
        case .chineseSimplified: "请在设置中允许相机以采集视频。运动权限为可选。查找和连接Mac需要允许本地网络。"
        }
    }
    public var networkPermissionHint: String { permissionText }
    public func openSettings() {
        guard let url=URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}

private enum CaptureNodeSessionError: LocalizedError {
    case hostNotSelected
    case notConnected
    case connection(String)

    var errorDescription: String? {
        switch self {
        case .hostNotSelected: "Select a VPX Studio Host before connecting."
        case .notConnected: "Connect to a VPX Studio Host before starting capture."
        case .connection(let message): message
        }
    }
}

public struct CaptureNodeControlView: View {
    @Bindable private var model: CaptureNodeSessionModel
    @State private var showsScanner = false
    private let stopOnDisappear: Bool
    private let requiresWorldTracking: Bool

    public init(model: CaptureNodeSessionModel, stopOnDisappear: Bool = true, requiresWorldTracking: Bool = false) {
        self.requiresWorldTracking = requiresWorldTracking
        self.stopOnDisappear = stopOnDisappear
        _model = Bindable(model)
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                statusCard
                hostCard
                pairingCard
                captureCard
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 20)
        }
        .sheet(isPresented: $showsScanner) {
            QRCodeScanner { payload in
                showsScanner = false
                model.applyPairingPayload(payload)
            }
        }
        .onDisappear { if stopOnDisappear { model.stop() } }
    }

    private var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 4) {
                Text(text(.title)).font(.title2.weight(.semibold))
                Text(text(.subtitle)).font(.footnote).foregroundStyle(.secondary)
            }
            Spacer(minLength: 16)
            Picker(text(.language), selection: $model.language) {
                ForEach(CaptureNodeLanguage.allCases) { language in
                    Text(language.name).tag(language)
                }
            }
            .labelsHidden()
        }
    }

    private var statusCard: some View {
        card(title: text(.connection)) {
            HStack {
                Image(systemName: statusIcon)
                    .foregroundStyle(statusColor)
                Text(statusText).font(.body.weight(.medium))
                Spacer()
            }
            if let errorMessage = model.errorMessage {
                Text(errorMessage).font(.footnote).foregroundStyle(.red)
            }
            Button { model.openSettings() } label: { Image(systemName: "gearshape") }
                .accessibilityLabel(text(.settings))
                .help(model.networkPermissionHint)
            if model.cameraDenied { Text(model.networkPermissionHint).font(.footnote) }
        }
    }

    private var hostCard: some View {
        card(title: text(.host)) {
            Button(text(.findHosts)) { model.startDiscovery() }
                .buttonStyle(.bordered)
            if model.hosts.isEmpty {
                Text(text(.noHosts)).font(.footnote).foregroundStyle(.secondary)
            } else {
                Picker(text(.host), selection: $model.selectedHostID) {
                    ForEach(model.hosts) { host in
                        Text(host.name).tag(Optional(host.id))
                    }
                }
                Button(text(.connect)) { model.connectSelectedHost() }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.selectedHostID == nil || model.verificationCode == nil)
            }
        }
    }

    private var pairingCard: some View {
        card(title: text(.pairing)) {
            if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                Button(text(.scanQR)) { showsScanner = true }
                    .buttonStyle(.bordered)
            }
            TextField(text(.pairingPayload), text: $model.pairingPayload, axis: .vertical)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
            Button(text(.applyPairing)) { model.applyPairingPayload(model.pairingPayload) }
                .buttonStyle(.bordered)
                .disabled(model.pairingPayload.isEmpty)
            if let verificationCode = model.verificationCode {
                VStack(alignment: .leading, spacing: 4) {
                    Text(text(.confirmCode)).font(.caption).foregroundStyle(.secondary)
                    Text(verificationCode).font(.title3.monospacedDigit().weight(.semibold))
                }
            }
        }
    }

    private var captureCard: some View {
        card(title: text(.capture)) {
            if !model.usesExternalInput {
                if !requiresWorldTracking {
                    Toggle(text(.tracking), isOn: $model.enableTracking)
                        .disabled(model.configurationLocked || !IPhoneCaptureCoordinator.supportsTracking)
                }
                Toggle(text(.depth), isOn: $model.enableDepth).disabled(model.configurationLocked || !model.supportsDepth)
            }
            Button(model.isCapturing ? text(.stopCapture) : text(.startCapture)) {
                model.isCapturing ? model.stopCapture() : model.startCapture()
            }
            .buttonStyle(.borderedProminent)
            .tint(model.isCapturing ? .red : .accentColor)
            .disabled(!isConnected || !model.telemetryReady || model.requestingCamera)
        }
    }

    private func card<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 16)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private var isConnected: Bool {
        switch model.status {
        case .connected, .capturing: true
        default: false
        }
    }

    private var statusIcon: String {
        switch model.status {
        case .capturing: "record.circle.fill"
        case .connected: "checkmark.circle.fill"
        case .discovering, .connecting, .pairingReady: "arrow.triangle.2.circlepath"
        case .failed: "exclamationmark.triangle.fill"
        case .idle: "circle"
        }
    }

    private var statusColor: Color {
        switch model.status {
        case .capturing: .red
        case .connected: .green
        case .discovering, .connecting, .pairingReady: .orange
        case .failed: .red
        case .idle: .secondary
        }
    }

    private var statusText: String {
        switch model.status {
        case .idle: text(.idle)
        case .discovering: text(.discovering)
        case .pairingReady: text(.pairingReady)
        case .connecting: text(.connecting)
        case .connected: text(.connected)
        case .capturing: text(.capturing)
        case .failed: text(.failed)
        }
    }

    private enum Key {
        case title, subtitle, language, connection, host, findHosts, noHosts, connect
        case pairing, scanQR, pairingPayload, applyPairing, confirmCode
        case capture, startCapture, stopCapture
        case tracking, depth, settings
        case idle, discovering, pairingReady, connecting, connected, capturing, failed
    }

    private func text(_ key: Key) -> String {
        let english: [Key: String] = [
            .tracking: "AR Tracking", .depth: "LiDAR Depth", .settings: "Settings",
            .title: "Capture Node", .subtitle: "Secure iPhone input for VPX Studio", .language: "Language",
            .connection: "Connection", .host: "Mac Host", .findHosts: "Find Hosts", .noHosts: "No VPX Studio Hosts found.", .connect: "Connect",
            .pairing: "Pairing", .scanQR: "Scan QR Code", .pairingPayload: "Pairing QR payload", .applyPairing: "Apply Pairing", .confirmCode: "Verify this code on the Mac",
            .capture: "Capture", .startCapture: "Start Capture", .stopCapture: "Stop Capture",
            .idle: "Idle", .discovering: "Discovering Hosts", .pairingReady: "Pairing ready", .connecting: "Connecting", .connected: "Connected", .capturing: "Capturing", .failed: "Connection failed"
        ]
        let japanese: [Key: String] = [
            .tracking: "ARトラッキング", .depth: "LiDAR深度", .settings: "設定",
            .title: "Capture Node", .subtitle: "VPX Studio用の安全なiPhone入力", .language: "言語",
            .connection: "接続", .host: "Mac Host", .findHosts: "Hostを検索", .noHosts: "VPX Studio Hostが見つかりません。", .connect: "接続",
            .pairing: "ペアリング", .scanQR: "QRコードをスキャン", .pairingPayload: "ペアリングQRペイロード", .applyPairing: "ペアリングを適用", .confirmCode: "Macに表示されたコードと照合してください",
            .capture: "キャプチャ", .startCapture: "キャプチャ開始", .stopCapture: "キャプチャ停止",
            .idle: "待機中", .discovering: "Hostを検索中", .pairingReady: "ペアリング準備完了", .connecting: "接続中", .connected: "接続済み", .capturing: "キャプチャ中", .failed: "接続に失敗しました"
        ]
        let chinese: [Key: String] = [
            .tracking: "AR跟踪", .depth: "LiDAR深度", .settings: "设置",
            .title: "采集节点", .subtitle: "为VPX Studio提供安全的iPhone输入", .language: "语言",
            .connection: "连接", .host: "Mac主机", .findHosts: "查找主机", .noHosts: "未找到VPX Studio主机。", .connect: "连接",
            .pairing: "配对", .scanQR: "扫描二维码", .pairingPayload: "配对二维码内容", .applyPairing: "应用配对", .confirmCode: "请与Mac上显示的代码核对",
            .capture: "采集", .startCapture: "开始采集", .stopCapture: "停止采集",
            .idle: "空闲", .discovering: "正在查找主机", .pairingReady: "配对已就绪", .connecting: "正在连接", .connected: "已连接", .capturing: "采集中", .failed: "连接失败"
        ]
        return switch model.language {
        case .english: english[key]!
        case .japanese: japanese[key]!
        case .chineseSimplified: chinese[key]!
        }
    }
}

@available(iOS 16.0, *)
private struct QRCodeScanner: UIViewControllerRepresentable {
    let onCode: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }

    func updateUIViewController(_ uiViewController: DataScannerViewController, context: Context) {}

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onCode: (String) -> Void

        init(onCode: @escaping (String) -> Void) {
            self.onCode = onCode
        }

        func dataScanner(
            _ dataScanner: DataScannerViewController,
            didAdd addedItems: [RecognizedItem],
            allItems: [RecognizedItem]
        ) {
            for item in addedItems {
                guard case .barcode(let barcode) = item,
                      let payload = barcode.payloadStringValue else { continue }
                dataScanner.stopScanning()
                onCode(payload)
                return
            }
        }
    }
}

struct CaptureNodeControlView_Previews: PreviewProvider {
    static var previews: some View {
        Group {
            CaptureNodeControlView(model: CaptureNodeSessionModel())
                .previewDevice("iPhone SE (3rd generation)")
            CaptureNodeControlView(model: CaptureNodeSessionModel())
                .previewDevice("iPhone 16 Pro Max")
        }
    }
}
#endif
