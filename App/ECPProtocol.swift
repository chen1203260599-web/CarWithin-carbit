// ECPProtocol.swift
// Carbit / 驾驶伴侣 ECP (PXC) 线协议编解码。
// 依据「桥接-驾驶伴侣版」APK 的 EcpCodec / EcpCmd / EcpReq / EcpH264 / EcpAudio / EcpTouchMapper 逐字节还原。
// 纯 Foundation，可在 iOS / macOS / Linux 编译。

import Foundation

// MARK: - 小端读写

@inline(__always) func le16(_ v: UInt16) -> Data {
    Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)])
}

@inline(__always) func le32(_ v: UInt32) -> Data {
    Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)])
}

extension Data {
    @inline(__always) func u8(at i: Int) -> UInt8 { self[index(startIndex, offsetBy: i)] }

    @inline(__always) func u16le(at i: Int) -> UInt16 {
        UInt16(u8(at: i)) | (UInt16(u8(at: i + 1)) << 8)
    }

    @inline(__always) func u32le(at i: Int) -> UInt32 {
        UInt32(u8(at: i)) | (UInt32(u8(at: i + 1)) << 8) | (UInt32(u8(at: i + 2)) << 16) | (UInt32(u8(at: i + 3)) << 24)
    }
}

// MARK: - 命令字

public enum ECPCmd {
    public static let hello: UInt32 = 0x0001_0000            // 65536  CONN_HELLO
    public static let helloAck: UInt32 = 0x0001_0001         // 65537  CONN_HELLO_ACK
    public static let altHello: UInt32 = 0x0002_0000         // 131072 C2P_ALT_HELLO
    public static let clientInfo: UInt32 = 0x0001_0010       // 65552
    public static let status20: UInt32 = 0x0001_0020         // 65568
    public static let touchEvent: UInt32 = 0x0001_0080       // 65584
    public static let status40: UInt32 = 0x0001_0040         // 65600
    public static let status200: UInt32 = 0x0001_0200        // 66048
    public static let status3E0: UInt32 = 0x0001_03E0        // 66528
    public static let status400: UInt32 = 0x0001_0400        // 66560
    public static let timeCmd: UInt32 = 0x0001_0450          // 66640
    public static let status470: UInt32 = 0x0001_0470        // 66672
    public static let status610: UInt32 = 0x0001_0610        // 67088
    public static let ftpSpeed: UInt32 = 0x0001_0690         // 67216
    public static let controlOpen: UInt32 = 0x0003_0000      // 196608 C2P_CONTROL_OPEN
    public static let p2cKeepalive: UInt32 = 0x0003_0010     // 196624
    public static let p2cStatus: UInt32 = 0x0003_0020        // 196640
    public static let videoStart: UInt32 = 0x0003_0030       // 196656
    public static let videoStop: UInt32 = 0x0003_0040        // 196672
    public static let switchToSystemMainPage: UInt32 = 0x0002_0170 // 131440
    public static let mirrorControl: UInt32 = 0x0002_0590    // 132496 MIRROR_CONTROL
    public static let heartbeat: UInt32 = 0x7000_0000        // 1879048192
    public static let unsupport: UInt32 = 0x8000_0020        // -2147483632
    public static let cmdErr: UInt32 = 0x8000_0040           // -2147483616

    /// 这一帧是不是「请求」（最低位为 0）
    public static func isRequest(_ cmd: UInt32) -> Bool { (cmd & 1) == 0 }
    public static func isError(_ cmd: UInt32) -> Bool { cmd == unsupport || cmd == cmdErr }
    public static func isResponse(_ cmd: UInt32) -> Bool { (cmd & 1) == 1 || isError(cmd) }

    /// 不需要应答的请求（EcpCmd.noReply）
    public static func noReply(_ cmd: UInt32) -> Bool {
        cmd == 0x0004_0010      // 262160
            || cmd == p2cStatus
            || cmd == videoStart
            || cmd == videoStop
            || cmd == 0x0001_02B0   // 66224
            || (cmd & 0xF000_0000) == 0x6000_0000
    }

    /// 已知请求，未知的会被回 unsupport
    public static func isKnownRequest(_ cmd: UInt32) -> Bool {
        switch cmd {
        case hello, clientInfo, status20, touchEvent, status40, status200, status3E0,
             status400, timeCmd, status470, status610, ftpSpeed, altHello, controlOpen, heartbeat:
            return true
        default:
            return false
        }
    }
}

// MARK: - ECPFrame（16 字节头）

public struct ECPFrame: Equatable {
    public var cmd: UInt32
    public var ext: [UInt8]
    public var payload: Data

    public init(_ cmd: UInt32, ext: [UInt8] = [0, 0, 0, 0], payload: Data = Data()) {
        self.cmd = cmd
        self.ext = ext
        self.payload = payload
    }

