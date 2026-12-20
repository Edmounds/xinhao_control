import Foundation
import Darwin

// MARK: - Port Discovery & Transport Protocol

public struct SerialPortDescriptor: Identifiable, Hashable, Sendable {
    public let id: String
    public let path: String
    public let displayName: String
    public let isUSBModem: Bool

    public init(id: String, path: String, displayName: String, isUSBModem: Bool) {
        self.id = id
        self.path = path
        self.displayName = displayName
        self.isUSBModem = isUSBModem
    }
}

public enum TransportError: LocalizedError, Sendable {
    case openFailed(path: String, errno: Int32, message: String)
    case termiosFailed(errno: Int32, message: String)
    case notConnected
    case readFailed(errno: Int32, message: String)
    case writeFailed(errno: Int32, message: String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let path, let code, let msg):
            return "无法打开串口 \(path) (errno=\(code): \(msg))"
        case .termiosFailed(let code, let msg):
            return "串口参数配置失败 (errno=\(code): \(msg))"
        case .notConnected:
            return "设备未连接"
        case .readFailed(let code, let msg):
            return "串口读取失败 (errno=\(code): \(msg))"
        case .writeFailed(let code, let msg):
            return "串口发送失败 (errno=\(code): \(msg))"
        }
    }
}

public protocol STMTransport: AnyObject, Sendable {
    var portName: String { get }
    func connect() async throws -> AsyncThrowingStream<Data, Error>
    func disconnect() async
    func send(_ data: Data) async throws
}

// MARK: - Serial Port Discovery

public enum SerialPortDiscovery {
    /// Discovers real /dev/cu.* serial ports prioritizing /dev/cu.usbmodem*, then /dev/cu.usbserial*.
    public static func availablePorts() -> [SerialPortDescriptor] {
        let devEntries = (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []
        let cuPorts = devEntries
            .filter { $0.hasPrefix("cu.") }
            .filter { !$0.contains("Bluetooth-Incoming-Port") && !$0.contains("debug-console") }

        let sorted = cuPorts.sorted { lhs, rhs in
            let p1 = priority(for: lhs)
            let p2 = priority(for: rhs)
            if p1 != p2 { return p1 < p2 }
            return lhs < rhs
        }

        return sorted.map { entry -> SerialPortDescriptor in
            let fullPath = "/dev/\(entry)"
            let isModem = entry.hasPrefix("cu.usbmodem")
            let shortName = entry.replacingOccurrences(of: "cu.", with: "")
            return SerialPortDescriptor(
                id: fullPath,
                path: fullPath,
                displayName: shortName,
                isUSBModem: isModem
            )
        }
    }

    private static func priority(for name: String) -> Int {
        if name.hasPrefix("cu.usbmodem") { return 0 }
        if name.hasPrefix("cu.usbserial") { return 1 }
        return 2
    }
}

// MARK: - POSIX USB CDC Serial Transport (macOS)

public final class SerialTransport: STMTransport, @unchecked Sendable {
    public let portName: String

    private let baudRate: speed_t
    private let ioQueue = DispatchQueue(label: "com.pandastm.serial.io", qos: .userInteractive)
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var streamContinuation: AsyncThrowingStream<Data, Error>.Continuation?

    public init(portPath: String, baudRate: speed_t = speed_t(B115200)) {
        self.portName = portPath
        self.baudRate = baudRate
    }

    deinit {
        closeSync()
    }

