import Foundation

/// 春风 CFMOTO 仪表（MotoPlay / EasyConn / PXC）会话。
///
/// 拓扑和台铃/极核不同，是官方 APP 实车抓包确认的那一套：
/// 1. 手机是服务端，监听 10920（视频）/10921（媒体）/10922（控制）；
/// 2. 手机向 仪表:10930 发一次探测帧（0x70000010），仪表回 {"status":true} 后手机主动断开；
/// 3. 仪表反过来连回手机的三个端口，在 10922 上驱动控制握手（通道选择、身份、SN 校验）；
/// 4. 10921 上仪表下发采集配置与开流请求，10920 上仪表用 114 逐帧"拉"裸 H.264。
final class PxcConnection: @unchecked Sendable {
    enum Variant: Equatable {
        case standard, honda, ns150la, ns125la, ns150gx25, yilianTravel, qj600RS

        var packageName: String? { self == .ns125la || usesWakeProbe ? "com.sundirohonda.app" : nil }
        var skipsEasyConnDiscovery: Bool { self == .ns150la || self == .ns150gx25 }
        var usesWakeProbe: Bool { self == .ns150la || self == .ns150gx25 }
        var respondsToEveryPull: Bool { self == .ns150la || self == .ns150gx25 }
    }

    struct MediaSize: Equatable {
        let width: Int
        let height: Int
        let fps: Int
    }

    private enum Port {
        static let video: UInt16 = 10920
        static let media: UInt16 = 10921
        static let control: UInt16 = 10922
        static let probe: UInt16 = 10930
    }

    private enum Command {
        static let channelControl: UInt32 = 0x10000
        static let channelData: UInt32 = 0x20000
        static let clientInfo: UInt32 = 0x10010
        static let phoneCapabilities: UInt32 = 0x10040
        static let querySpeed: UInt32 = 0x10690
        static let channelAuth: UInt32 = 0x103b0
        static let checkSN: UInt32 = 0x103e0
        static let serialResult: UInt32 = 0x201c0
        static let queryStatus: UInt32 = 0x10430
        static let queryTime: UInt32 = 0x10450
        static let updateNotice: UInt32 = 0x104a0
        static let queryWeather: UInt32 = 0x10630
        static let clientInfoAck: UInt32 = 0x10040
        static let switchFront: UInt32 = 0x201d0
        static let heartbeat: UInt32 = 0x70000000
        static let probe: UInt32 = 0x70000010
        static let probeAck: UInt32 = 0x70000011

        static let configCapture: UInt16 = 16
        static let getVersion: UInt16 = 48
        static let mediaHeartbeat: UInt16 = 64
        static let configExtend: UInt16 = 96
        static let dataStart: UInt16 = 112
        static let dataNext: UInt16 = 114
    }

    private let localIP: String
    private var targetIP: String
    private var probePort: UInt16 = Port.probe
    private var discoveryPackage: String?
    private let packageOverride: String?
    private let discoversEasyConn: Bool
    private let variant: Variant
    private let phone: TailingPhoneInfo
    private let dashboard: String
    private let sizeCap: InstrumentFrameSize?
    private let onTouch: (([TouchPoint]) -> Void)?
    private let onNightMode: ((Bool) -> Void)?
    /// 手指按下/抬起时回调，用于请求关键帧（移动中不请求，避免带宽被大帧挤占）。
    private let onTouchEdge: (() -> Void)?
    private var lastTouchPoint: TouchPoint?
    private let identityProvider: () throws -> TailingIdentity
    private let log: (String) -> Void

    private let condition = NSCondition()
    private var resources: [TailingSocket] = []
    private var closed = false
    private var failure: Error?
    private var identity: TailingIdentity?
    private var huid: String?
    /// 仪表自报身份（握手完成后可读），供五羊版按车机分别保存学习尺寸。
    private(set) var dashboardHUID: String?
    private(set) var dashboardHUName: String?
    private var video: TailingSocket?
    /// 10922 上收到 0x00020000 的那条连接（P2C 主动推送通道）。
    private var p2cChannel: TailingSocket?
    private var pendingSwitchFront = false
    private var configured = false
    private var mediaStarted = false
    private var pendingFrameRequests = 0
    private var negotiated = MediaSize(width: 800, height: 384, fps: 30)
    private var framesSent = 0

    init(localIP: String, targetIP: String, phone: TailingPhoneInfo, dashboard: String,
         sizeCap: InstrumentFrameSize? = nil,
         identityProvider: @escaping () throws -> TailingIdentity = TailingIdentity.load,
         discoversEasyConn: Bool = false,
         variant: Variant = .standard,
         packageOverride: String? = nil,
         onTouch: (([TouchPoint]) -> Void)? = nil,
         onNightMode: ((Bool) -> Void)? = nil,
         onTouchEdge: (() -> Void)? = nil,
         log: @escaping (String) -> Void) {
        self.packageOverride = packageOverride
        self.discoversEasyConn = discoversEasyConn
        self.variant = variant
        self.onTouch = onTouch
        self.onNightMode = onNightMode
        self.onTouchEdge = onTouchEdge
        self.localIP = localIP
        self.targetIP = targetIP
        self.phone = phone
        self.dashboard = dashboard
        self.sizeCap = sizeCap
        self.identityProvider = identityProvider
        self.log = log
    }