    public init(_ cmd: UInt32, json: String) {
        self.init(cmd, ext: [0, 0, 0, 0], payload: Data(json.utf8))
    }

    public func reply(payload: Data = Data()) -> ECPFrame {
        ECPFrame(cmd + 1, ext: ext, payload: payload)
    }

    public var hex: String {
        payload.prefix(24).map { String(format: "%02x", $0) }.joined()
    }

    public var cmdHex: String { String(format: "0x%08x", cmd) }
}

public enum ECPCodec {
    public static let headerSize = 16
    public static let maxFrameBytes = 16 * 1024 * 1024

    public static func encode(_ frame: ECPFrame) -> Data {
        let len = UInt32(headerSize + frame.payload.count)
        var data = Data(capacity: Int(len))
        data.append(le32(frame.cmd))
        data.append(le32(len))
        data.append(le32(len ^ frame.cmd))
        var ext = frame.ext
        while ext.count < 4 { ext.append(0) }
        data.append(contentsOf: ext.prefix(4))
        data.append(frame.payload)
        return data
    }

    public static func decode(_ data: Data) -> ECPFrame? {
        guard data.count >= headerSize else { return nil }
        let cmd = data.u32le(at: 0)
        let len = data.u32le(at: 4)
        let check = data.u32le(at: 8)
        guard Int(len) == data.count, len >= UInt32(headerSize), (len ^ cmd) == check else { return nil }
        let ext = Array(data[data.startIndex.advanced(by: 12) ..< data.startIndex.advanced(by: 16)])
        let body = Data(data[data.startIndex.advanced(by: 16)...])
        return ECPFrame(cmd, ext: ext, payload: body)
    }

    /// 流式拆帧：TCP 粘包/半包都能还原
    public final class StreamDecoder {
        private var pending = Data()

        public init() {}

        public func offer(_ data: Data) -> [ECPFrame] {
            pending.append(data)
            var frames: [ECPFrame] = []
            while pending.count >= headerSize {
                let len = Int(pending.u32le(at: 4))
                guard len >= headerSize, len <= maxFrameBytes else {
                    pending.removeAll(keepingCapacity: true)   // 坏帧，整段丢弃等重连
                    return frames
                }
                guard pending.count >= len else { break }
                let chunk = Data(pending.prefix(len))
                pending.removeFirst(len)
                if let frame = ECPCodec.decode(chunk) { frames.append(frame) }
            }
            return frames
        }

        public func reset() { pending.removeAll(keepingCapacity: true) }
    }
}

// MARK: - ECPReq（8 字节头，控制通道 / 视频拉帧）

public struct ECPReq: Equatable {
    public static let headerSize = 8
    public static let maxBody = 1024 * 1024

    public enum Kind: UInt16 {
        case captureConfig = 16
        case touch = 32
        case query48 = 48
        case query64 = 64
        case supportFunction = 96
        case videoStart = 112
        case videoPull = 114
    }

    public static let replyUnsupported: UInt16 = 32514   // 0x7F02

    public var type: UInt16
    public var body: Data

    public init(type: UInt16, body: Data = Data()) {
        self.type = type
        self.body = body
    }

    public static func encode(type: UInt16, body: Data) -> Data {
        var data = Data(capacity: body.count + 8)
        data.append(le16(type))
        data.append(le16(UInt16(body.count)))
        data.append(le32(0))
        data.append(body)
        return data
    }

    public static func unsupported() -> Data {
        encode(type: replyUnsupported, body: Data())
    }

    public final class StreamDecoder {
        private var pending = Data()

        public init() {}

        public func offer(_ data: Data) -> [ECPReq] {
            pending.append(data)
            var reqs: [ECPReq] = []
            while pending.count >= headerSize {
                let bodyLen = Int(pending.u16le(at: 2))
                guard bodyLen <= maxBody else {
                    pending.removeAll(keepingCapacity: true)
                    return reqs
                }
                guard pending.count >= headerSize + bodyLen else { break }
                let type = pending.u16le(at: 0)
                let body = Data(pending[pending.startIndex.advanced(by: 8) ..< pending.startIndex.advanced(by: 8 + bodyLen)])
                pending.removeFirst(headerSize + bodyLen)
                reqs.append(ECPReq(type: type, body: body))
            }
            return reqs
        }

        public func reset() { pending.removeAll(keepingCapacity: true) }
    }

