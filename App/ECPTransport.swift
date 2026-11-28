// ECPTransport.swift
// 极简 TCP 客户端：POSIX socket + 独立读线程，iOS / macOS / Linux 通用。
// 不用 Network.framework，方便先在 Mac 上跑通再贴进 CarWithin。

import Foundation

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public final class ECPTCPClient {

    public let host: String
    public let port: UInt16
    public private(set) var isConnected = false

    /// 收到原始字节块（未拆帧，交给上层 StreamDecoder）
    public var onData: ((Data) -> Void)?
    public var onOpen: (() -> Void)?
    public var onClose: ((String) -> Void)?

    private var fd: Int32 = -1
    private var closing = false
    private let writeLock = NSLock()
    private var readThread: Thread?

    public init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    // MARK: 连接（阻塞；LAN 下通常毫秒级，务必在后台线程调用）

    @discardableResult
    public func open() -> Bool {
        if isConnected { return true }

        var hints = addrinfo()
        hints.ai_family = AF_INET
        #if canImport(Darwin)
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        #else
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        hints.ai_protocol = Int32(IPPROTO_TCP)
        #endif

        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &result) == 0, let head = result else {
            return false
        }
        defer { freeaddrinfo(result) }

        let addr = head.pointee
        let sock = socket(addr.ai_family, addr.ai_socktype, addr.ai_protocol)
        guard sock >= 0 else { return false }

        let rc = connect(sock, addr.ai_addr, addr.ai_addrlen)
        guard rc == 0 else {
            close(sock)
            return false
        }

        #if canImport(Darwin)
        var one: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif
        var nodelay: Int32 = 1
        setsockopt(sock, Int32(IPPROTO_TCP), TCP_NODELAY, &nodelay, socklen_t(MemoryLayout<Int32>.size))

        fd = sock
        isConnected = true
        closing = false

        let thread = Thread { [weak self] in self?.readLoop() }
        thread.name = "ecp-tcp-\(port)"
        thread.stackSize = 512 * 1024
        readThread = thread
        thread.start()

        onOpen?()
        return true
    }

    // MARK: 写

    @discardableResult
    public func write(_ data: Data) -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard isConnected, fd >= 0, !data.isEmpty else { return false }

        var ok = true
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                #if canImport(Darwin)
                let n = send(fd, base.advanced(by: offset), raw.count - offset, 0)
                #else
                let n = send(fd, base.advanced(by: offset), raw.count - offset, Int32(MSG_NOSIGNAL))
                #endif
                if n <= 0 {
                    ok = false
                    return
                }
                offset += n
            }
        }
        return ok
    }

    // MARK: 关闭

    public func closeConnection(reason: String = "closed") {
        writeLock.lock()
        guard !closing else { writeLock.unlock(); return }
        closing = true
        isConnected = false
        let sock = fd
        fd = -1
        writeLock.unlock()

        if sock >= 0 {
            shutdown(sock, Int32(SHUT_RDWR))
            close(sock)
        }
        onClose?(reason)
    }

    // MARK: 读线程

    private func readLoop() {
        var buffer = [UInt8](repeating: 0, count: 32 * 1024)
        while !closing {
            let sock = fd
            if sock < 0 { return }
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return recv(sock, base, raw.count, 0)
            }
            if n <= 0 {
                if !closing { closeConnection(reason: n == 0 ? "peer closed" : "recv error \(errno)") }
                return
            }
            let chunk = Data(buffer[0 ..< n])
            onData?(chunk)
        }
    }
}
