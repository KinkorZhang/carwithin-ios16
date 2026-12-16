import Foundation

/// Main-queue session for the direct accessory transport.
final class SameDeviceProbe {
    private let transport = DirectAccessoryTransport()
    private var parser = IAP2Parser()
    private var generation = UUID()
    private var active = false
    private var linked = false
    private var authenticated = false
    private var identified = false
    private var sequence: UInt8 = 0x10
    private var acknowledgement: UInt8 = 0
    private var lastPayloadSequence: UInt8?
    private var session: UInt8 = 1
    private var identity: AccessoryIdentity?
    private var configuration: ReceiverConfiguration?
    private var messageBytes = Data()
    private var requested = false
    private var recoveryScheduled = false
    private var milestone: CarPlayMediaSession.StartupMilestone?
    private var controlVerified = false
    private var receivedVideo = false
    private var expectsLocalControl = true
    // Keep the iAP2 0x4301 request behind the actual AirPlay Bonjour announcement.
    private var bonjourReady = false
    private var bonjourAt: TimeInterval?
    private var pendingStart: ReceiverConfiguration?
    private var delayScheduled = false
    var startDelay: TimeInterval = 2.0
    var firstSendIncludesWiFi = true
    var onLog: ((String) -> Void)?
    var onFinished: ((String) -> Void)?
    var onStage: ((String) -> Void)?
    /// 0x4301 已发出但 iPhone 始终没有回连控制通道时，请求上层清理 AirPlay 身份并从 Bonjour 阶段完整重建会话。
    var onRecoveryRequested: (() -> Void)?

    var controlConnectionVerified: Bool { controlVerified }
    var hasReceivedVideo: Bool { receivedVideo }

    func start(configuration: ReceiverConfiguration, identity: AccessoryIdentity, expectsLocalControl: Bool = true) {
        stop(); active = true; self.identity = identity; self.configuration = configuration
        self.expectsLocalControl = expectsLocalControl
        let run = generation
        transport.onData = { [weak self] data in self?.receive(data) }
        do {
            // Use transport type 2 for a Wi-Fi accessory connection.
            try transport.start(withIdentifier: configuration.deviceID, transportType: 2)
            stage(CWL("已创建本机配件端点（传输类型 2），正在建立 iAP2"))
            try transport.send(IAP2Packet.presence)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self, self.active, self.generation == run else { return }
                do {
                    let syn = IAP2Packet(control: 0x80, sequence: self.sequence, acknowledgement: 0, session: 0,
                        payload: Data([1, 5, 8, 0, 7, 0xd0, 0, 0xfa, 3, 3, 1, 0, 1]))
                    try self.transport.send(syn.encoded())
                } catch { self.finish(CWL("本机传输写入失败：{1}", [String(describing: error.localizedDescription)])) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                guard let self, self.active, self.generation == run, !self.requested, !self.controlVerified else { return }
                // Older iPhones may finish identification before announcing CarPlay availability.
                // Keep the existing outer deadline and wait for the real availability notification.
                if self.linked && self.authenticated && self.identified { return }
                self.finish(CWL("会话启动超时（链路={1}，认证={2}，识别={3}）", [String(describing: self.linked), String(describing: self.authenticated), String(describing: self.identified)]))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 45) { [weak self] in
                guard let self, self.active, self.generation == run else { return }
                if self.receivedVideo { return }
                if !self.requested && !self.controlVerified {
                    self.finish(CWL("配件识别已完成，iPhone 尚未允许启动 CarPlay。"))
                } else if self.expectsLocalControl && !self.controlVerified {
                    if configuration.usesLocalIOS16Compatibility && self.milestone == nil {
                        self.finish(CWL("已请求启动 CarPlay，45 秒内未收到控制连接。请检查 Wi-Fi 后重试。"))
                    } else {
                        self.finish(CWL("CarPlay 控制连接尚未通过验证，请检查 Wi-Fi 后重试。"))
                    }
                } else if self.expectsLocalControl {
                    if #available(iOS 17, *) { return }
                    switch self.milestone {
                    case .record:
                        self.finish(CWL("CarPlay 已开始会话，但 45 秒内未请求视频流。"))
                    case .screenSetup:
                        self.finish(CWL("CarPlay 已请求视频流，但 45 秒内未连接视频通道。"))
                    case .videoTCP:
                        self.finish(CWL("CarPlay 视频通道已连接，但 45 秒内未收到首个关键帧。"))
                    default:
                        self.finish(CWL("CarPlay 控制连接已通过验证，但 45 秒内未收到首帧。"))
                    }
                }
            }
        } catch { finish(CWL("本机传输失败：{1}", [String(describing: error.localizedDescription)])) }
    }
    func stop() {
        active = false; generation = UUID(); transport.stop(); transport.onData = nil; parser = IAP2Parser()
        identity = nil; configuration = nil; messageBytes = Data(); sequence = 0x10; acknowledgement = 0
        session = 1; lastPayloadSequence = nil; linked = false; authenticated = false; identified = false; requested = false; controlVerified = false; receivedVideo = false
        recoveryScheduled = false
        milestone = nil
        bonjourReady = false; bonjourAt = nil; pendingStart = nil; delayScheduled = false
    }
    func noteStartupMilestone(_ next: CarPlayMediaSession.StartupMilestone) {
        guard active, expectsLocalControl, !receivedVideo,
              next.rawValue > (milestone?.rawValue ?? -1) else { return }
        milestone = next
    }
    func didVerifyControl() {
        guard active, !controlVerified else { return }
        controlVerified = true
        stage(CWL("CarPlay 控制连接已验证，等待视频"))
    }
    func didReceiveVideo() {
        guard active else { return }
        receivedVideo = true
    }
    private func requestSession(_ configuration: ReceiverConfiguration, includeWiFi: Bool) throws {
        let wifi = includeWiFi
            ? try AccessoryMessages.WiFi(ssid: configuration.ssid, password: configuration.password, channel: configuration.wifiChannel)
            : nil
        onLog?(CWL("0x4301 参数：地址 {1}:{2}，Wi-Fi 参数组 {3}",
            [String(describing: configuration.address), String(describing: configuration.port),
             String(describing: includeWiFi ? CWL("包含") : CWL("省略"))]))
        try send(AccessoryMessages.startSession(address: configuration.address, port: configuration.port,
            deviceID: configuration.deviceID, wifi: wifi))
    }

