// ECPSession.swift
// Carbit / 驾驶伴侣（ECP·PXC）手机端会话：四端口连接 → HELLO → MIRROR_CONTROL → 画布协商 → 拉帧推流 → 触摸回传。
// 与「桥接-驾驶伴侣版」APK 的 EcpWifiClient + P2cInitiator + EcpReq 行为对齐。

import Foundation

public final class ECPSession {

    public enum Port {
        public static let signaling: UInt16 = 10922
        public static let control: UInt16 = 10921
        public static let video: UInt16 = 10920
        public static let audio: UInt16 = 10923
    }

    public struct Callbacks {
        public var log: (String) -> Void
        /// 车机协商出的画布：宽、高、fps、orientation(1/2/4)
        public var onCaptureConfig: ((Int, Int, Int, Int) -> Void)?
        /// 车机触摸（坐标是车机画布像素）
        public var onTouch: ((ECPTouchEvent) -> Void)?
        /// 车机拉帧：收到一次就应尽快交出一帧 Annex-B
        public var onVideoPull: (() -> Void)?
        /// 收到车机 HELLO / 其他关键事件
        public var onEvent: ((String) -> Void)?

        public init(log: @escaping (String) -> Void) {
            self.log = log
        }
    }

    public let host: String
    public let callbacks: Callbacks

    /// 车机是否在「一拉一帧」模式；false 时自由推送（每帧都发）
    public var pullDriven = true
    /// 是否连 10923 音频通道
    public var enableAudio = true

    public private(set) var portsOpen: [UInt16: Bool] = [:]

    private var signaling: ECPTCPClient?
    private var control: ECPTCPClient?
    private var video: ECPTCPClient?
    private var audio: ECPTCPClient?

    private let signalingDecoder = ECPCodec.StreamDecoder()
    private let controlDecoder = ECPReq.StreamDecoder()
    private let videoDecoder = ECPReq.StreamDecoder()
    private let stateLock = NSLock()

    private var p2cStarted = false
    private var stopped = false
    private var heartbeatThread: Thread?
    private var handshakeThread: Thread?
    private var connectThread: Thread?
    private var beatIndex = 0

    private let creditCondition = NSCondition()
    private var pullCredits = 0
    private var lastPullAt = Date.distantPast
    private let pullStaleInterval: TimeInterval = 3.0

    private var negotiatedSize: (width: Int, height: Int, fps: Int, orientation: Int)?

    public init(host: String, callbacks: Callbacks) {
        self.host = host
        self.callbacks = callbacks
    }

    // MARK: - 生命周期

    public func start() {
        stateLock.lock()
        guard !stopped else { stateLock.unlock(); return }
        stateLock.unlock()

        let thread = Thread { [weak self] in self?.runConnectSequence() }
        thread.name = "ecp-session"
        thread.stackSize = 1 << 20
        connectThread = thread
        thread.start()
    }

    public func stop() {
        stateLock.lock()
        stopped = true
        stateLock.unlock()

        heartbeatThread?.cancel()
        heartbeatThread = nil
        signaling?.closeConnection(reason: "session stop")
        control?.closeConnection(reason: "session stop")
        video?.closeConnection(reason: "session stop")
        audio?.closeConnection(reason: "session stop")
        signaling = nil
        control = nil
        video = nil
        audio = nil
        log("会话已停止")
    }

    // MARK: - 连接顺序（10922 → 10921 → 10920 → 10923）