    /// 仪表在媒体配置里要求的实际编码尺寸（已按偶数对齐，并应用五羊版 sizeCap 上限）。
    var mediaSize: MediaSize {
        condition.lock(); defer { condition.unlock() }
        return negotiated
    }

    /// 由本机 IP 推出来的仪表网关地址：春风仪表热点固定把仪表放在网关（.1）。
    static func gateway(for localIP: String) -> String? {
        var parts = localIP.split(separator: ".").map(String.init)
        guard parts.count == 4, Int(parts[3]) != nil else { return nil }
        parts[3] = "1"
        return parts.joined(separator: ".")
    }

    static func ns150laRetryAddress(initial: String, current: String?) -> String? {
        guard let current, let expectedGateway = gateway(for: initial),
              current != expectedGateway, gateway(for: current) == expectedGateway else { return nil }
        return current
    }

    struct CaptureConfiguration {
        let size: MediaSize
        let reportedFPS: UInt32?
        let encoder: UInt32
        let extensionFlag: UInt8?
        let yilian: Bool

        var replyPayload: Data {
            var payload = Data()
            payload.appendLE(encoder)
            payload.appendLE(UInt16(size.width))
            payload.appendLE(UInt16(size.height))
            if !yilian, let extensionFlag { payload.append(extensionFlag) }
            return payload
        }
    }

    static func captureConfiguration(_ body: Data, variant: Variant = .standard) throws -> CaptureConfiguration {
        // The fork accepts older short configurations and unspecified FPS (zero).
        // Encoding is a peer protocol field, not a proven 0/2-only enumeration.
        guard body.count >= 4 else { throw TailingError.protocolFailure("仪表媒体配置缺少完整尺寸") }
        let width = Int(body.uint16LE(0)), height = Int(body.uint16LE(2))
        guard (240...1920).contains(width), (240...1080).contains(height) else {
            throw TailingError.protocolFailure("仪表媒体尺寸超出安全范围：\(width)×\(height)")
        }
        let reportedFPS = body.count >= 8 ? body.uint32LE(4) : nil
        let minimumFPS: UInt32 = variant == .ns125la ? 10 : 1
        let fallbackFPS = variant == .ns125la ? 24 : (width == 800 && height == 386 ? 25 : 30)
        let fps = reportedFPS.flatMap { (minimumFPS...60).contains($0) ? Int($0) : nil } ?? fallbackFPS
        let encoder = body.count >= 12 ? body.uint32LE(8) : 2
        let requestedExtension = body.count >= 30 ? body[body.startIndex + 29] : 0
        let extensionFlag: UInt8?
        switch variant {
        case .standard, .honda, .qj600RS, .ns150gx25: extensionFlag = requestedExtension
        case .yilianTravel: extensionFlag = nil
        case .ns150la: extensionFlag = nil
        case .ns125la: extensionFlag = requestedExtension == 0 ? nil : requestedExtension
        }
        let yilian = variant == .yilianTravel
        let size = yilian ? MediaSize(width: width & ~15, height: height & ~15, fps: fps)
            : MediaSize(width: width & ~1, height: height % 2 == 0 ? height : height + 1, fps: fps)
        let replyEncoder: UInt32
        switch variant {
        case .standard, .honda, .qj600RS, .ns150gx25: replyEncoder = encoder == 0 ? 2 : encoder
        case .ns150la, .ns125la: replyEncoder = 3
        case .yilianTravel: replyEncoder = 0
        }
        return CaptureConfiguration(size: size, reportedFPS: reportedFPS, encoder: replyEncoder,
                                    extensionFlag: extensionFlag, yilian: yilian)
    }

    static func validatedMediaSize(_ body: Data) throws -> MediaSize {
        try captureConfiguration(body).size
    }

