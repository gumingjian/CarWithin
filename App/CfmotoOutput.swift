import CoreImage
import Foundation
import VideoToolbox

/// 春风仪表（HUName 形如 CFMOTO-xxxxxx）的输出规格。
/// 仪表原生像素：5 寸 800×386，6.2 寸 1024×515；H.264 4:2:0 要求偶数，
/// 1024×515 按 1024×516 编码，协议里回给仪表的就是实际编码尺寸。
///
/// 2026-11-26 改动（对齐极核 AE2 Pro 逻辑，见 TailingDisplayProfile.zeehoAE2）：
/// 5 寸不再写死 30 FPS / 3.5 Mbit/s，改成默认 25 FPS / 2.5 Mbit/s，
/// 实际帧率、码率跟仪表协商结果走：码率 = 2_500_000 * fps / 25。
/// 尺寸也不再按 16 对齐（800×386 会被压成 800×384），
/// 改成只保证偶数（800×386 保持 800×386，1024×515 编成 1024×516）。
struct CfmotoProfile: Equatable {
    let width: Int
    let height: Int
    let fps: Int
    let bitrate: Int
    let label: String
    /// 回给仪表的尺寸上限。仪表显示缓冲较小的机型（如五羊本田）需要它，nil 表示不限制。
    var sizeCap: InstrumentFrameSize? = nil

    var discoversEasyConn = false
    var pxcVariant: PxcConnection.Variant = .standard
    /// 覆盖探测/身份回包里的 packageName（部分亿连车机只认特定包名）。
    var packageOverride: String? = nil

    static let fiveInch = CfmotoProfile(width: 800, height: 386, fps: 25, bitrate: 2_500_000, label: "春风 5 寸")
    static let sixInch = CfmotoProfile(width: 1024, height: 515, fps: 30, bitrate: 4_500_000, label: "春风 6.2 寸")
    /// 五羊本田：仪表报 480x638（fps=0，需放开校验），PXC 尺寸对齐后 480x624。
    /// 实测该仪表显示缓冲上限约 432x528，超过（如 480x624）会黑屏，所以把回包尺寸限死。
    /// 注意 width/height 是**给 iOS 的 CarPlay 渲染尺寸**，必须是 VideoToolbox 硬解友好的
    /// 标准尺寸；实测 432 宽会让 iPhone 解码报 -12911，因此这里用 480x640（3:4 竖屏）。
    /// 五羊本田尺寸选项。nil 表示"自动"：回包跟随仪表上报，渲染用上次学到的尺寸。
    static let wuyangSizeOptions: [InstrumentFrameSize?] = [
        nil,
        InstrumentFrameSize(width: 480, height: 624),    // 竖屏
        InstrumentFrameSize(width: 480, height: 320),    // 横屏 3:2
        InstrumentFrameSize(width: 800, height: 480),    // 横屏 5:3
        InstrumentFrameSize(width: 1024, height: 600),   // 横屏 16:9
        InstrumentFrameSize(width: 640, height: 854),    // 竖屏 · 图标更小
        InstrumentFrameSize(width: 800, height: 1066)    // 竖屏 · 图标最小
    ]

    static let wuyangSizeTitles = [
        "自动（跟随车机）",
        "480×624 竖屏",
        "480×320 横屏",
        "800×480 横屏",
        "1024×600 横屏",
        "640×854 竖屏 · 图标小",
        "800×1066 竖屏 · 图标最小"
    ]

    /// CarPlay 侧用 render（决定 UI 密度），PXC 回包用 cap（决定仪表显示尺寸）。
    /// cap 为 nil 表示"自动"：不限制，直接采用仪表上报的尺寸（换车型即插即用）。
    /// fps 可选 30 / 60；60 帧时码率提一档，避免每帧预算减半后画面变糊。
    static func honda(cap: InstrumentFrameSize?, render: InstrumentFrameSize, fps: Int = 30) -> CfmotoProfile {
        let base = render.width * render.height > 640 * 854 ? 5_000_000 : 3_000_000
        let bitrate = fps >= 60 ? base * 3 / 2 : base
        return CfmotoProfile(width: render.width, height: render.height, fps: fps, bitrate: bitrate,
                             label: "本田", sizeCap: cap)
    }