    private func runConnectSequence() {
        log("开始连接车机 \(host)：10922(信令) / 10921(控制) / 10920(视频) / 10923(音频)")

        let sig = ECPTCPClient(host: host, port: Port.signaling)
        guard sig.open() else {
            portsOpen[Port.signaling] = false
            log("✗ 10922 连不上 → 车机没在监听（没进无线投屏/CarLife 等待界面）、IP 填错、或不同网段")
            callbacks.onEvent?("signaling unreachable")
            return
        }
        portsOpen[Port.signaling] = true
        log("✓ 10922 信令通道已连上（车机有反应）")
        signaling = sig

        sig.onData = { [weak self] data in
            guard let self else { return }
            for frame in self.signalingDecoder.offer(data) {
                self.handleSignaling(frame)
            }
        }
        sig.onClose = { [weak self] reason in
            self?.log("10922 断开：\(reason)")
        }

        // 信令静默 1.2s 再主动发 HELLO（桥接版 EcpWifiClient 的行为）
        let hs = Thread { [weak self] in
            guard let self else { return }
            Thread.sleep(forTimeInterval: 1.2)
            if self.stopped { return }
            _ = self.sendSignaling(ECPFrame(ECPCmd.hello, payload: self.phoneInfoPayload()))
            self.log("→ 已主动发 HELLO 0x00010000，等车机回 0x00010001")
            // 无论车机是否回 HELLO，都开始 P2C 主动信令（MIRROR_CONTROL + 心跳）
            self.startP2CIfNeeded(boundBy: ECPCmd.hello)
        }
        hs.name = "ecp-handshake"
        hs.stackSize = 256 * 1024
        handshakeThread = hs
        hs.start()

        // 其余端口并行连，互不阻塞
        connectPort(Port.control) { [weak self] client in
            guard let self, let client else { return }
            self.control = client
            client.onData = { [weak self] data in
                guard let self else { return }
                for req in self.controlDecoder.offer(data) {
                    self.handleControl(req)
                }
            }
            client.onClose = { [weak self] reason in self?.log("10921 控制通道断开：\(reason)") }
            if let size = self.negotiatedSize {
                self.log("10921 控制通道已连上（画布 \(size.width)x\(size.height)@\(size.fps) 已知）")
            }
        }

        connectPort(Port.video) { [weak self] client in
            guard let self, let client else { return }
            self.video = client
            client.onData = { [weak self] data in
                guard let self else { return }
                for req in self.videoDecoder.offer(data) {
                    if req.type == ECPReq.Kind.videoPull.rawValue {
                        self.grantPullCredit()
                    }
                }
            }
            client.onClose = { [weak self] reason in self?.log("10920 视频通道断开：\(reason)") }
        }

        if enableAudio {
            connectPort(Port.audio) { [weak self] client in
                guard let self, let client else { return }
                self.audio = client
            }
        }
    }

    private func connectPort(_ port: UInt16, completion: @escaping (ECPTCPClient?) -> Void) {
        let thread = Thread { [weak self] in
            guard let self else { return }
            let client = ECPTCPClient(host: self.host, port: port)
            if client.open(), !self.stopped {
                self.portsOpen[port] = true
                self.log("✓ \(port) 通道已连上")
                completion(client)
            } else {
                self.portsOpen[port] = false
                self.log("✗ \(port) 连不上")
                completion(nil)
            }
        }
        thread.name = "ecp-connect-\(port)"
        thread.start()
    }

    // MARK: - 信令

    private func handleSignaling(_ frame: ECPFrame) {
        log("← 10922 \(frame.cmdHex) len=\(frame.payload.count) \(frame.hex)")

        if frame.cmd == ECPCmd.hello || frame.cmd == ECPCmd.altHello {
            let ack = frame.reply(payload: phoneInfoPayload())
            _ = sendSignaling(ack)
            log("→ 回 HELLO_ACK 0x00010001（并启动 MIRROR_CONTROL + 心跳）")
            callbacks.onEvent?("hello")
            negotiatedSize = nil
            startP2CIfNeeded(boundBy: frame.cmd)
            return
        }

        guard ECPCmd.isRequest(frame.cmd), !ECPCmd.noReply(frame.cmd) else { return }

        if ECPCmd.isKnownRequest(frame.cmd) {
            if frame.cmd == ECPCmd.timeCmd {
                _ = sendSignaling(frame.reply(payload: timePayload()))
            } else {
                _ = sendSignaling(frame.reply())
            }
        } else {
            _ = sendSignaling(ECPFrame(ECPCmd.unsupport, ext: [0xFF, 0xFF, 0xFF, 0xFF]))
            log("!! 未知命令 \(frame.cmdHex) → 已回 UNSUPPORT")
        }
    }

    private func startP2CIfNeeded(boundBy cmd: UInt32) {
        stateLock.lock()
        let alreadyStarted = p2cStarted
        p2cStarted = true
        stateLock.unlock()
        guard !alreadyStarted else { return }

        log("P2C 会话绑定 hello=\(String(format: "0x%08x", cmd)) → 启动主动信令")
        sendMirrorControl()

        let beat = Thread { [weak self] in
            guard let self else { return }
            while !self.stopped {
                Thread.sleep(forTimeInterval: 2.0)
                if self.stopped { return }
                self.beatIndex += 1
                let cmd: UInt32 = (self.beatIndex % 7 != 0) ? ECPCmd.heartbeat : 0
                _ = self.sendSignaling(ECPFrame(cmd))
            }
        }
        beat.name = "ecp-heartbeat"
        beat.stackSize = 256 * 1024
        heartbeatThread = beat
        beat.start()
    }