    func start() throws {
        if discoversEasyConn {
            // NS150LA and NS150GX (2025) hotspots use the fixed PXC probe port without mDNS.
            if !variant.skipsEasyConnDiscovery, let endpoint = EasyConnDiscovery.find(expected: targetIP.isEmpty ? nil : targetIP) {
                targetIP = endpoint.address; probePort = endpoint.port; discoveryPackage = endpoint.package
                log("EasyConn mDNS：\(endpoint.address):\(endpoint.port)，\(endpoint.package)")
            } else {
                if targetIP.isEmpty { targetIP = Self.gateway(for: localIP) ?? "" }
                log("EasyConn 未发现 mDNS，尝试用户地址/网关的 10930 完整握手；失败不会视为已找到仪表")
            }
            guard !targetIP.isEmpty, targetIP != localIP else { throw TailingError.protocolFailure("未找到仪表地址") }
        }
        let loaded = try identityProvider()
        if variant == .ns150la {
            log("\(dashboard) PXC 公钥指纹 SHA256/64=\(try NS150LAIdentity.fingerprint(loaded))")
        }
        condition.lock(); identity = loaded; condition.unlock()

        var listeners: [(UInt16, TailingSocket)] = []
        for port in [Port.control, Port.media, Port.video] {
            let server = try tracked(TailingSocket.create())
            try server.listen(localIP: localIP, port: port)
            listeners.append((port, server))
        }
        for (port, server) in listeners {
            DispatchQueue.global(qos: .userInitiated).async { [self] in accept(server, port: port) }
        }
        log("\(dashboard) 本机 \(localIP)，已监听 \(Port.control)/\(Port.media)/\(Port.video)，正在探测仪表 \(targetIP):\(Port.probe)")

        let deadline: Date
        if variant.usesWakeProbe {
            deadline = Date().addingTimeInterval(20)
            try wakeNS150LA(until: deadline)
        } else {
            try probe()
            deadline = Date().addingTimeInterval(20)
        }
        condition.lock()
        defer { condition.unlock() }
        while !closed && failure == nil && (huid == nil || !configured || !mediaStarted || video == nil) {
            if !condition.wait(until: deadline) {
                if variant.usesWakeProbe {
                    let stages = "身份已回应=\(huid != nil)，媒体已配置=\(configured)，收到开流请求=\(mediaStarted)，视频已回连=\(video != nil)"
                    throw TailingError.timeout("仪表未完成媒体协商（\(stages)），请确认仪表停在「手机互联」页面并退出官方投屏")
                }
                throw TailingError.timeout("仪表未完成媒体协商，请确认仪表停在「手机互联」页面并退出官方投屏")
            }
        }
        try checkLocked()
        log("\(dashboard) 媒体协商完成，\(negotiated.width)×\(negotiated.height)@\(negotiated.fps)，等待仪表逐帧请求")
    }

    private func probe() throws {
        var lastError: Error?
        for attempt in 1...4 {
            do {
                let socket = try TailingSocket.create()
                defer { socket.close() }
                try socket.connect(localIP: localIP, remoteIP: targetIP, port: probePort, timeout: 3)
                try exchangeProbe(on: socket, attempt: attempt)
                return
            } catch {
                lastError = error
                log("\(dashboard) 探测仪表\(targetIP):\(Port.probe) 第 \(attempt) 次失败：\(error.localizedDescription)")
                if let tailing = error as? TailingError, case .system(_, let code) = tailing, code == EPERM {
                    log("系统拒绝访问局域网（EPERM）。请到 iPhone「设置 → 隐私与安全性 → 本地网络」把 CarWithin 打开后重试。")
                }
                if attempt < 4 { Thread.sleep(forTimeInterval: 1.2) }
            }
        }
        throw lastError ?? TailingError.timeout("探测仪表")
    }

    private func exchangeProbe(on socket: TailingSocket, attempt: Int, deadline: Date? = nil) throws {
        func timeout(_ fallback: TimeInterval) -> TimeInterval {
            guard let deadline else { return fallback }
            return max(0.001, min(fallback, deadline.timeIntervalSinceNow))
        }
        let body = try TailingProtocol.json(["phoneType": "Android", "packageName": packageOverride ?? variant.packageName ?? discoveryPackage ?? phone.package])
        try socket.write(TailingProtocol.control(Command.probe, payload: body), timeout: timeout(5))
        let reply = try TailingProtocol.readControl { try socket.readExactly($0, timeout: timeout(4)) }
        let text = String(data: reply.payload, encoding: .utf8) ?? ""
        log("\(dashboard) 探测#\(attempt) ← 0x\(String(format: "%08x", reply.command)) \(text)")
        guard reply.command == Command.probeAck, try TailingProtocol.object(reply.payload)["status"] as? Bool == true else {
            throw TailingError.protocolFailure("仪表拒绝了投屏探测：\(text)")
        }
        log("\(dashboard) 仪表同意投屏，正在等它回连 \(Port.control)/\(Port.media)/\(Port.video)")
    }