    public func connect() async throws -> AsyncThrowingStream<Data, Error> {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AsyncThrowingStream<Data, Error>, Error>) in
            ioQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: TransportError.notConnected)
                    return
                }
                do {
                    let stream = try self.openPortSync()
                    continuation.resume(returning: stream)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func disconnect() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            ioQueue.async { [weak self] in
                self?.closeSync()
                continuation.resume()
            }
        }
    }

    public func send(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            ioQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: TransportError.notConnected)
                    return
                }
                do {
                    try self.writeAllSync(data)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - ioQueue internals

    private func openPortSync() throws -> AsyncThrowingStream<Data, Error> {
        closeSync()

        let openedFD = Darwin.open(portName, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard openedFD >= 0 else {
            let code = errno
            throw TransportError.openFailed(path: portName, errno: code, message: String(cString: strerror(code)))
        }

        // Configure raw termios for binary USB CDC framing
        var tio = termios()
        if tcgetattr(openedFD, &tio) != 0 {
            let code = errno
            Darwin.close(openedFD)
            throw TransportError.termiosFailed(errno: code, message: String(cString: strerror(code)))
        }

        cfmakeraw(&tio)
        tio.c_cflag |= tcflag_t(CS8 | CLOCAL | CREAD)
        tio.c_cflag &= ~tcflag_t(CRTSCTS | CSTOPB | PARENB)
        tio.c_cc.16 = 1 // VMIN: nonblocking reads report EAGAIN when the input queue is empty
        tio.c_cc.17 = 0 // VTIME
        cfsetspeed(&tio, baudRate)

        if tcsetattr(openedFD, TCSANOW, &tio) != 0 {
            let code = errno
            Darwin.close(openedFD)
            throw TransportError.termiosFailed(errno: code, message: String(cString: strerror(code)))
        }

        tcflush(openedFD, TCIOFLUSH)

        // Assert DTR & RTS so STM32 USB CDC starts transmitting
        var modemBits: Int32 = 0
        if ioctl(openedFD, TIOCMGET, &modemBits) == 0 {
            modemBits |= (TIOCM_DTR | TIOCM_RTS)
            _ = ioctl(openedFD, TIOCMSET, &modemBits)
        } else {
            _ = ioctl(openedFD, TIOCSDTR)
        }

        self.fd = openedFD

        var capturedContinuation: AsyncThrowingStream<Data, Error>.Continuation?
        let stream = AsyncThrowingStream<Data, Error>(bufferingPolicy: .unbounded) { continuation in
            capturedContinuation = continuation
        }
        self.streamContinuation = capturedContinuation

        let source = DispatchSource.makeReadSource(fileDescriptor: openedFD, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.handleReadableBytes()
        }
        source.setCancelHandler { [weak self] in
            self?.cleanupDescriptor()
        }
        self.readSource = source
        source.resume()

        return stream
    }

    private func handleReadableBytes() {
        guard fd >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 {
                let chunk = Data(buffer[0..<n])
                streamContinuation?.yield(chunk)
            } else if n == 0 {
                // Device disconnected (EOF)
                closeSync()
                break
            } else {
                let code = errno
                if code == EAGAIN || code == EWOULDBLOCK {
                    break
                }
                if code == EINTR { continue }
                streamContinuation?.finish(throwing: TransportError.readFailed(
                    errno: code, message: String(cString: strerror(code))
                ))
                closeSync()
                break
            }
        }
    }

    private func writeAllSync(_ data: Data) throws {
        guard fd >= 0 else {
            throw TransportError.notConnected
        }
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var writtenTotal = 0
            let total = rawBuf.count
            var retries = 0

            while writtenTotal < total {
                let ptr = base.advanced(by: writtenTotal)
                let n = Darwin.write(fd, ptr, total - writtenTotal)
                if n > 0 {
                    writtenTotal += n
                    retries = 0
                } else {
                    let code = errno
                    if (code == EAGAIN || code == EWOULDBLOCK) && retries < 200 {
                        retries += 1
                        usleep(500)
                        continue
                    }
                    throw TransportError.writeFailed(errno: code, message: String(cString: strerror(code)))
                }
            }
        }
    }

    private func closeSync() {
        if let source = readSource {
            readSource = nil
            source.cancel()
        } else {
            cleanupDescriptor()
        }
    }

    private func cleanupDescriptor() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
        streamContinuation?.finish()
        streamContinuation = nil
    }
}