    private func sendMirrorControl() {
        let body = Data("{\"control\":1}".utf8)
        if sendSignaling(ECPFrame(ECPCmd.mirrorControl, payload: body)) {
            log("→ 已发 MIRROR_CONTROL 0x00020590 {\"control\":1}，等车机开 10920/10921")
        } else {
            log("MIRROR_CONTROL 写出失败（10922 输出流没就绪）")
        }
    }

    private func sendSignaling(_ frame: ECPFrame) -> Bool {
        signaling?.write(ECPCodec.encode(frame)) ?? false
    }

    // MARK: - 控制

    private func handleControl(_ req: ECPReq) {
        switch req.type {
        case ECPReq.Kind.touch.rawValue:
            if let event = ECPTouchEvent(body: req.body) {
                callbacks.onTouch?(event)
            }
            return
        case ECPReq.Kind.captureConfig.rawValue:
            if let size = req.captureSize {
                negotiatedSize = size
                log("车机协商画布 \(size.width)x\(size.height) @\(size.fps)fps orientation\(size.orientation)（body[26]=\(req.captureOrientationByte ?? -1)）")
                callbacks.onCaptureConfig?(size.width, size.height, size.fps, size.orientation)
            }
        default:
            break
        }

        log("← 10921 Req type=\(req.type) len=\(req.body.count)")
        if let reply = req.controlReply() {
            let data = ECPReq.encode(type: reply.type, body: reply.body)
            control?.write(data)
        }
    }

    // MARK: - 拉帧信用

    private func grantPullCredit() {
        creditCondition.lock()
        pullCredits = min(pullCredits + 1, 2)
        lastPullAt = Date()
        creditCondition.broadcast()
        creditCondition.unlock()
        callbacks.onVideoPull?()
    }

    private var pullIsLive: Bool {
        Date().timeIntervalSince(lastPullAt) < pullStaleInterval
    }

    // MARK: - 发送视频 / 音频

    @discardableResult
    public func sendVideo(annexB: Data) -> Bool {
        guard let packet = ECPVideo.packetize(annexB: annexB) else { return false }
        guard let video else { return false }

        if pullDriven {
            creditCondition.lock()
            let deadline = Date(timeIntervalSinceNow: 0.25)
            while pullCredits == 0 {
                if !creditCondition.wait(until: deadline) { break }
            }
            let hadCredit = pullCredits > 0
            if hadCredit { pullCredits -= 1 }
            creditCondition.unlock()
            if !hadCredit || !pullIsLive { return false }
        }
        return video.write(packet)
    }

    @discardableResult
    public func sendAudio(aac: Data, streamId: UInt8 = ECPAudio.streamMedia) -> Bool {
        guard let packet = ECPAudio.packetize(aac: aac, streamId: streamId) else { return false }
        return audio?.write(packet) ?? false
    }

    public var isSignalingConnected: Bool { signaling?.isConnected ?? false }
    public var isVideoConnected: Bool { video?.isConnected ?? false }
    public var isControlConnected: Bool { control?.isConnected ?? false }
    public var isAudioConnected: Bool { audio?.isConnected ?? false }

    // MARK: - 载荷

    private func phoneInfoPayload() -> Data {
        let info: [String: Any] = [
            "pxcVersion": "1.0.2",
            "phoneUUID": UUID().uuidString,
            "phoneBrand": "Apple",
            "phoneModel": deviceModel(),
            "phoneOsVersion": ProcessInfo.processInfo.operatingSystemVersionString,
            "phoneOs": "ios",
            "package": "com.hanlinzhou.SameDeviceCarPlayPoC",
            "versionCode": 1,
            "supportH264IFrame": 1,
            "supportFunction": 0,
            "appVersionFingerPrint": "",
            "token": "",
            "pubkey": "",
            "encryptedHUID": "",
            "bluetoothName": ""
        ]
        let data = (try? JSONSerialization.data(withJSONObject: info, options: [])) ?? Data()
        return data
    }

    private func timePayload() -> Data {
        let now = Date().timeIntervalSince1970 * 1000
        let json: [String: Any] = [
            "time": Int(now),
            "currentTime": Int(now),
            "currentTimeZone": "Asia/Shanghai"
        ]
        return (try? JSONSerialization.data(withJSONObject: json, options: [])) ?? Data()
    }

    private func deviceModel() -> String {
        #if canImport(UIKit)
        // 在 iOS 目标里可用；这里避免 import UIKit 影响 Linux 编译
        return "iPhone"
        #else
        return "iPhone"
        #endif
    }

    private func log(_ message: String) {
        callbacks.log(message)
    }
}
