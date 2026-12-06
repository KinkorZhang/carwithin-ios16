import Foundation

/// 记录「上一次 CarPlay 会话是否真的建立过」，用来判断再次启动前是否需要先发停止请求。
/// 进程被杀时这个标记会留在磁盘上，下一次启动正好可以把残留会话显式关掉。
enum CarPlaySessionJournal {
    private static let key = "carPlaySessionWasLive"
    static var sessionWasLive: Bool {
        get { UserDefaults.standard.bool(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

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
    private var controlConnected = false
    private var expectsLocalControl = true
    /// 0x4301 发出后 45 秒内没有控制连接时的复查计时器（每秒一次，静默）。
    /// 注意：不能在这里调用 finish()/stop()——那会把整个配件会话拆掉，
    /// 之后再来的控制连接就没人接，画面也就起不来。这里只做提醒。
    private var controlWatchdog: DispatchSourceTimer?
    private var controlWarningLogged = false
    private var controlConnectAt: Date?
    private var didReportControlLate = false

    /// 同一次启动内允许重建几次本机配件端点。iOS 的 CarPlay 会话状态是按配件端点缓存的，
    /// 上一次异常收尾后新会话会被忽略；换一个端点标识 + 显式停止旧会话通常就能恢复，不必重启手机。
    private let maxAttempts = 3
    private var attemptIndex = 0
    private var baseDeviceID = ""
    private var activeDeviceID = ""

    /// 重建前等待系统回 0x4304 的挂起点：收到确认提前触发，2 秒没回就按超时兜底。
    private var stopAckHandler: (() -> Void)?
    private var teardownToken: UUID?
    /// 重建流程期间发出的 0x4301 不算「会话失败」，静默重发。
    private var suppressSendLog = false

    var onLog: ((String) -> Void)?
    var onFinished: ((String) -> Void)?
    var onStage: ((String) -> Void)?

    func start(configuration: ReceiverConfiguration, identity: AccessoryIdentity, expectsLocalControl: Bool = true) {
        stop(); active = true; self.identity = identity; self.configuration = configuration
        self.expectsLocalControl = expectsLocalControl
        self.baseDeviceID = configuration.deviceID
        self.attemptIndex = 0
        beginAttempt()
    }

    /// 建立一次本机配件端点并跑完整条 iAP2 握手。重试时整段重来，但换一个端点标识。
    private func beginAttempt() {
        guard active, let configuration else { return }
        let run = UUID()
        generation = run
        transport.stop()
        parser = IAP2Parser()
        messageBytes = Data()
        sequence = 0x10; acknowledgement = 0; session = 1
        lastPayloadSequence = nil
        linked = false; authenticated = false; identified = false
        requested = false; controlConnected = false
        activeDeviceID = Self.rotatedDeviceID(baseDeviceID, attempt: attemptIndex)

        transport.onData = { [weak self] data in self?.receive(data) }
        do {
            // Use transport type 2 for a Wi-Fi accessory connection.
            try transport.start(withIdentifier: activeDeviceID, transportType: 2)
            stage(CWL("已创建本机配件端点（传输类型 2，第 {1}/3 次 · {2}），正在建立 iAP2",
                      [String(describing: attemptIndex + 1), String(describing: activeDeviceID)]))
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
                guard let self, self.active, self.generation == run, !self.requested else { return }
                // Older iPhones may finish identification before announcing CarPlay availability.
                // Keep the existing outer deadline and wait for the real availability notification.
                if self.linked && self.authenticated && self.identified { return }
                self.finish(CWL("会话启动超时（链路={1}，认证={2}，识别={3}）", [String(describing: self.linked), String(describing: self.authenticated), String(describing: self.identified)]))
            }
            // 45 秒仍没拿到控制连接：不再拆会话，而是先停掉系统里残留的 CarPlay 会话，
            // 换一个配件端点标识重来。这一步是「不必重启 iPhone」的关键。
            DispatchQueue.main.asyncAfter(deadline: .now() + 45) { [weak self] in
                guard let self, self.active, self.generation == run else { return }
                if !self.requested {
                    self.finish(CWL("配件识别已完成，iPhone 尚未允许启动 CarPlay。"))
                    return
                }
                self.handleControlTimeout(run)
            }
        } catch { finish(CWL("本机传输失败：{1}", [String(describing: error.localizedDescription)])) }
    }

    func stop() {
        guard active else { stopOnQueue(); return }
        // 只要链路还活着、且已经走到「请求 CarPlay」这一步，就显式让系统结束会话。
        // 不能只看 controlConnected：会话可能在 7000 之前就被系统挂住，那种僵尸会话
        // 正是下一次启动收不到控制连接的元凶。
        if controlConnected || requested {
            if (try? send(IAP2Message(id: 0x4303, parameters: []))) != nil {
                onLog?(CWL("已请求系统停止 CarPlay 会话（0x4303）"))
            }
            // 只有真的连上过才保留标记，留给下一次启动再补一刀。
            CarPlaySessionJournal.sessionWasLive = controlConnected
        }
        stopOnQueue()
    }

    func didConnectControl() {
        guard active else { return }
        controlConnected = true
        CarPlaySessionJournal.sessionWasLive = true
        controlWatchdog?.cancel(); controlWatchdog = nil
        controlConnectAt = Date()
        if controlWarningLogged && !didReportControlLate {
            didReportControlLate = true
            stage(CWL("控制连接比预期晚到，但已成功建立，会话继续"))
        }
        stage(CWL("CarPlay 控制连接已建立，正在协商会话"))
    }

    /// 控制连接迟迟不来：先无条件把旧会话停掉，等系统确认释放后换一个配件端点标识重来。
    private func handleControlTimeout(_ run: UUID) {
        guard active, generation == run, expectsLocalControl, !controlConnected else { return }
        guard attemptIndex + 1 < maxAttempts else {
            CarPlaySessionJournal.sessionWasLive = false
            finish(CWL("已自动重建 CarPlay 会话 3 次，仍未收到控制连接。可先在系统设置里关掉蓝牙再打开后重试；仍不行再重启 iPhone。"))
            return
        }
        attemptIndex += 1
        stage(CWL("CarPlay 控制连接超时，正在重建会话（第 {1}/3 次）…", [String(describing: attemptIndex + 1)]))

        // 不再依赖本地标记：它只能证明「我们这边连上过」，证明不了 carplayd 有没有留着会话。
        // 只要 iAP2 链路在，就先发 0x4303，让系统自己把旧会话清掉。
        var askedStop = false
        if linked || requested {
            if (try? send(IAP2Message(id: 0x4303, parameters: []))) != nil {
                onLog?(CWL("已请求系统停止上一次 CarPlay 会话（0x4303），等待释放"))
                askedStop = true
            }
        } else {
            onLog?(CWL("iAP2 链路尚未建立，跳过停止请求，直接重建配件端点"))
        }
        CarPlaySessionJournal.sessionWasLive = false

        let token = UUID()
        teardownToken = token
        generation = token

        let rebuild: () -> Void = { [weak self] in
            guard let self, self.active, self.teardownToken == token else { return }
            self.teardownToken = nil
            self.stopAckHandler = nil
            self.transport.onData = nil
            self.transport.stop()
            self.beginAttempt()
        }

        guard askedStop else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { rebuild() }
            return
        }

        // 收到 0x4304 说明系统已经放掉旧会话，提前重建；否则最多等 2 秒。
        stopAckHandler = { [weak self] in
            guard let self, self.active, self.teardownToken == token else { return }
            self.stopAckHandler = nil
            self.onLog?(CWL("系统已释放上一次会话，立即重建配件端点"))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { rebuild() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self, self.active, self.teardownToken == token else { return }
            self.onLog?(CWL("等待 0x4304 超时，直接重建配件端点"))
            rebuild()
        }
    }

    /// 每次重试换一个端点标识：CarPlay 的会话缓存是按配件来的，换标识等于换一台「新配件」。
    private static func rotatedDeviceID(_ base: String, attempt: Int) -> String {
        guard attempt > 0 else { return base }
        var parts = base.split(separator: ":").map(String.init)
        guard parts.count == 6, var tail = UInt8(parts[5], radix: 16) else { return base }
        var candidate = (tail & 0xFC) | UInt8(attempt & 0x03)
        if candidate == tail { candidate = (tail & 0xFC) | UInt8((attempt + 1) & 0x03) }
        tail = candidate
        parts[5] = String(format: "%02X", tail)
        return parts.joined(separator: ":")
    }

    private func stopOnQueue() {
        active = false; generation = UUID(); transport.stop(); transport.onData = nil; parser = IAP2Parser()
        identity = nil; configuration = nil; messageBytes = Data(); sequence = 0x10; acknowledgement = 0
        session = 1; lastPayloadSequence = nil; linked = false; authenticated = false; identified = false; requested = false; controlConnected = false
        controlWatchdog?.cancel(); controlWatchdog = nil; controlWarningLogged = false
        controlConnectAt = nil; didReportControlLate = false
        attemptIndex = 0; activeDeviceID = ""
        stopAckHandler = nil; teardownToken = nil
    }

    private func requestSession(_ configuration: ReceiverConfiguration) throws {
        let wifi = try AccessoryMessages.WiFi(ssid: configuration.ssid, password: configuration.password, channel: configuration.wifiChannel)
        // 本机模式优先用 accessoryAddress（iPhone 当前 Wi-Fi 网段的地址）。
        let address = configuration.accessoryAddress.isEmpty ? configuration.address : configuration.accessoryAddress
        try send(AccessoryMessages.startSession(address: address, port: configuration.port,
            deviceID: activeDeviceID.isEmpty ? configuration.deviceID : activeDeviceID, wifi: wifi))
    }

    private func stage(_ message: String) { onLog?(message); onStage?(message) }
    private func finish(_ message: String) { onLog?(message); stopOnQueue(); onFinished?(message) }
    private func ack() throws {
        try transport.send(IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement, session: 0).encoded())
    }
    private func send(_ message: IAP2Message) throws {
        sequence &+= 1
        try transport.send(IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement,
            session: session, payload: message.encoded()).encoded())
        if !suppressSendLog { onLog?(String(format: CWL("发送 iAP2 消息 0x%04X"), message.id)) }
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
        case 0x1d00:
            try send(AccessoryMessages.identification(name: configuration.name,
                deviceID: activeDeviceID.isEmpty ? configuration.deviceID : activeDeviceID,
                serial: String(format: "SN%06d", attemptIndex + 1)))
        case 0x1d02: identified = true; stage(CWL("iOS 已接受配件识别，正在等待 CarPlay 可用通知"))
        case 0x1d03:
            let rejected = message.parameters.map { String(format: "%04X:%@", $0.id, $0.value.prefix(32).map { String(format: "%02X", $0) }.joined()) }.joined(separator: ",")
            finish(CWL("iOS 拒绝了配件识别（0x1D03）：{1}", [String(describing: rejected)]))
        case 0x4302:
            let detail = message.parameters.map { String(format: "%04X:%@", $0.id, $0.value.prefix(32).map { String(format: "%02X", $0) }.joined()) }.joined(separator: ",")
            if teardownToken != nil {
                // 重建过程中收到拒绝（例如对 0x4303 的应答），不算致命，继续换端点重试。
                onLog?(CWL("重建期间收到 iOS 拒绝（0x4302）：{1}", [String(describing: detail)]))
            } else {
                finish(CWL("iOS 拒绝了 CarPlay 会话请求（0x4302）：{1}", [String(describing: detail)]))
            }
        case 0x4304:
            onLog?(CWL("系统已确认 CarPlay 会话停止（0x4304）"))
            let handler = stopAckHandler
            stopAckHandler = nil
            handler?()
        case 0x4300:
            guard authenticated, identified else { throw ProtocolError.malformed(CWL("认证或识别完成前收到 CarPlay 可用通知")) }
            for group in message.parameters {
                let nested = try IAP2Parameter.parse(group.value)
                if let value = nested.first(where: { $0.id == 0 })?.value.first {
                    onLog?(CWL("CarPlay 可用传输 {1}：{2}", [String(describing: group.id), String(describing: value)]))
                }
            }
            if controlConnected || (!expectsLocalControl && requested) { return }
            beginSession(configuration)
        default: onLog?(String(format: CWL("未处理的配件消息 0x%04X"), message.id))
        }
    }

    /// 0x4300 之后立刻发一次 0x4301，再补发两次；45 秒的看门狗接管后续重试。
    private func beginSession(_ configuration: ReceiverConfiguration) {
        guard active else { return }
        if !requested {
            do { try requestSession(configuration) }
            catch { finish(CWL("会话请求失败：{1}", [String(describing: error)])); return }
            let target = configuration.accessoryAddress.isEmpty ? configuration.address : configuration.accessoryAddress
            stage(expectsLocalControl
                ? CWL("已请求在 {1}:{2} 启动 CarPlay，会话正在等待 TCP 连接", [String(describing: target), String(describing: configuration.port)])
                : CWL("已向 {1}（{2}:{3}）请求 CarPlay。请保持此 App 运行并查看 iPad 画面。", [String(describing: configuration.name), String(describing: configuration.address), String(describing: configuration.port)]))
        }
        let run = generation
        for delay in [2.0, 4.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.active, self.generation == run, !self.controlConnected else { return }
                self.suppressSendLog = true
                defer { self.suppressSendLog = false }
                do { try self.requestSession(configuration) }
                catch { self.finish(CWL("会话重试失败：{1}", [String(describing: error)])) }
            }
        }
        requested = true
        guard expectsLocalControl, controlWatchdog == nil else { return }
        startControlWatchdog(configuration, run: run)
    }

    /// 控制连接迟迟不来时的静默复查：低频重发 0x4301，只提醒一次。
    /// 真正的「重建」由 45 秒的 handleControlTimeout 负责，这里只续命。
    private func startControlWatchdog(_ configuration: ReceiverConfiguration, run: UUID) {
        guard expectsLocalControl, controlWatchdog == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: 1.0)
        timer.setEventHandler { [weak self] in
            guard let self, self.active, self.generation == run else { return }
            if self.controlConnected {
                self.controlWatchdog?.cancel(); self.controlWatchdog = nil; return
            }
            self.suppressSendLog = true
            defer { self.suppressSendLog = false }
            try? self.requestSession(configuration)
            guard !self.controlWarningLogged else { return }
            self.controlWarningLogged = true
            let ip = ReceiverConfiguration.wifiIPv4Address() ?? CWL("未知")
            self.onLog?(CWL("控制连接尚未建立，会话保持不中断，继续重发启动请求。本机地址 {1}。", [String(describing: ip)]))
        }
        controlWatchdog = timer
        timer.resume()
    }
}