    var encodeWidth: Int { width - width % 2 }
    var encodeHeight: Int { height % 2 == 0 ? height : height + 1 }
    var sourceFPS: Int { max(30, fps) }
    var title: String { "\(width)×\(height)" }

    /// 极核 AE2 逻辑：只保证偶数，不按 16 对齐。
    /// 800×386 → 800×386，1024×515 → 1024×516。
    var pxcWidth: Int { width & ~1 }
    var pxcHeight: Int { height % 2 == 0 ? height : height + 1 }

    /// 极核码率公式：2.5 Mbit/s @25 FPS，按协商帧率线性换算。
    static func bitrate(for fps: Int) -> Int { 2_500_000 * max(1, fps) / 25 }
}

/// 春风仪表投屏输出：把 CarPlay 的 H.264 解回像素，缩放成仪表尺寸重新编码，
/// 再按仪表逐帧请求（PXC 协议，10920/10921/10922）送过去。
/// 握手、身份、SN 校验、媒体配置全部由 PxcConnection 负责。
final class CfmotoOutput {
    /// 上次握手时仪表最终协商出的尺寸（"宽x高"）。用于下次启动时自动匹配渲染尺寸。
    /// v2 起存的是 1.0.6 偶数对齐语义下的协商尺寸；旧版 16 对齐时期存的值（无 .v2 后缀的键）直接弃用，避免脏数据命中。
    static let learnedSizeKey = "wuyangLearnedSize.v2"
    static let learnedSizeDateKey = "wuyangLearnedSizeAt.v2"