    /// Called after NWListener confirms that the _airplay._tcp record is registered.
    func bonjourDidRegister() {
        if bonjourAt == nil { bonjourAt = ProcessInfo.processInfo.systemUptime }
        bonjourReady = true
        guard active, !controlVerified, let pendingStart else { return }
        self.pendingStart = nil
        scheduleStart(pendingStart, generation: generation)
    }

    private func scheduleStart(_ configuration: ReceiverConfiguration, generation run: UUID) {
        guard active, generation == run, !controlVerified else { return }
        guard bonjourReady, let registeredAt = bonjourAt else {
            onLog?(CWL("CarPlay 已可用，但 AirPlay Bonjour 尚未就绪，暂缓 0x4301"))
            return
        }
        let wait = registeredAt + max(0, startDelay) - ProcessInfo.processInfo.systemUptime
        if wait > 0.05 {
            guard !delayScheduled else { return }
            delayScheduled = true
            onLog?(CWL("等待 AirPlay 通告稳定后发送 0x4301，还需 {1} 毫秒",
                [String(Int(wait * 1000))]))
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self else { return }
                self.delayScheduled = false
                self.beginStart(configuration, generation: run)
            }
            return
        }
        beginStart(configuration, generation: run)
    }

    private func beginStart(_ configuration: ReceiverConfiguration, generation run: UUID) {
        guard active, generation == run, !controlVerified, !requested else { return }
        do {
            try requestSession(configuration, includeWiFi: firstSendIncludesWiFi)
        } catch {
            finish(CWL("会话请求失败：{1}", [String(describing: error.localizedDescription)]))
            return
        }
        requested = true
        stage(CWL("已请求在 {1}:{2} 启动 CarPlay，会话正在等待 TCP 连接",
            [String(describing: configuration.address), String(describing: configuration.port)]))
        // Retry only once, changing the Wi-Fi group instead of repeatedly sending identical 0x4301 packets.
        if expectsLocalControl {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, self.active, self.generation == run, self.requested, !self.controlVerified else { return }
                do {
                    self.onLog?(CWL("5 秒内没有 CarPlay TCP 连接，改为省略 Wi-Fi 参数组重试一次"))
                    try self.requestSession(configuration, includeWiFi: !self.firstSendIncludesWiFi)
                } catch {
                    self.onLog?(CWL("无线参数组切换重试失败：{1}", [String(describing: error.localizedDescription)]))
                }
            }
            for delay in [3.0, 7.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.active, self.generation == run, !self.controlVerified else { return }
                    let addresses = ReceiverConfiguration.localIPv4Addresses()
                    self.onLog?(CWL("已等 {1} 秒仍无控制连接；本机 IPv4：{2}",
                        [String(format: "%.1f", delay), addresses.isEmpty ? CWL("无") : addresses.joined(separator: "、")]))
                }
            }
            // 仅重发 0x4301 不足以让 iOS 放弃旧的 CarPlay 会话。
            // 两个 Wi-Fi 参数组都失败后，重置 AirPlay 身份并从 Bonjour 注册阶段重建 iAP2。
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                guard let self, self.active, self.generation == run, self.requested,
                      !self.controlVerified, !self.recoveryScheduled else { return }
                self.recoveryScheduled = true
                self.onLog?(CWL("0x4301 后 8 秒仍无控制连接，请求重置 AirPlay 身份并重建 iAP2/Bonjour"))
                self.stop()
                self.onRecoveryRequested?()
            }
        }
    }
    private func stage(_ message: String) { onLog?(message); onStage?(message) }
    private func finish(_ message: String) { onLog?(message); stop(); onFinished?(message) }
    private func ack() throws {
        try transport.send(IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement, session: 0).encoded())
    }
    private func send(_ message: IAP2Message) throws {
        sequence &+= 1
        try transport.send(IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement,
            session: session, payload: message.encoded()).encoded())
        onLog?(String(format: CWL("发送 iAP2 消息 0x%04X"), message.id))
    }
    private func receive(_ data: Data) {
        guard active else { return }
        do {
            for event in try parser.append(data) {
                switch event {
                case .presence: onLog?(CWL("本机 iOS 服务已响应 iAP2 在线探测"))
                case .packet(let packet):
                    acknowledgement = packet.sequence
                    if packet.control & 0x20 != 0 { throw ProtocolError.malformed(CWL("iOS 重置了 iAP2 链路")) }
                    if packet.control & 0x80 != 0 {
                        guard packet.payload.count >= 13 else { throw ProtocolError.malformed(CWL("iAP2 SYN 长度不足")) }
                        session = packet.payload[packet.payload.startIndex + 10]
                        linked = true; try ack(); stage(CWL("本机 iAP2 链路已连接，正在等待配件认证"))
                        continue
                    }
                    guard linked, packet.session == session, !packet.payload.isEmpty else { continue }
                    try ack()
                    if lastPayloadSequence == packet.sequence { continue }
                    lastPayloadSequence = packet.sequence
                    guard messageBytes.count + packet.payload.count <= 65535 else { throw ProtocolError.limitExceeded(CWL("iAP2 控制消息重组")) }
                    messageBytes.append(packet.payload)
                    while messageBytes.count >= 6 {
                        let count = Int(messageBytes[messageBytes.startIndex + 2]) * 256 + Int(messageBytes[messageBytes.startIndex + 3])
                        guard count >= 6 else { throw ProtocolError.malformed(CWL("控制消息长度")) }
                        guard messageBytes.count >= count else { break }
                        let message = try IAP2Message.parse(Data(messageBytes.prefix(count)))
                        messageBytes = Data(messageBytes.dropFirst(count))
                        try handle(message)
                        if !active { return }
                    }
                }
            }
        } catch { finish(CWL("本机配件会话失败：{1}", [String(describing: error.localizedDescription)])) }
    }
    private func handle(_ message: IAP2Message) throws {
        guard let identity, let configuration else { return }
        onLog?(String(format: CWL("收到 iAP2 消息 0x%04X"), message.id))
        switch message.id {
        case 0xaa00:
            try send(IAP2Message(id: 0xaa01, parameters: [IAP2Parameter(id: 0, value: identity.certificateChain)]))
        case 0xaa02:
            guard let challenge = message.parameters.first(where: { $0.id == 0 })?.value else { throw ProtocolError.malformed(CWL("缺少认证挑战")) }
            try send(IAP2Message(id: 0xaa03, parameters: [IAP2Parameter(id: 0, value: identity.sign(challenge: challenge))]))
        case 0xaa04: finish(CWL("iOS 拒绝了配件认证（0xAA04）"))
        case 0xaa05: authenticated = true; stage(CWL("iOS 已接受配件认证"))
        case 0x1d00: try send(AccessoryMessages.identification(name: configuration.name, deviceID: configuration.deviceID))
        case 0x1d02: identified = true; stage(CWL("iOS 已接受配件识别，正在等待 CarPlay 可用通知"))
        case 0x1d03:
            let rejected = message.parameters.map { String(format: "%04X:%@", $0.id, $0.value.prefix(32).map { String(format: "%02X", $0) }.joined()) }.joined(separator: ",")
            finish(CWL("iOS 拒绝了配件识别（0x1D03）：{1}", [String(describing: rejected)]))
        case 0x4300:
            guard authenticated, identified else { throw ProtocolError.malformed(CWL("认证或识别完成前收到 CarPlay 可用通知")) }
            for group in message.parameters {
                let nested = try IAP2Parameter.parse(group.value)
                if let value = nested.first(where: { $0.id == 0 })?.value.first {
                    onLog?(CWL("CarPlay 可用传输 {1}：{2}", [String(describing: group.id), String(describing: value)]))
                }
            }
            if controlVerified || (!expectsLocalControl && requested) { requested = true; return }
            guard !requested, pendingStart == nil else { return }
            if !expectsLocalControl {
                do {
                    try requestSession(configuration, includeWiFi: firstSendIncludesWiFi)
                    requested = true
                    stage(CWL("已向 {1}（{2}:{3}）请求 CarPlay。请保持此 App 运行并查看 iPad 画面。", [String(describing: configuration.name), String(describing: configuration.address), String(describing: configuration.port)]))
                } catch { finish(CWL("会话请求失败：{1}", [String(describing: error.localizedDescription)])) }
                return
            }
            pendingStart = configuration
            scheduleStart(configuration, generation: generation)
        default: onLog?(String(format: CWL("未处理的配件消息 0x%04X"), message.id))
        }
    }
}
