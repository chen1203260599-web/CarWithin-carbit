// CarbitOutput.swift
// 「驾驶伴侣」车机输出：手机主动连车机（ECP / PXC 协议族），把本机 CarPlay 的 H.264 直接推给车机，并把车机触摸回灌到 CarPlay。
// 对应原厂 net.easyconn.carman + 桥接版（com.example.ecp）的 Wi-Fi 无线投屏路径。

import Foundation

final class CarbitOutput {

    var onLog: ((String) -> Void)?
    var onState: ((String) -> Void)?
    var onKeyframeRequest: (() -> Void)?
    var onTouches: (([TouchPoint]) -> Void)?

    private let lock = NSLock()
    private var session: ECPSession?
    private var latest: Data?
    private var stamp = 0
    private var sentStamp = -1
    private var holding: [Int: (x: Double, y: Double)] = [:]
    private var canvas: (width: Int, height: Int, fps: Int, orientation: Int)?
    private var lastPull = Date.distantPast
    private var stopped = true
    private var pump: Thread?
    private var keyFrameWanted = false
    private var framesSent = 0
    private var host = ""

    // MARK: - 生命周期

    func start(host: String, width: Int, height: Int, fps: Int) {
        stop()
        let target = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else {
            onState?("请先填写车机 IP 地址")
            return
        }
        self.host = target
        lock.lock()
        stopped = false
        latest = nil
        holding.removeAll()
        canvas = nil
        framesSent = 0
        lastPull = Date.distantPast
        keyFrameWanted = false
        lock.unlock()

        onState?("正在连接车机 \(target)：信令 10922 / 控制 10921 / 视频 10920")

        var callbacks = ECPSession.Callbacks(log: { [weak self] message in
            self?.onLog?("驾驶伴侣 · \(message)")
        })
        callbacks.onCaptureConfig = { [weak self] width, height, fps, orientation in
            guard let self else { return }
            self.lock.lock()
            self.canvas = (width, height, fps, orientation)
            self.keyFrameWanted = true
            self.lock.unlock()
            self.onLog?("驾驶伴侣 · 车机画布 \(width)×\(height) @\(fps) FPS orientation=\(orientation)")
            self.onState?("车机已握手 · 画布 \(width)×\(height)")
            self.onKeyframeRequest?()
        }
        callbacks.onTouch = { [weak self] event in
            self?.handleTouch(event)
        }
        callbacks.onVideoPull = { [weak self] in
            self?.deliverOneFrame(pulled: true)
        }
        callbacks.onEvent = { [weak self] event in
            self?.onLog?("驾驶伴侣 · 事件 \(event)")
        }

        let session = ECPSession(host: target, callbacks: callbacks)
        session.pullDriven = true
        session.enableAudio = true
        self.session = session
        session.start()
        startPump(fps: fps)
        onState?("等待车机握手 · 车机 IP：\(target)")
    }

    func stop() {
        lock.lock()
        stopped = true
        latest = nil
        holding.removeAll()
        canvas = nil
        lock.unlock()
        pump?.cancel()
        pump = nil
        let previous = session
        session = nil
        previous?.stop()
    }

    // MARK: - 视频

    /// 由 NativeReceiver 在每一帧送到时调用（data 为 Annex-B access unit）。
    func append(_ data: Data, codec: VideoCodec, keyframe: Bool) {
        guard codec == .h264, data.count > 4 else { return }
        var unit = data
        if !ECPVideo.isAnnexB(unit) {
            guard let converted = ECPVideo.annexBFromAVCC(unit) else { return }
            unit = converted
        }
        guard unit.count <= ECPVideo.maxAccessUnit else { return }
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        latest = unit
        stamp += 1
        let pullDriven = session?.pullDriven ?? true
        lock.unlock()
        // 车机不拉帧时（自由推送）立刻发；拉帧模式等 114
        if !pullDriven { deliverOneFrame(pulled: false) }
    }

    private func deliverOneFrame(pulled: Bool) {
        lock.lock()
        guard !stopped, let session else { lock.unlock(); return }
        if pulled { lastPull = Date() }
        if !pulled, stamp == sentStamp { lock.unlock(); return }
        guard let unit = latest else {
            let needRequest = !keyFrameWanted
            if needRequest { keyFrameWanted = true }
            lock.unlock()
            if needRequest { onKeyframeRequest?() }
            return
        }
        keyFrameWanted = false
        lock.unlock()

        if session.sendVideo(annexB: unit) {
            lock.lock()
            sentStamp = stamp
            framesSent += 1
            let count = framesSent
            lock.unlock()
            if count <= 3 || count % 120 == 0 { onLog?("驾驶伴侣 · 第 \(count) 帧 \(unit.count) 字节已送出") }
        } else if pulled {
            onKeyframeRequest?()
        }
    }

    /// 车机若一直不发 114（不拉帧），4 秒后自动切换为自由推送，避免卡在第一帧。
    private func startPump(fps: Int) {
        let pump = Thread { [weak self] in
            guard let self else { return }
            while true {
                self.lock.lock()
                let stopped = self.stopped
                let measured = self.canvas?.fps ?? fps
                let idle = Date().timeIntervalSince(self.lastPull)
                self.lock.unlock()
                if stopped { return }
                if idle > 4, let session = self.session, session.pullDriven {
                    session.pullDriven = false
                    self.onLog?("驾驶伴侣 · 车机 4 秒未拉帧，切换为自由推送")
                }
                let interval = measured > 0 ? 1.0 / Double(min(measured, 60)) : 1.0 / 30.0
                Thread.sleep(forTimeInterval: max(interval, 0.016))
                if let session = self.session, !session.pullDriven { self.deliverOneFrame(pulled: false) }
            }
        }
        pump.name = "carbit-output"
        pump.stackSize = 256 * 1024
        self.pump = pump
        pump.start()
    }

    // MARK: - 触摸

    private func handleTouch(_ event: ECPTouchEvent) {
        lock.lock()
        guard let canvas, canvas.width > 0, canvas.height > 0 else { lock.unlock(); return }
        let nx = min(max(Double(event.x) / Double(canvas.width), 0), 1)
        let ny = min(max(Double(event.y) / Double(canvas.height), 0), 1)
        let slot = min(max(event.slot, 0), 9)
        switch event.action {
        case .down, .move: holding[slot] = (nx, ny)
        case .up: holding.removeValue(forKey: slot)
        case .key:
            lock.unlock()
            return
        }
        let points = holding.sorted { $0.key < $1.key }.map { TouchPoint(id: $0.key, x: $0.value.x, y: $0.value.y) }
        lock.unlock()
        onTouches?(points)
    }

    // MARK: - 状态

    var status: String {
        lock.lock(); defer { lock.unlock() }
        guard let session else { return "未启动" }
        let canvasText = canvas.map { "\($0.width)×\($0.height) @\($0.fps)" } ?? "未协商"
        let connected = session.isSignalingConnected ? "信令已连" : "信令未连"
        return "\(connected) · 画布 \(canvasText) · 已送 \(framesSent) 帧"
    }
}