    private func wakeNS150LA(until deadline: Date) throws {
        var attempt = 0
        var lastError: Error?
        while try !waitForNS150LAIdentity(until: Date()), deadline.timeIntervalSinceNow > 0 {
            attempt += 1
            let nextProbe = min(deadline, Date().addingTimeInterval(2))
            do {
                let socket = try tracked(TailingSocket.create())
                defer { socket.close() }
                try socket.connect(localIP: localIP, remoteIP: targetIP, port: probePort,
                                   timeout: max(0.001, nextProbe.timeIntervalSinceNow))
                try exchangeProbe(on: socket, attempt: attempt, deadline: nextProbe)
                return
            } catch {
                if try waitForNS150LAIdentity(until: Date()) { return }
                if let tailing = error as? TailingError, case .system(_, let code) = tailing,
                   code == EPERM || code == EADDRNOTAVAIL { throw error }
                lastError = error
                log("\(dashboard) 唤醒探测 \(localIP) → \(targetIP):\(probePort) 第 \(attempt) 次失败：\(error.localizedDescription)")
                if try waitForNS150LAIdentity(until: nextProbe) { return }
            }
        }
        if try waitForNS150LAIdentity(until: Date()) { return }
        throw lastError ?? TailingError.timeout("唤醒探测 10930")
    }

    /// The instrument may connect before its wake response reaches us. Only a completed
    /// identity exchange counts here; the idle 10922 push socket cannot satisfy the wait.
    private func waitForNS150LAIdentity(until deadline: Date) throws -> Bool {
        condition.lock()
        defer { condition.unlock() }
        while huid == nil && !closed && failure == nil {
            if !condition.wait(until: deadline) { break }
        }
        try checkLocked()
        return huid != nil
    }

    // MARK: - 反向连接

    private func accept(_ server: TailingSocket, port: UInt16) {
        do {
            while true {
                let socket = try tracked(server.accept(remoteIP: targetIP))
                log("\(dashboard) ★ 仪表回连 TCP\(port)（来自 \(targetIP)）")
                if port == Port.video {
                    condition.lock()
                    if video == nil && !closed { video = socket; condition.broadcast() }
                    else {
                        socket.close()
                        // Sundiro Honda instruments with pull pacing treat a closed video socket as a session failure.
                        if variant.respondsToEveryPull {
                            condition.unlock()
                            continue
                        }
                    }
                    condition.unlock()
                }
                DispatchQueue.global(qos: .userInitiated).async { [self] in serve(socket, port: port) }
            }
        } catch { fail(error) }
    }

    private func serve(_ socket: TailingSocket, port: UInt16) {
        do {
            if port == Port.control {
                var readingHeader = true
                while true {
                    let request = try TailingProtocol.readControl { count in
                        defer { readingHeader = false }
                        return try socket.readExactly(count, waitForFirstByte: readingHeader)
                    }
                    readingHeader = true
                    try control(socket, request)
                }
            } else {
                var readingHeader = true
                while true {
                    let request = try TailingProtocol.readAuxiliary { count in
                        defer { readingHeader = false }
                        return try socket.readExactly(count, waitForFirstByte: readingHeader)
                    }
                    readingHeader = true
                    try media(socket, port: port, request)
                }
            }
        } catch {
            if let tailing = error as? TailingError, case .closed = tailing,
               !variant.respondsToEveryPull || port != Port.video || isClosed { return }
            if !isClosed { log("\(dashboard) TCP\(port) 链路中断：\(error.localizedDescription)") }
            condition.lock()
            if p2cChannel === socket { p2cChannel = nil }
            condition.unlock()
            fail(error)
        }
    }

    // MARK: - 控制面