    /// 车机画布协商：w/h 都按 16 对齐，fps 在 offset 4，orientation 在 offset 8
    public var captureSize: (width: Int, height: Int, fps: Int, orientation: Int)? {
        guard type == Kind.captureConfig.rawValue, body.count >= 27 else { return nil }
        let w = Int(body.u16le(at: 0) & 0xFFF0)
        let h = Int(body.u16le(at: 2) & 0xFFF0)
        let fps = Int(Int32(bitPattern: body.u32le(at: 4)))
        let orientationU32 = Int(body.u32le(at: 8))
        guard w > 0, h > 0, fps >= 0 else { return nil }
        let orientation = [1, 2, 4].contains(orientationU32) ? orientationU32 : 1
        return (w, h, fps, orientation)
    }

    /// body[26] 的附加 orientation（EcpReq.captureOrientation）
    public var captureOrientationByte: Int? {
        guard type == Kind.captureConfig.rawValue, body.count >= 27 else { return nil }
        return Int(body.u8(at: 26))
    }

    /// 按 EcpReq.buildControlReply 生成应答；返回 nil 表示不应答（触摸/拉帧）
    public func controlReply() -> (type: UInt16, body: Data)? {
        switch type {
        case Kind.captureConfig.rawValue:
            guard let size = captureSize else { return (ECPReq.replyUnsupported, Data()) }
            var body = Data()
            body.append(le32(UInt32(size.orientation)))
            body.append(le16(UInt16(size.width)))
            body.append(le16(UInt16(size.height)))
            return (17, body)
        case Kind.touch.rawValue:
            return nil
        case Kind.query48.rawValue:
            var body = Data()
            body.append(le32(5002))
            body.append(le32(1))
            return (49, body)
        case Kind.query64.rawValue:
            return (65, Data())
        case Kind.supportFunction.rawValue:
            return (97, Data("{\"supportFunction\":0}".utf8))
        case Kind.videoStart.rawValue:
            return (113, Data())
        default:
            return (ECPReq.replyUnsupported, Data())
        }
    }
}

// MARK: - 触摸

public struct ECPTouchEvent: Equatable {
    public enum Action: Int {
        case up = 1, down = 2, move = 3, key = 4
    }

    public var action: Action
    public var x: Int          // 车机画布像素坐标
    public var y: Int
    public var slot: Int       // 0/1，单点恒为 0

    /// body: u16 action | u16 x | u16 y | u16 slot（共 ≥10 字节）
    public init?(body: Data) {
        guard body.count >= 10 else { return nil }
        guard let action = Action(rawValue: Int(body.u16le(at: 0))) else { return nil }
        self.action = action
        self.x = Int(body.u16le(at: 2))
        self.y = Int(body.u16le(at: 4))
        self.slot = Int(body.u16le(at: 6))
    }
}

// MARK: - 视频 / 音频封包

public enum ECPVideo {
    public static let maxAccessUnit = 4 * 1024 * 1024

    /// 10920 出去的视频包：u32 LE 长度 + Annex-B access unit
    public static func packetize(annexB: Data) -> Data? {
        guard !annexB.isEmpty, annexB.count <= maxAccessUnit else { return nil }
        var data = Data(capacity: annexB.count + 4)
        data.append(le32(UInt32(annexB.count)))
        data.append(annexB)
        return data
    }

    public static func isAnnexB(_ data: Data) -> Bool {
        guard data.count >= 4, data.u8(at: 0) == 0, data.u8(at: 1) == 0 else { return false }
        if data.u8(at: 2) == 1 { return true }
        return data.u8(at: 2) == 0 && data.u8(at: 3) == 1
    }

    /// AVCC（4 字节 NAL 长度前缀）转 Annex-B
    public static func annexBFromAVCC(_ data: Data, nalLengthSize: Int = 4) -> Data? {
        guard nalLengthSize >= 1, nalLengthSize <= 4 else { return nil }
        var out = Data(capacity: data.count + 16)
        var offset = 0
        let bytes = [UInt8](data)
        while offset + nalLengthSize <= bytes.count {
            var nalLen = 0
            for i in 0..<nalLengthSize { nalLen = (nalLen << 8) | Int(bytes[offset + i]) }
            let start = offset + nalLengthSize
            guard nalLen > 0, start + nalLen <= bytes.count else { return nil }
            out.append(contentsOf: [0, 0, 0, 1])
            out.append(contentsOf: bytes[start ..< start + nalLen])
            offset = start + nalLen
        }
        return out
    }
}

public enum ECPAudio {
    public static let maxPayload = 256 * 1024
    public static let streamMedia: UInt8 = 0
    public static let streamTTS: UInt8 = 1
    public static let streamVR: UInt8 = 2

    /// 10923 出去的音频包：u32 LE (长度+1) + u8 streamId + AAC
    public static func packetize(aac: Data, streamId: UInt8 = 0) -> Data? {
        guard !aac.isEmpty, aac.count <= maxPayload else { return nil }
        var data = Data(capacity: aac.count + 5)
        data.append(le32(UInt32(aac.count + 1)))
        data.append(streamId)
        data.append(aac)
        return data
    }
}