    /// 记录一次协商出的尺寸，供下次启动自动匹配。
    /// 同时按车机 HUID 存一份独立记录：多台五羊车机互不污染（全局键仍保留，作为最近一次学习结果供渲染选择）。
    static func recordLearnedSize(_ size: PxcConnection.MediaSize, huid: String? = nil, name: String? = nil) {
        UserDefaults.standard.set("\(size.width)x\(size.height)", forKey: learnedSizeKey)
        UserDefaults.standard.set(Date(), forKey: learnedSizeDateKey)
        guard let huid, !huid.isEmpty else { return }
        var records = learnedDashboards().filter { $0.huid != huid }
        records.insert(LearnedDashboard(huid: huid, name: name ?? "", width: size.width, height: size.height, updatedAt: Date()), at: 0)
        if records.count > 16 { records = Array(records.prefix(16)) }
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: learnedRecordsKey)
        }
    }

    /// 一台车机的学习记录（尺寸 = 该车机最终协商出的回包/渲染尺寸）。
    struct LearnedDashboard: Codable, Equatable {
        var huid: String
        var name: String
        var width: Int
        var height: Int
        var updatedAt: Date
    }

    static let learnedRecordsKey = "wuyangLearnedSizes.v2"

    /// 全部车机的学习记录，最近更新的在前。
    static func learnedDashboards() -> [LearnedDashboard] {
        guard let data = UserDefaults.standard.data(forKey: learnedRecordsKey),
              let records = try? JSONDecoder().decode([LearnedDashboard].self, from: data) else { return [] }
        return records.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// 清除全部学习记录（含最近一次学习结果），下次连接重新学习。
    static func clearLearnedSizes() {
        UserDefaults.standard.removeObject(forKey: learnedSizeKey)
        UserDefaults.standard.removeObject(forKey: learnedSizeDateKey)
        UserDefaults.standard.removeObject(forKey: learnedRecordsKey)
    }

    /// 读取上次学到的尺寸；没有则返回 nil。
    static func learnedSize() -> InstrumentFrameSize? {
        guard let raw = UserDefaults.standard.string(forKey: learnedSizeKey) else { return nil }
        let parts = raw.lowercased().split(separator: "x")
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]), w >= 64, h >= 64 else { return nil }
        return InstrumentFrameSize(width: w, height: h)
    }

    /// 判断两个 IPv4 是否在同一 /24 网段（用于挑选与仪表同网段的本机地址）。
    static func sameSubnet(_ a: String, _ b: String) -> Bool {
        let pa = a.split(separator: ".").prefix(3)
        let pb = b.split(separator: ".").prefix(3)
        return pa.count == 3 && pa == pb
    }

    private let queue: DispatchQueue
    private var session: Session?

    init(name: String = "cfmoto") {
        queue = DispatchQueue(label: "CarWithin.\(name)", qos: .userInitiated)
    }

    deinit { stop() }

    func start(localAddress: String, targetAddress: String, phone: TailingPhoneInfo, profile: CfmotoProfile,
               onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
               requestKeyframe: @escaping () -> Void, onGiveUp: (() -> Void)? = nil,
               onTouch: (([TouchPoint]) -> Void)? = nil, onNightMode: ((Bool) -> Void)? = nil,
               onTouchEdge: (() -> Void)? = nil,
               onSizeUpdate: ((Int, Int, Int, Int) -> Void)? = nil) {
        stop()
        let next = Session(queue: queue, localAddress: localAddress, targetAddress: targetAddress,
                           phone: phone, profile: profile,
                           onState: onState, onLog: onLog, requestKeyframe: requestKeyframe, onGiveUp: onGiveUp,
                           onTouch: onTouch, onNightMode: onNightMode,
                           onTouchEdge: onTouchEdge, onSizeUpdate: onSizeUpdate)
        session = next
        next.start()
    }

    func append(_ data: Data, codec: VideoCodec, keyframe: Bool) {
        guard codec == .h264 else { return }
        session?.append(data, keyframe: keyframe)
    }

    func stop() {
        guard let previous = session else { return }
        session = nil
        previous.cancel()
        queue.async { previous.close() }
    }

    private final class Session: @unchecked Sendable {
        let queue: DispatchQueue
        let profile: CfmotoProfile
        let onState: (String) -> Void
        let onLog: (String) -> Void
        let requestKeyframe: () -> Void
        let onGiveUp: (() -> Void)?
        let onTouch: (([TouchPoint]) -> Void)?
        let onNightMode: ((Bool) -> Void)?
        let onTouchEdge: (() -> Void)?
        /// 仪表尺寸与本次渲染尺寸不一致时回调：(仪表宽, 仪表高, 渲染宽, 渲染高)。
        let onSizeUpdate: ((Int, Int, Int, Int) -> Void)?
        private let lock = NSLock()
        private var cancelled = false
        private var acceptingFrames = true
        private var queued = 0
        private var receivedFrames = 0
        private var skipping = false
        private var decoded: CVPixelBuffer?
        private var decodeError: Error?
        private var encoded: Result<H264EncodedFrame, Error>?

        private var localAddress: String
        private let targetAddress: String
        private let phone: TailingPhoneInfo
        private var encodeWidth: Int
        private var encodeHeight: Int
        /// 极核逻辑：帧率、码率不写死，跟仪表协商结果走。
        /// 协商前用 profile 的默认值（5 寸 25 FPS / 2.5 Mbit/s），协商后用仪表报的 fps 换算。
        private var effectiveFps: Int
        private var effectiveBitrate: Int
        private var connection: PxcConnection?
        private var decoder: TailingH264Decoder?
        private var encoder: H264Encoder?
        private var parameters = VideoParameterSets(codec: .h264)
        private var waitingForIDR = true
        private var latest: CVPixelBuffer?
        private lazy var compositor = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
        private var scalerPool: CVPixelBufferPool?
        private var scalerPoolWidth = 0
        private var scalerPoolHeight = 0
        private var lastKeyframe = -Double.infinity
        private var lastCodecFailure = -Double.infinity
        private var status = ""

        init(queue: DispatchQueue, localAddress: String, targetAddress: String, phone: TailingPhoneInfo,
             profile: CfmotoProfile, onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
             requestKeyframe: @escaping () -> Void, onGiveUp: (() -> Void)? = nil,
             onTouch: (([TouchPoint]) -> Void)? = nil, onNightMode: ((Bool) -> Void)? = nil,
             onTouchEdge: (() -> Void)? = nil,
             onSizeUpdate: ((Int, Int, Int, Int) -> Void)? = nil) {
            self.queue = queue
            self.localAddress = localAddress
            self.targetAddress = targetAddress
            self.phone = phone
            self.profile = profile
            self.encodeWidth = profile.pxcWidth
            self.encodeHeight = profile.pxcHeight
            self.effectiveFps = profile.fps
            self.effectiveBitrate = profile.bitrate
            self.onState = onState
            self.onLog = onLog
            self.requestKeyframe = requestKeyframe
            self.onGiveUp = onGiveUp
            self.onTouch = onTouch
            self.onNightMode = onNightMode
            self.onTouchEdge = onTouchEdge
            self.onSizeUpdate = onSizeUpdate
        }

        func start() {
            report("正在连接\(profile.label)仪表…")
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                var retryAttempt = 0
                let retryDelays = [1.5, 3.0, 5.0]
                var disconnectedSince: TimeInterval?
                let identityProvider: () throws -> TailingIdentity =
                    profile.pxcVariant == .ns150la ? NS150LAIdentity.load : TailingIdentity.load
                while active {
                    // 熄火/切换 Wi-Fi 后本机 IP 会变，必须每次重连前重新取；
                    // 否则会一直绑定已经不存在的旧地址，报 49 (EADDRNOTAVAIL) 无限重连。
                    // 只接受与仪表同网段的地址：手机连错 Wi-Fi 时宁可等待，也不绑错网卡。
                    let locals = ReceiverConfiguration.localIPv4Addresses()
                    if let fresh = locals.first(where: { CfmotoOutput.sameSubnet($0, targetAddress) }) {
                        if fresh != localAddress {
                            onLog("\(profile.label) 本机地址已更新为 \(fresh)")
                            localAddress = fresh
                        }
                    } else if profile.pxcVariant == .honda {
                        onLog("\(profile.label) 未找到与仪表 \(targetAddress) 同网段的本机地址，等待 Wi-Fi…")
                        Thread.sleep(forTimeInterval: 1.0)
                        continue
                    }
                    var attemptAddress = localAddress
                    if profile.pxcVariant.usesWakeProbe, let since = disconnectedSince {
                        if reconnectExpired(since: since) { break }
                        guard let current = PxcConnection.ns150laRetryAddress(
                            initial: localAddress, current: ReceiverConfiguration.wifiIPv4Address()) else {
                            report("等待重新连接仪表 Wi-Fi…")
                            sleepWhileActive(retryDelays[0])
                            continue
                        }
                        attemptAddress = current
                    }
                    let conn = PxcConnection(localIP: attemptAddress, targetIP: targetAddress,
                                             phone: phone, dashboard: profile.label,
                                             sizeCap: profile.sizeCap,
                                             identityProvider: identityProvider,
                                             discoversEasyConn: profile.discoversEasyConn,
                                             variant: profile.pxcVariant,
                                             packageOverride: profile.packageOverride,
                                             onTouch: onTouch, onNightMode: onNightMode,
                                             onTouchEdge: onTouchEdge, log: onLog)
                    guard installConnection(conn) else { break }
                    do {
                        try conn.start()
                        guard active else { break }
                        let size = conn.mediaSize
                        var previous = (width: 0, height: 0)
                        queue.sync {
                            // 记录协商前的渲染尺寸，用于判断是否需要提示用户重启。
                            previous = (encodeWidth, encodeHeight)
                            encodeWidth = size.width
                            encodeHeight = size.height
                            // 极核逻辑：用仪表报的 fps，码率按 2.5 Mbit/s @25 FPS 线性换算。
                            // 例：仪表报 25 → 2.5 Mbit/s，报 30 → 3.0 Mbit/s。
                            effectiveFps = profile == .fiveInch ? size.fps : profile.fps
                            effectiveBitrate = profile == .fiveInch ? CfmotoProfile.bitrate(for: size.fps) : profile.bitrate
                            encoder?.invalidate()
                            encoder = nil
                            lastKeyframe = -.infinity
                        }
                        onLog("\(profile.label)协商尺寸 \(size.width)×\(size.height)@\(size.fps)，编码 \(effectiveFps) FPS / \(String(format: "%.1f", Double(effectiveBitrate) / 1_000_000)) Mbit/s")
                        // 仪表实际尺寸与本次 CarPlay 渲染尺寸不一致时，提示用户断开重连。
                        // CarPlay 的渲染尺寸在请求启动那一刻就定死了，无法在会话中途更改，
                        // 但学习值已经写入，重连后就会用正确尺寸渲染（零缩放）。
                        if previous.width > 0, previous.height > 0,
                           abs(previous.width - size.width) > 8 || abs(previous.height - size.height) > 8 {
                            onSizeUpdate?(size.width, size.height, previous.width, previous.height)
                        }
                        // 五羊版尺寸学习：记住这台仪表最终协商出的尺寸（已经过 sizeCap 与偶数对齐），
                        // 下次启动时若用户没有手动指定，就按这个尺寸渲染 CarPlay，保持零缩放开销。
                        CfmotoOutput.recordLearnedSize(size, huid: conn.dashboardHUID, name: conn.dashboardHUName)
                        report("仪表已连接，等待 CarPlay 画面…")
                        var first = true
                        var lastEncodedData: Data?
                        var nextFrame = ProcessInfo.processInfo.systemUptime
                        let respondsToEveryPull = profile.pxcVariant.respondsToEveryPull
                        let waivablePullDelay = profile.pxcVariant == .ns150gx25
                        let interval = 1.0 / Double(effectiveFps)
                        while active {
                            try conn.checkHealth()
                            if respondsToEveryPull { try conn.waitForH264Request() }
                            let ready = queue.sync { latest != nil }
                            if waivablePullDelay {
                                if !ready {
                                    try conn.sendEmptyFrame()
                                    continue
                                }
                                while active {
                                    try conn.checkHealth()
                                    let remaining = nextFrame - ProcessInfo.processInfo.systemUptime
                                    if remaining <= 0 { break }
                                    Thread.sleep(forTimeInterval: min(remaining, 0.02))
                                }
                                guard active else { break }
                                let now = ProcessInfo.processInfo.systemUptime
                                nextFrame = (now - nextFrame > interval) ? (now + interval) : (nextFrame + interval)
                            } else {
                                let remaining = nextFrame - ProcessInfo.processInfo.systemUptime
                                if !ready || remaining > 0 {
                                    if respondsToEveryPull { try conn.sendEmptyFrame() }
                                    else { Thread.sleep(forTimeInterval: ready ? min(remaining, 0.04) : 0.05) }
                                    continue
                                }
                                if !respondsToEveryPull { try conn.waitForH264Request() }
                                nextFrame = ProcessInfo.processInfo.systemUptime + interval
                            }
                            guard active else { break }
                            let result = queue.sync { () -> H264EncodedFrame? in
                                guard active, let image = latest else { return nil }
                                return encode(image, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: first)
                            }
                            guard let result else {
                                if respondsToEveryPull { try conn.sendEmptyFrame(); continue }
                                // 五羊版保活：编码失败（典型是切后台时 VideoToolbox 故障）时先重发上一帧，
                                // 避免仪表等帧超时掐断连接；然后再走下面的恢复等待。
                                if let cached = lastEncodedData {
                                    try? conn.sendH264(cached)
                                    onLog("\(profile.label)编码失败，已重发上一帧保活")
                                }
                                // 仪表已经拉帧，这里保留请求，最多等 3 秒以容忍锁屏重建期间的编码恢复与关键帧到达。
                                var recovered: H264EncodedFrame?
                                for _ in 0..<60 where active && recovered == nil {
                                    try conn.checkHealth()
                                    Thread.sleep(forTimeInterval: 0.05)
                                    recovered = queue.sync {
                                        guard let image = latest else { return nil }
                                        return encode(image, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: true)
                                    }
                                }
                                guard let recovered else { throw TailingError.timeout("等待 H.264 编码画面") }
                                lastEncodedData = recovered.data
                                try conn.sendH264(recovered.data, keyframe: recovered.isKeyframe)
                                retryAttempt = 0; disconnectedSince = nil
                                first = false
                                report("正在投屏 · \(encodeWidth)×\(encodeHeight) · H.264")
                                continue
                            }
                            lastEncodedData = result.data
                            try conn.sendH264(result.data, keyframe: result.isKeyframe)
                            retryAttempt = 0; disconnectedSince = nil
                            first = false
                            report("正在投屏 · \(encodeWidth)×\(encodeHeight) · H.264")
                        }
                    } catch {
                        if active {
                            if profile.discoversEasyConn && !profile.pxcVariant.respondsToEveryPull {
                                onLog("\(profile.label)输出失败：\(error.localizedDescription)")
                                break
                            }
                            let now = ProcessInfo.processInfo.systemUptime
                            if disconnectedSince == nil { disconnectedSince = now }
                            clearConnection(conn)
                            conn.close()
                            if let since = disconnectedSince, reconnectExpired(since: since, now: now) { break }
                            let delay = retryDelays[min(retryAttempt, retryDelays.count - 1)]
                            retryAttempt += 1
                            onLog("\(profile.label)输出中断（\(error.localizedDescription)），\(String(format: "%.1f", delay)) 秒后自动重连（第 \(retryAttempt) 次）")
                            report("\(profile.label)断开，正在重连…")
                            sleepWhileActive(delay)
                            continue
                        }
                    }
                    clearConnection(conn)
                    conn.close()
                }
                closeCurrentConnection()
                queue.async { [self] in close() }
            }
        }

        private var active: Bool { lock.withLock { !cancelled } }

        private func reconnectExpired(since: TimeInterval, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
            guard now - since >= 180 else { return false }
            onLog("\(profile.label)连续 3 分钟无法连接仪表，已自动停止以节省后台资源")
            report("\(profile.label)持续连接失败，已自动停止")
            onGiveUp?()
            return true
        }

        private func installConnection(_ next: PxcConnection) -> Bool {
            let previous: PxcConnection? = lock.withLock {
                guard !cancelled else { return nil }
                let old = connection
                connection = next
                return old
            }
            previous?.close()
            return active
        }

        private func clearConnection(_ target: PxcConnection) {
            lock.withLock {
                if connection === target { connection = nil }
            }
        }

        private func closeCurrentConnection() {
            let current = lock.withLock { () -> PxcConnection? in
                let old = connection
                connection = nil
                return old
            }
            current?.close()
        }

        private func sleepWhileActive(_ seconds: TimeInterval) {
            let deadline = ProcessInfo.processInfo.systemUptime + seconds
            while active {
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                if remaining <= 0 { break }
                Thread.sleep(forTimeInterval: min(remaining, 0.05))
            }
        }

        func cancel() {
            let current = lock.withLock { () -> PxcConnection? in
                cancelled = true
                let old = connection
                connection = nil
                return old
            }
            current?.close()
        }

        func append(_ data: Data, keyframe: Bool) {
            var firstFrame = false
            let (accepted, needsKeyframe) = lock.withLock {
                guard !cancelled, acceptingFrames else { return (false, false) }
                receivedFrames += 1
                if receivedFrames == 1 { firstFrame = true }
                if queued >= 6 {
                    let request = !skipping
                    skipping = true
                    return (false, request)
                }
                guard !skipping || keyframe else { return (false, false) }
                skipping = false
                queued += 1
                return (true, false)
            }
            if firstFrame { onLog("\(profile.label) 已收到 CarPlay 视频帧（首帧 \(data.count) 字节，关键帧=\(keyframe)）") }
            if needsKeyframe { requestKeyframe() }
            guard accepted else { return }
            queue.async { [self] in
                defer { lock.withLock { queued -= 1 } }
                guard lock.withLock({ !cancelled && acceptingFrames }) else { return }
                decode(data, keyframe: keyframe)
            }
        }

        private func decode(_ data: Data, keyframe: Bool) {
            autoreleasepool {
                do {
                    var picture: [Data] = []
                    for unit in try AnnexB.units(in: data) {
                        if VideoCodec.h264.parameterSet(unit) != nil {
                            if parameters.absorb(unit) { waitingForIDR = true }
                        } else { picture.append(unit) }
                    }
                    if waitingForIDR {
                        guard parameters.isComplete, keyframe, !picture.isEmpty else { return }
                        guard ProcessInfo.processInfo.systemUptime - lastCodecFailure >= 0.5 else {
                            requestKeyframe()
                            return
                        }
                        decoder?.invalidate()
                        decoder = try TailingH264Decoder(configuration: parameters.decoderConfigurationRecord(),
                            output: { [weak self] image in
                                guard let self else { return }
                                self.lock.withLock { self.decoded = image }
                            }, failure: { [weak self] error in
                                guard let self else { return }
                                self.lock.withLock { self.decodeError = error }
                            })
                        waitingForIDR = false
                    }
                    guard let decoder, !picture.isEmpty else { return }
                    try decoder.decode(AnnexB.lengthPrefixed(picture),
                        presentationTimeMicroseconds: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000), isKeyframe: keyframe)
                    decoder.waitForFrames()
                    let (image, error) = lock.withLock {
                        defer { decoded = nil; decodeError = nil }
                        return (decoded, decodeError)
                    }
                    if let error { throw error }
                    if let image { latest = image }
                } catch {
                    decoder?.invalidate()
                    decoder = nil
                    lock.withLock { decoded = nil; decodeError = nil }
                    waitingForIDR = true
                    logCodecFailure("解码", error)
                    requestKeyframe()
                }
            }
        }

        private func encode(_ image: CVPixelBuffer, at now: Double, forceKeyframe: Bool) -> H264EncodedFrame? {
            autoreleasepool {
                do {
                    if encoder == nil {
                        guard now - lastCodecFailure >= 0.5 else { return nil }
                        let level = profile.pxcVariant == .ns150la ? kVTProfileLevel_H264_Baseline_3_1 : kVTProfileLevel_H264_Baseline_AutoLevel
                        encoder = try H264Encoder(width: encodeWidth, height: encodeHeight,
                                                  fps: effectiveFps, bitrate: effectiveBitrate, profileLevel: level) { [weak self] result in
                            guard let self else { return }
                            self.lock.withLock { self.encoded = result }
                        }
                        lastKeyframe = -.infinity
                    }
                    guard let encoder else { return nil }
                    let stamp = CMTime(seconds: now, preferredTimescale: 1_000_000)
                    try encoder.encode(try fittedImage(image), presentationTime: stamp,
                                       forceKeyframe: forceKeyframe || lastKeyframe == -.infinity)
                    encoder.complete()
                    let result = lock.withLock {
                        defer { encoded = nil }
                        return encoded
                    }
                    let frame = try result?.get()
                    if frame?.isKeyframe == true { lastKeyframe = now }
                    return frame
                } catch H264EncoderError.frameDropped {
                    return nil
                } catch {
                    encoder?.invalidate()
                    encoder = nil
                    lastKeyframe = -.infinity
                    lock.withLock { encoded = nil }
                    logCodecFailure("编码", error)
                    return nil
                }
            }
        }

        private func fittedImage(_ image: CVPixelBuffer) throws -> CVPixelBuffer {
            let width = encodeWidth, height = encodeHeight
            if CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height { return image }
            // 用 CVPixelBufferPool 复用缩放缓冲：每帧 CVPixelBufferCreate 会让 IOSurface
            // 数量在几分钟内累积到系统上限，息屏后被 jetsam 杀掉进程。
            if scalerPool == nil || scalerPoolWidth != width || scalerPoolHeight != height {
                let attrs: [CFString: Any] = [
                    kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey: width,
                    kCVPixelBufferHeightKey: height,
                    kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
                ]
                var pool: CVPixelBufferPool?
                let poolAttrs = [kCVPixelBufferPoolMinimumBufferCountKey: 3] as CFDictionary
                CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs, attrs as CFDictionary, &pool)
                scalerPool = pool
                scalerPoolWidth = width
                scalerPoolHeight = height
            }
            var optionalBuffer: CVPixelBuffer?
            if let pool = scalerPool {
                CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &optionalBuffer)
            }
            guard let buffer = optionalBuffer else {
                throw ConfigurationError("无法分配\(profile.label)缩放画面")
            }
            let source = CIImage(cvPixelBuffer: image)
            let scale = min(CGFloat(width) / source.extent.width, CGFloat(height) / source.extent.height)
            let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let positioned = scaled.transformed(by: CGAffineTransform(
                translationX: (CGFloat(width) - scaled.extent.width) / 2,
                y: (CGFloat(height) - scaled.extent.height) / 2))
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            compositor.render(positioned.composited(over: CIImage(color: .black)).cropped(to: bounds),
                              to: buffer, bounds: bounds, colorSpace: CGColorSpaceCreateDeviceRGB())
            return buffer
        }

        private func logCodecFailure(_ stage: String, _ error: Error) {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastCodecFailure > 4 { onLog("\(profile.label)\(stage)恢复：\(error.localizedDescription)") }
            lastCodecFailure = now
        }

        private func report(_ message: String) {
            guard active, message != status else { return }
            status = message
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active else { return }
                self.onState(message)
            }
        }

        func close() {
            lock.withLock { acceptingFrames = false }
            closeCurrentConnection()
            decoder?.invalidate()
            decoder = nil
            encoder?.invalidate()
            encoder = nil
            scalerPool = nil
            scalerPoolWidth = 0
            scalerPoolHeight = 0
            latest = nil
        }
    }
}