    private func control(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws {
        switch request.command {
        case Command.channelControl:
            try reply(socket, request, payload: Data())
            if variant.usesWakeProbe { log("\(dashboard) 主控制通道握手 0x00010000 → 0x00010001") }
        case Command.channelData:
            try reply(socket, request, payload: Data())
            guard variant == .ns125la else { break }
            // 收到 0x00020000 的这条 10922 连接就是 P2C 主动推送通道。
            condition.lock()
            p2cChannel = socket
            let pending = pendingSwitchFront
            pendingSwitchFront = false
            condition.unlock()
            log("\(dashboard) P2C 通道就绪（0x00020000）")
            if pending { try sendSwitchFront(socket) }
        case Command.clientInfo:
            try clientInfo(socket, request)
        case Command.querySpeed:
            log("\(dashboard) 仪表查询链路速度：\(String(data: request.payload, encoding: .utf8) ?? "")")
            try reply(socket, request, payload: Data())
        case Command.channelAuth where variant == .ns150gx25:
            try reply(socket, request, payload: Data())
            log("\(dashboard) 通道热点/鉴权信息 0x000103b0（\(request.payload.count) 字节，已脱敏）→ 回空确认 0x000103b1")
        case Command.checkSN:
            try checkSerialNumber(socket, request)
        case Command.clientInfoAck where variant == .ns125la:
            log("\(dashboard) 仪表下发 0x00010040：\(String(data: request.payload, encoding: .utf8) ?? "")")
            try reply(socket, request, payload: Data())
            log("\(dashboard) → 已回 0x00010041")
        case Command.queryStatus where variant == .qj600RS || variant == .yilianTravel,
             Command.queryTime where variant == .qj600RS || variant == .yilianTravel:
            try travelClockReply(socket, request)
        case Command.queryTime where variant == .ns125la:
            log("\(dashboard) 仪表请求同步时间")
            try reply(socket, request, payload: try Self.queryTimeReply())
        case Command.heartbeat:
            try reply(socket, request, payload: Data())
        case Command.phoneCapabilities where variant.usesWakeProbe,
             Command.queryStatus where variant.usesWakeProbe,
             Command.queryWeather where variant.usesWakeProbe:
            try reply(socket, request, payload: Data())
        case Command.updateNotice where variant.usesWakeProbe:
            // Match the instrument's empty acknowledgement without opening an update session.
            try reply(socket, request, payload: Data())
            log("\(dashboard) 收到 0x000104a0，已回复空确认 0x000104a1")
        case Command.queryTime where variant.usesWakeProbe:
            try reply(socket, request, payload: Self.timePayload())
        case Command.clientInfoAck where variant == .honda,
             0x10740 where variant == .honda:
            // 五羊/新大洲本田仪表额外下发 0x10040 / 0x10740，缺 +1 空应答后约 11 秒断开 10920。
            try reply(socket, request, payload: Data())
            log(String(format: "\(dashboard) 控制 0x%08x → 已回 0x%08x", request.command, request.command &+ 1))
        case Command.queryTime where variant == .honda:
            // 本田仪表要当前时间与时区。
            let time = Int64(Date().timeIntervalSince1970 * 1_000)
            let payload = try TailingProtocol.json([
                "time": time,
                "currentTime": time + Int64(TimeZone.current.secondsFromGMT()) * 1_000,
                "currentTimeZone": TimeZone.current.identifier
            ])
            try reply(socket, request, payload: payload)
        case 0x10200:
            // NWZ 等带触摸的本田车机上报日夜模式：{"night": true/false}
            if let object = try? TailingProtocol.object(request.payload),
               let night = object["night"] as? Bool {
                log("\(dashboard) 仪表切换为\(night ? "夜间" : "白天")外观")
                onNightMode?(night)
            }
            try reply(socket, request, payload: Data())
        default:
            log(String(format: "\(dashboard) 控制通道未命名命令 0x%08x（%d 字节）",
                       request.command, request.payload.count))
            if (variant == .honda || variant == .ns125la || variant == .ns150gx25 || variant == .qj600RS || variant == .yilianTravel), Self.needsGenericAck(request.command) {
                try reply(socket, request, payload: Data())
                log(String(format: "\(dashboard) → 已回 0x%08x", request.command &+ 1))
            }
        }
    }

    private func travelClockReply(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws {
        let replyCommand = request.command &+ 1
        let payload = request.payload
        let length = max(45, payload.count)
        var out = Data(repeating: 0, count: length)
        let copyLength = min(payload.count, length)
        if copyLength > 0 { out.replaceSubrange(0..<copyLength, with: payload.prefix(copyLength)) }
        if payload.count < 16 {
            var head = Data()
            head.appendLE(Int32(-2)); head.appendLE(Int32(0))
            head.appendLE(Int32(1)); head.appendLE(Int32(0))
            out.replaceSubrange(0..<16, with: head)
        }
        var stamp = ""
        if payload.count >= 16 {
            let end = min(payload.count, 16 + 29)
            stamp = String(decoding: payload[16..<end], as: UTF8.self)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\0 "))
        }
        let year = Int(stamp.prefix(4)) ?? 0
        let echo = payload.count >= 16 && !stamp.isEmpty && !(1969...1971).contains(year)
        if !echo {
            let now = Date()
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            formatter.locale = Locale(identifier: "en_US_POSIX")
            let milliseconds = Int((now.timeIntervalSince1970 * 1000).truncatingRemainder(dividingBy: 1000))
            let text = formatter.string(from: now) + String(format: ".%03d000000", milliseconds)
            let bytes = Array(text.utf8).prefix(29)
            if bytes.count > 0 { out.replaceSubrange(16..<(16 + bytes.count), with: bytes) }
        }
        try socket.write(TailingProtocol.control(replyCommand, payload: out))
        log("\(dashboard) 仪表时间查询（\(payload.count) 字节）→ 回 0x\(String(replyCommand, radix: 16))（\(out.count) 字节，\(echo ? "回显" : "本机时间")）")
    }

    private func clientInfo(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws {
        let encoded = String(data: request.payload, encoding: .utf8) ?? ""
        log("\(dashboard) ★ 仪表自报身份：\(encoded.prefix(240))")
        guard let object = try? TailingProtocol.object(request.payload) else {
            log("\(dashboard) 仪表身份不是 JSON，跳过")
            return
        }
        let name = (object["HUName"] ?? object["huName"]).map { "\($0)" } ?? "-"
        guard let huid = (object["HUID"] ?? object["huid"]).map({ "\($0)" }), !huid.isEmpty else {
            throw TailingError.protocolFailure("仪表自报身份缺少 HUID")
        }
        condition.lock(); let identity = self.identity; condition.unlock()
        guard let identity else { throw TailingError.closed }
        let supportFunction = (object["supportFunction"] as? NSNumber)?.intValue ?? 0
        let signature = try identity.sign(huid)
        var replyObject: [String: Any] = [
            "pxcVersion": "1.0.2",
            "phoneUUID": identity.phoneID,
            "phoneBrand": "Apple",
            "phoneModel": phone.model,
            "phoneOsVersion": phone.systemVersion,
            "phoneOs": variant.packageName == nil ? "iOS" : "Android",
            "package": packageOverride ?? variant.packageName ?? phone.package,
            "versionCode": variant == .ns125la ? 100 : phone.versionCode,
            "token": 0,
            "pubkey": try identity.publicKey().base64EncodedString(),
            "encryptedHUID": signature.base64EncodedString(),
            "bluetoothName": "CarWithin",
            "supportH264IFrame": true,
            "supportFunction": variant == .ns125la ? supportFunction : 0,
            "appVersionFingerPrint": variant == .ns125la ? "1.0.0" : "carwithin"
        ]
        if variant.packageName != nil { replyObject["supportFunctionEx"] = 0 }
        try reply(socket, request, payload: try TailingProtocol.json(replyObject))
        condition.lock()
        self.huid = huid
        self.dashboardHUID = huid
        self.dashboardHUName = name
        condition.broadcast()
        condition.unlock()
        let channel = object["channel"].map { "\($0)" } ?? "-"
        let flavor = object["flavor"].map { "\($0)" } ?? "-"
        log("\(dashboard) 仪表型号=\(name) HUID=\(huid) channel=\(channel) flavor=\(flavor)，已回应本机 RSA 身份")
    }

    private func checkSerialNumber(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws {
        let text = String(data: request.payload, encoding: .utf8) ?? ""
        let object = (try? TailingProtocol.object(request.payload)) ?? [:]
        let sn = object["sn"].map { "\($0)" } ?? ""
        log("\(dashboard) SN 校验：\(text)")
        if variant != .ns150la { try reply(socket, request, payload: Data()) }
        let result: [String: Any] = ["isOk": true, "errCode": 0, "errMsg": "", "id": sn,
                                     "client_set": (variant == .ns150la || variant == .ns150gx25) ? "" : "easy_conn"]
        try socket.write(TailingProtocol.control(Command.serialResult, payload: try TailingProtocol.json(result)))
        log("\(dashboard) → SN 校验通过")
    }

    /// 车机规则：未命名的偶数命令回 cmd+1；应答（奇数）、错误/推送（0x80/0x60 段）和固定例外不回。
    static func needsGenericAck(_ command: UInt32) -> Bool {
        if command & 1 == 1 { return false }
        let high = command & 0xff00_0000
        if high == 0x8000_0000 || high == 0x6000_0000 { return false }
        switch command {
        case 0x0004_0010, 0x0003_0020, 0x0003_0030, 0x0003_0040, 0x0001_02b0: return false
        default: return true
        }
    }

    /// 仪表同步时间请求的回复，字段与官方 Carman SDK 一致。
    static func queryTimeReply() throws -> Data {
        let now = Date()
        let zone = TimeZone.current
        let utcMilliseconds = Int64((now.timeIntervalSince1970 * 1000).rounded())
        let localMilliseconds = utcMilliseconds + Int64(zone.secondsFromGMT(for: now)) * 1000
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = "dd.MM.yyyy HH:mm:ss:SSS"
        return try TailingProtocol.json([
            "time": utcMilliseconds,
            "currentTime": localMilliseconds,
            "currentTimeZone": zone.identifier,
            "dateTime": formatter.string(from: now)
        ])
    }

    /// 本田：回完采集配置后，在 10922 P2C 通道推 0x000201D0，车机才切到镜像页开始拉帧。
    private func sendSwitchFront(_ socket: TailingSocket) throws {
        try socket.write(TailingProtocol.control(Command.switchFront, payload: Data()))
        log("\(dashboard) → 已发 0x000201d0 SWITCH_FRONT")
    }

    private func reply(_ socket: TailingSocket, _ request: TailingProtocol.Control, payload: Data) throws {
        let identifier = variant == .ns150gx25 ? request.identifier : 0
        try socket.write(TailingProtocol.control(request.command &+ 1, identifier: identifier, payload: payload))
    }

    static func timePayload(now: Date = Date(), timeZone: TimeZone = .current) throws -> Data {
        let milliseconds = Int64(now.timeIntervalSince1970 * 1_000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "dd.MM.yyyy HH:mm:ss:SSS"
        return try TailingProtocol.json([
            "time": milliseconds,
            "currentTime": milliseconds + Int64(timeZone.secondsFromGMT(for: now)) * 1_000,
            "currentTimeZone": timeZone.identifier,
            "dateTime": formatter.string(from: now)
        ])
    }

    // MARK: - 媒体面

    private func media(_ socket: TailingSocket, port: UInt16, _ request: TailingProtocol.Auxiliary) throws {
        switch request.command {
        case Command.configCapture:
            let body = request.payload
            log("\(dashboard) 媒体配置 command=16，长度=\(body.count)，原始字节=\(body.prefix(64).map { String(format: "%02x", $0) }.joined())")
            let capture = try Self.captureConfiguration(body, variant: variant)
            let size = capture.size
            let width = Int(body.uint16LE(0)), height = Int(body.uint16LE(2))
            let fps = size.fps, encoder = capture.encoder
            var alignedWidth = size.width, alignedHeight = size.height
            if let cap = sizeCap {
                // 五羊版尺寸上限（sizeCap）：协商尺寸不超过用户设定值。
                // 对齐跟随偶数对齐语义（captureConfiguration 已保证偶数），不按 16 对齐。
                alignedWidth = min(alignedWidth, cap.width & ~1)
                alignedHeight = min(alignedHeight, cap.height & ~1)
            }
            let capped = MediaSize(width: alignedWidth, height: alignedHeight, fps: fps)
            condition.lock()
            let changed = configured && negotiated != capped
            condition.unlock()
            guard !changed else { throw TailingError.protocolFailure("仪表会话内媒体尺寸发生变化，请重新连接") }
            var replyPayload = Data()
            replyPayload.appendLE(encoder)
            replyPayload.appendLE(UInt16(alignedWidth))
            replyPayload.appendLE(UInt16(alignedHeight))
            if !capture.yilian, let ext = capture.extensionFlag { replyPayload.append(ext) }
            try socket.write(TailingProtocol.auxiliary(Command.configCapture + 1, token: variant == .yilianTravel ? 0 : request.token, payload: replyPayload))
            if variant == .ns125la {
                condition.lock()
                let target = p2cChannel
                if target == nil { pendingSwitchFront = true }
                condition.unlock()
                if let target { try sendSwitchFront(target) }
                else { log("\(dashboard) P2C 通道尚未就绪，SWITCH_FRONT 待补发") }
            }
            condition.lock()
            negotiated = capped
            configured = true
            condition.broadcast()
            condition.unlock()
            log("\(dashboard) 仪表要求 \(width)×\(height)，原始帧率=\(capture.reportedFPS.map(String.init) ?? "缺省")，帧率参考=\(fps)，回应编码字段=\(encoder) → 回 17（\(alignedWidth)×\(alignedHeight)）")
        case Command.getVersion:
            var payload = Data()
            payload.appendLE(UInt32(3))
            payload.appendLE(UInt32(1))
            try socket.write(TailingProtocol.auxiliary(Command.getVersion + 1, token: request.token, payload: payload))
        case Command.mediaHeartbeat:
            try socket.write(TailingProtocol.auxiliary(Command.mediaHeartbeat + 1, token: request.token, payload: Data()))
        case Command.configExtend:
            let payload = try TailingProtocol.json(["state": 0])
            try socket.write(TailingProtocol.auxiliary(Command.configExtend + 1, token: request.token, payload: payload))
            log("\(dashboard) 扩展采集配置 \(request.payload.count) 字节 → 回 97")
        case Command.dataStart:
            condition.lock()
            guard configured else { condition.unlock(); throw TailingError.protocolFailure("仪表在媒体配置前请求开流") }
            mediaStarted = true; condition.broadcast(); condition.unlock()
            try socket.write(TailingProtocol.auxiliary(Command.dataStart + 1, token: request.token, payload: Data()))
            log("\(dashboard) 仪表要求开流，已回 113（等待仪表逐帧拉画面）")
        case Command.dataNext:
            condition.lock()
            // Sundiro Honda instruments expect a length reply for every pull, including empty frames.
            pendingFrameRequests = variant.respondsToEveryPull ? pendingFrameRequests + 1 : 1
            condition.broadcast()
            condition.unlock()
        case 32:
            // 带触摸的本田车机（如 NWZ150）在媒体通道上报触摸：
            // u16 action + u16 x + u16 y + u16 保留 + u32 时间戳 + 6B 填充
            // 动作编码见下方 switch 的说明。
            guard request.payload.count >= 6 else { break }
            let action = Int(request.payload.uint16LE(0))
            let rawX = Int(request.payload.uint16LE(2))
            let rawY = Int(request.payload.uint16LE(4))
            let size = mediaSize
            let nx = min(max(Double(rawX) / Double(max(size.width, 1)), 0), 1)
            let ny = min(max(Double(rawY) / Double(max(size.height, 1)), 0), 1)
            let point = TouchPoint(id: 0, x: nx, y: ny)
            if DiagnosticLog.verbose {
                log(String(format: "触 action=%d (%d,%d)", action, rawX, rawY))
            }
            // 实测 NWZ150 的编码（抓日志确认）：
            //   2 = 按下，3 = 移动（坐标连续变化），1 = 抬起（坐标停在最后位置）。
            // 一次点击是「2 → 1」，一次滑动是「2 → 3 × N → 1」。
            // 车机会明确发抬起码，所以不需要超时猜测。
            switch action {
            case 2:
                onTouch?([])                              // 清掉可能残留的手指
                onTouch?([point])
                lastTouchPoint = point
                onTouchEdge?()                            // 按下时刷一帧；移动中不再请求，省带宽
            case 3:
                if point != lastTouchPoint {
                    onTouch?([point])
                    lastTouchPoint = point
                }
            case 1:
                onTouch?([])                              // 抬起：立即释放
                lastTouchPoint = nil
                onTouchEdge?()                            // 抬起时再刷一帧，定格最终画面
            default:
                break
            }
        default:
            if DiagnosticLog.verbose {
                let body = DiagnosticLog.text(request.payload).map { "text=\($0)" } ?? DiagnosticLog.hex(request.payload)
                log(String(format: "\(dashboard) 媒体 TCP%d 命令 %d（%d 字节）%@",
                           Int(port), Int(request.command), request.payload.count, body))
            } else {
                log(String(format: "\(dashboard) 媒体通道 TCP%d 未命名命令 %d（%d 字节）",
                           Int(port), Int(request.command), request.payload.count))
            }
        }
    }

    // MARK: - 逐帧发送

    func waitForH264Request() throws {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(10)
        while !closed && failure == nil && pendingFrameRequests == 0 {
            if !condition.wait(until: deadline) { throw TailingError.timeout("等待仪表逐帧拉取画面") }
        }
        try checkLocked()
        pendingFrameRequests -= 1
    }

    func sendH264(_ accessUnit: Data, keyframe: Bool = false) throws {
        guard accessUnit.count > 4, accessUnit.count <= 8 * 1_024 * 1_024,
              accessUnit.prefix(4) == Data([0, 0, 0, 1]) else {
            throw TailingError.protocolFailure("H.264 Annex B 帧无效或过长")
        }
        var packet = Data()
        if framesSent == 0 {
            // 部分仪表（如五羊本田 NWF125）要求第一帧前带 8 字节 0x00 前缀。
            // 实测：带前缀 128x176 连续 638 帧稳定；不带前缀 320x416 仅 3 帧即断开。
            packet.append(Data(count: 8))
        }
        packet.appendLE(UInt32(accessUnit.count))
        packet.append(accessUnit)
        try writeVideo(packet)
        condition.lock()
        let count = framesSent + 1
        framesSent = count
        condition.unlock()
        if count <= 3 {
            let head = accessUnit.prefix(8).map { String(format: "%02x", $0) }.joined(separator: " ")
            log("\(dashboard) 第 \(count) 帧 \(accessUnit.count) 字节 关键帧=\(keyframe) 头=[\(head)]")
        } else if count % 60 == 0 {
            log("\(dashboard) 第 \(count) 帧 \(accessUnit.count) 字节 已送")
        }
        if count == 1, variant == .ns125la {
            condition.lock(); let target = p2cChannel; condition.unlock()
            if let target { try sendSwitchFront(target) }
        }
    }

    func sendEmptyFrame() throws {
        try writeVideo(Data(repeating: 0, count: 4))
    }

    private func writeVideo(_ packet: Data) throws {
        condition.lock()
        guard let socket = video, !closed else { condition.unlock(); throw TailingError.closed }
        condition.unlock()
        do {
            try socket.write(packet)
        } catch {
            throw terminalError(or: TailingError.channel("发送 H.264", error))
        }
    }

    private var isClosed: Bool { condition.lock(); defer { condition.unlock() }; return closed }

    func checkHealth() throws {
        condition.lock()
        defer { condition.unlock() }
        try checkLocked()
    }

    private func checkLocked() throws {
        if let failure { throw failure }
        if closed { throw TailingError.closed }
    }

    private func terminalError(or fallback: Error) -> Error {
        do { try checkHealth() } catch { return error }
        return fallback
    }

    private func tracked(_ socket: TailingSocket) throws -> TailingSocket {
        condition.lock()
        defer { condition.unlock() }
        if closed { socket.close(); throw TailingError.closed }
        resources.append(socket)
        return socket
    }

    private func fail(_ error: Error) {
        condition.lock()
        let shouldFail = !closed && failure == nil
        if shouldFail { failure = error }
        condition.unlock()
        if shouldFail { close() }
    }

    func close() {
        condition.lock()
        if closed { condition.unlock(); return }
        closed = true
        p2cChannel = nil
        pendingSwitchFront = false
        let sockets = resources
        resources.removeAll()
        condition.broadcast()
        condition.unlock()
        sockets.forEach { $0.close() }
    }
}
