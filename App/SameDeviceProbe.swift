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
    private var controlConnected = false
    private var expectsLocalControl = true
    /// iOS 16 的启动请求必须「尽早发 + 持续重发」。
    /// 之前那版等到 Bonjour add 才发，实测会在 0x4300 之后空转 45 秒：
    /// 因为 iPhone 收到 0x4301 后要连的是 _airplay._tcp 里 raPA 指向的端口，
    /// 而不是这里 RTSP 监听的端口，所以只靠「等 Bonjour」并不能解决问题。
    /// 现在 0x4300 一到就发，并在拿到控制连接前每秒重发一次。
    private var retryTimer: DispatchSourceTimer?
    private var retryCount = 0
    /// 重发 0x4301 时屏蔽「发送 iAP2 消息」日志，避免刷屏。
    private var suppressSendLog = false
    /// 0x4301 发出后 45 秒内没有控制连接时的复查计时器（每秒一次，静默）。
    /// 注意：不能在这里调用 finish()/stop()——那会把整个配件会话拆掉，
    /// 之后再来的控制连接就没人接，画面也就起不来。这里只做提醒。
    private var controlWatchdog: DispatchSourceTimer?
    private var controlWarningLogged = false
    private var controlConnectAt: Date?
    private var didReportControlLate = false
    var onLog: ((String) -> Void)?
    var onFinished: ((String) -> Void)?
    var onStage: ((String) -> Void)?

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
                guard let self, self.active, self.generation == run, !self.requested else { return }
                // Older iPhones may finish identification before announcing CarPlay availability.
                // Keep the existing outer deadline and wait for the real availability notification.
                if self.linked && self.authenticated && self.identified { return }
                self.finish(CWL("会话启动超时（链路={1}，认证={2}，识别={3}）", [String(describing: self.linked), String(describing: self.authenticated), String(describing: self.identified)]))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 45) { [weak self] in
                guard let self, self.active, self.generation == run else { return }
                if !self.requested {
                    self.finish(CWL("配件识别已完成，iPhone 尚未允许启动 CarPlay。"))
                }
                // 不再在 45 秒时拆会话：控制连接晚到是正常的（iPhone 要先启动
                // CarPlay 进程、再连 RTSP），之前在这里 stop() 会直接把会话干掉，
                // 表现为「请求已发、连接一直不来」，而随后浏览器投屏却一切正常。
                // 现在只做一次性提醒，会话保持存活，连接一到照样接上。
                self.startControlWatchdog(configuration, run: run)
            }
        } catch { finish(CWL("本机传输失败：{1}", [String(describing: error.localizedDescription)])) }
    }
    func stop() {
        active = false; generation = UUID(); transport.stop(); transport.onData = nil; parser = IAP2Parser()
        identity = nil; configuration = nil; messageBytes = Data(); sequence = 0x10; acknowledgement = 0
        session = 1; lastPayloadSequence = nil; linked = false; authenticated = false; identified = false; requested = false; controlConnected = false
        retryTimer?.cancel(); retryTimer = nil; retryCount = 0; suppressSendLog = false
        controlWatchdog?.cancel(); controlWatchdog = nil; controlWarningLogged = false
        controlConnectAt = nil; didReportControlLate = false
    }
    func didConnectControl() {
        guard active else { return }
        controlConnected = true
        retryTimer?.cancel(); retryTimer = nil
        controlWatchdog?.cancel(); controlWatchdog = nil
        controlConnectAt = Date()
        if controlWarningLogged && !didReportControlLate {
            didReportControlLate = true
            stage(CWL("控制连接比预期晚到，但已成功建立，会话继续"))
        }
        stage(CWL("CarPlay 控制连接已建立，正在协商会话"))
    }

    /// 45 秒后仍没有控制连接时的静默复查：只提醒一次，绝不拆会话。
    /// 一旦连接建立，didConnectControl() 会立刻取消这个计时器。
    private func startControlWatchdog(_ configuration: ReceiverConfiguration, run: UUID) {
        guard expectsLocalControl, controlWatchdog == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: 1.0)
        timer.setEventHandler { [weak self] in
            guard let self, self.active, self.generation == run else { return }
            if self.controlConnected {
                self.controlWatchdog?.cancel(); self.controlWatchdog = nil; return
            }
            // 控制连接随时可能晚到，这里继续低频重发 0x4301（静默），提高命中率。
            if self.retryCount < 300 {
                self.retryCount += 1
                self.suppressSendLog = true
                defer { self.suppressSendLog = false }
                try? self.requestSession(configuration)
            }
            guard !self.controlWarningLogged else { return }
            self.controlWarningLogged = true
            let ip = ReceiverConfiguration.wifiIPv4Address() ?? CWL("未知")
            let bssid = ReceiverConfiguration.wifiBSSID() ?? CWL("未取得")
            self.onLog?(CWL("已等待 {1} 秒仍未收到控制连接（已发 {2} 次启动请求），会话保持不中断，继续等待。本机地址 {3}，BSSID {4}。",
                            [String(describing: 45), String(describing: self.retryCount + 1), String(describing: ip), String(describing: bssid)]))
        }
        controlWatchdog = timer
        timer.resume()
    }
    private func requestSession(_ configuration: ReceiverConfiguration) throws {
        let wifi = try AccessoryMessages.WiFi(ssid: configuration.ssid, password: configuration.password, channel: configuration.wifiChannel)
        // 本机模式优先用 accessoryAddress（iPhone 当前 Wi-Fi 网段的地址）。
        let address = configuration.accessoryAddress.isEmpty ? configuration.address : configuration.accessoryAddress
        try send(AccessoryMessages.startSession(address: address, port: configuration.port,
            deviceID: configuration.deviceID, wifi: wifi))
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
            if controlConnected || (!expectsLocalControl && requested) { return }
            beginSession(configuration)
        // 0x4302 / 0x4303：iOS 16 会主动查询配件是否支持有线/无线 CarPlay 传输。
        // 不回答时它会把「可用传输」当成未确认，0x4301 之后就一直不发起连接。
        // 这两个响应 1.0.10 里完全没有，日志里也看不到任何回包，是这次最主要的新增点。
        case 0x4302, 0x4303:
            let transport: UInt8 = message.id == 0x4302 ? 1 : 2
            try send(IAP2Message(id: message.id &+ 1, parameters: [IAP2Parameter(id: 0, value: Data([transport, 1]))]))
            onLog?(CWL("已确认 CarPlay 传输 {1} 可用", [String(describing: transport)]))
        default: onLog?(String(format: CWL("未处理的配件消息 0x%04X"), message.id))
        }
    }

    /// 立刻发出 0x4301，并在拿到控制连接之前按节奏重发。
    /// 重发只走 iAP2，不重复打日志，避免 45 秒里刷出 30 行同样的消息。
    private func beginSession(_ configuration: ReceiverConfiguration) {
        guard active else { return }
        if !requested {
            requested = true
            do { try requestSession(configuration) }
            catch { finish(CWL("会话请求失败：{1}", [String(describing: error)])); return }
            let target = configuration.accessoryAddress.isEmpty ? configuration.address : configuration.accessoryAddress
            stage(expectsLocalControl
                ? CWL("已请求在 {1}:{2} 启动 CarPlay，会话正在等待 TCP 连接", [String(describing: target), String(describing: configuration.port)])
                : CWL("已向 {1}（{2}:{3}）请求 CarPlay。请保持此 App 运行并查看 iPad 画面。", [String(describing: configuration.name), String(describing: configuration.address), String(describing: configuration.port)]))
        }
        guard expectsLocalControl, retryTimer == nil else { return }
        // 0.5s 起每 1s 一次，最多 30 次（覆盖 iOS 16 慢速 Bonjour 上线）。
        let run = generation
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.5, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            guard self.active, self.generation == run, !self.controlConnected else {
                self.retryTimer?.cancel(); self.retryTimer = nil; return
            }
            self.retryCount += 1
            if self.retryCount > 30 {
                self.retryTimer?.cancel(); self.retryTimer = nil
                let ip = ReceiverConfiguration.wifiIPv4Address() ?? CWL("未知")
                self.onLog?(CWL("已重试 30 次仍未建立控制连接：请确认 iPhone 与本机在同一 Wi-Fi（当前 {1}），并检查该网络是否开启了客户端隔离。", [String(describing: ip)]))
                return
            }
            // 静默重发：requestSession 内部走 send，这里临时屏蔽日志。
            self.suppressSendLog = true
            defer { self.suppressSendLog = false }
            do { try self.requestSession(configuration) }
            catch { self.finish(CWL("会话重试失败：{1}", [String(describing: error)])) }
        }
        retryTimer = timer
        timer.resume()
    }
}
