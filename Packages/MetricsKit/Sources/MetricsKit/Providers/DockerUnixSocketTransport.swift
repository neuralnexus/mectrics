import Darwin
import Foundation

public struct DockerAPIRequest: Equatable, Sendable {
    public let path: String
    public let timeout: TimeInterval
    public let maximumResponseBytes: Int

    public init(
        path: String,
        timeout: TimeInterval,
        maximumResponseBytes: Int
    ) {
        self.path = path
        self.timeout = timeout
        self.maximumResponseBytes = maximumResponseBytes
    }
}

public struct DockerAPIResponse: Equatable, Sendable {
    public let statusCode: Int
    public let body: Data

    public init(statusCode: Int, body: Data) {
        self.statusCode = statusCode
        self.body = body
    }
}

public enum DockerTransportError: Error, Equatable, Sendable {
    case socketNotFound
    case socketInaccessible
    case connectionFailed
    case timedOut
    case responseTooLarge
    case malformedResponse
    case invalidRequest
    case httpStatus(Int)
}

/// Injectable transport boundary used by deterministic adapter tests. Production uses
/// `DockerUnixSocketTransport`; no implementation is allowed to silently fall back to TCP.
public protocol DockerAPITransport: Sendable {
    func execute(_ request: DockerAPIRequest) throws -> DockerAPIResponse
}

/// Minimal bounded HTTP/1.1 client for a local Unix-domain socket. It intentionally does
/// not use `URLSession`, environment proxies, TLS, credentials, or any IP socket family.
public final class DockerUnixSocketTransport: DockerAPITransport, Sendable {
    public let socketPath: String

    private static let maximumHeaderBytes = 32 * 1_024

    public init(socketPath: String) {
        self.socketPath = socketPath
    }

    public func execute(_ request: DockerAPIRequest) throws -> DockerAPIResponse {
        guard request.path.first == "/",
              request.path.utf8.count <= 4_096,
              request.path.unicodeScalars.allSatisfy({
                  (0x21...0x7E).contains($0.value)
              }),
              request.timeout.isFinite,
              request.timeout > 0,
              request.maximumResponseBytes > 0,
              request.maximumResponseBytes
                <= 2 * 1_024 * 1_024
        else {
            throw DockerTransportError.invalidRequest
        }

        let deadline = ProcessInfo.processInfo.systemUptime + request.timeout
        let descriptor = try openSocket(deadline: deadline)
        defer { Darwin.close(descriptor) }
        let wireRequest = Data(
            "GET \(request.path) HTTP/1.1\r\nHost: docker\r\nAccept: application/json\r\nConnection: close\r\n\r\n".utf8
        )
        try writeAll(wireRequest, to: descriptor, deadline: deadline)
        let bytes = try readAll(
            from: descriptor,
            deadline: deadline,
            maximumBytes: request.maximumResponseBytes
                + Self.maximumHeaderBytes
        )
        return try Self.parseResponse(
            bytes,
            maximumBodyBytes: request.maximumResponseBytes,
            deadline: deadline
        )
    }

    private func openSocket(deadline: TimeInterval) throws -> Int32 {
        let pathBytes = Array(socketPath.utf8)
        var address = sockaddr_un()
        let pathCapacity = MemoryLayout.size(ofValue: address.sun_path)
        guard !pathBytes.isEmpty,
              !pathBytes.contains(0),
              pathBytes.count < pathCapacity else {
            throw DockerTransportError.invalidRequest
        }

        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: pathCapacity) {
                for (index, byte) in pathBytes.enumerated() {
                    $0[index] = CChar(bitPattern: byte)
                }
                $0[pathBytes.count] = 0
            }
        }

        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw DockerTransportError.connectionFailed
        }
        do {
            var noSignal: Int32 = 1
            guard setsockopt(
                descriptor,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                &noSignal,
                socklen_t(MemoryLayout<Int32>.size)
            ) == 0 else {
                throw DockerTransportError.connectionFailed
            }
            let flags = fcntl(descriptor, F_GETFL, 0)
            guard flags >= 0,
                  fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0
            else {
                throw DockerTransportError.connectionFailed
            }

            let result = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(
                        descriptor,
                        $0,
                        socklen_t(MemoryLayout<sockaddr_un>.size)
                    )
                }
            }
            if result != 0 {
                switch errno {
                case EINPROGRESS:
                    try wait(
                        for: descriptor,
                        events: Int16(POLLOUT),
                        deadline: deadline
                    )
                    var socketError: Int32 = 0
                    var length = socklen_t(MemoryLayout<Int32>.size)
                    guard getsockopt(
                        descriptor,
                        SOL_SOCKET,
                        SO_ERROR,
                        &socketError,
                        &length
                    ) == 0 else {
                        throw DockerTransportError.connectionFailed
                    }
                    try Self.throwForConnectionError(socketError)
                default:
                    try Self.throwForConnectionError(errno)
                }
            }
            return descriptor
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    private static func throwForConnectionError(_ code: Int32) throws {
        switch code {
        case 0:
            return
        case EACCES, EPERM:
            throw DockerTransportError.socketInaccessible
        case ENOENT, ECONNREFUSED, ENOTCONN:
            throw DockerTransportError.socketNotFound
        case ETIMEDOUT:
            throw DockerTransportError.timedOut
        default:
            throw DockerTransportError.connectionFailed
        }
    }

    private func writeAll(
        _ data: Data,
        to descriptor: Int32,
        deadline: TimeInterval
    ) throws {
        try data.withUnsafeBytes { bytes in
            guard let baseAddress = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                try wait(
                    for: descriptor,
                    events: Int16(POLLOUT),
                    deadline: deadline
                )
                let written = Darwin.send(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    bytes.count - offset,
                    0
                )
                if written > 0 {
                    offset += written
                } else if written < 0, errno == EAGAIN || errno == EINTR {
                    continue
                } else {
                    throw DockerTransportError.connectionFailed
                }
            }
        }
    }

    private func readAll(
        from descriptor: Int32,
        deadline: TimeInterval,
        maximumBytes: Int
    ) throws -> Data {
        var result = Data()
        result.reserveCapacity(min(maximumBytes, 64 * 1_024))
        var buffer = [UInt8](repeating: 0, count: 16 * 1_024)
        while true {
            try wait(
                for: descriptor,
                events: Int16(POLLIN),
                deadline: deadline
            )
            let count = Darwin.recv(descriptor, &buffer, buffer.count, 0)
            if count > 0 {
                guard result.count <= maximumBytes - count else {
                    throw DockerTransportError.responseTooLarge
                }
                result.append(buffer, count: count)
            } else if count == 0 {
                return result
            } else if errno == EAGAIN || errno == EINTR {
                continue
            } else {
                throw DockerTransportError.connectionFailed
            }
        }
    }

    private func wait(
        for descriptor: Int32,
        events: Int16,
        deadline: TimeInterval
    ) throws {
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw DockerTransportError.timedOut }
            var item = pollfd(fd: descriptor, events: events, revents: 0)
            let milliseconds = Int32(
                min(max(ceil(remaining * 1_000), 1), Double(Int32.max))
            )
            let result = Darwin.poll(&item, 1, milliseconds)
            if result > 0 {
                if item.revents & Int16(POLLNVAL) != 0
                    || item.revents & Int16(POLLERR) != 0 {
                    throw DockerTransportError.connectionFailed
                }
                return
            }
            if result == 0 { throw DockerTransportError.timedOut }
            if errno != EINTR { throw DockerTransportError.connectionFailed }
        }
    }

    static func parseResponse(
        _ data: Data,
        maximumBodyBytes: Int,
        deadline: TimeInterval = .greatestFiniteMagnitude,
        maximumChunkCount: Int = 8_192
    ) throws -> DockerAPIResponse {
        try checkParserDeadline(deadline)
        let separator = Data("\r\n\r\n".utf8)
        guard let boundary = data.range(of: separator),
              boundary.lowerBound <= maximumHeaderBytes,
              let header = String(
                  data: data[..<boundary.lowerBound],
                  encoding: .utf8
              )
        else {
            throw DockerTransportError.malformedResponse
        }
        let lines = header.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            throw DockerTransportError.malformedResponse
        }
        let statusParts = statusLine.split(separator: " ", maxSplits: 2)
        guard statusParts.count >= 2,
              statusParts[0].hasPrefix("HTTP/1."),
              let statusCode = Int(statusParts[1])
        else {
            throw DockerTransportError.malformedResponse
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            try checkParserDeadline(deadline)
            guard let colon = line.firstIndex(of: ":") else {
                throw DockerTransportError.malformedResponse
            }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
                .lowercased()
            let value = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }

        let encodedBody = Data(data[boundary.upperBound...])
        let body: Data
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            body = try decodeChunkedBody(
                encodedBody,
                maximumBytes: maximumBodyBytes,
                deadline: deadline,
                maximumChunkCount: maximumChunkCount
            )
        } else if let rawLength = headers["content-length"] {
            guard let length = Int(rawLength), length >= 0,
                  length <= maximumBodyBytes,
                  encodedBody.count >= length else {
                throw (Int(rawLength) ?? 0) > maximumBodyBytes
                    ? DockerTransportError.responseTooLarge
                    : DockerTransportError.malformedResponse
            }
            body = Data(encodedBody.prefix(length))
        } else {
            guard encodedBody.count <= maximumBodyBytes else {
                throw DockerTransportError.responseTooLarge
            }
            body = encodedBody
        }
        return DockerAPIResponse(statusCode: statusCode, body: body)
    }

    private static func decodeChunkedBody(
        _ data: Data,
        maximumBytes: Int,
        deadline: TimeInterval,
        maximumChunkCount: Int
    ) throws -> Data {
        let lineBreak = Data("\r\n".utf8)
        var offset = data.startIndex
        var decoded = Data()
        var chunkCount = 0
        while true {
            try checkParserDeadline(deadline)
            guard let lineRange = data.range(
                of: lineBreak,
                in: offset..<data.endIndex
            ), let line = String(
                data: data[offset..<lineRange.lowerBound],
                encoding: .utf8
            ) else {
                throw DockerTransportError.malformedResponse
            }
            guard let rawSize = line.split(
                separator: ";",
                maxSplits: 1,
                omittingEmptySubsequences: false
            ).first else {
                throw DockerTransportError.malformedResponse
            }
            let sizeText = rawSize.trimmingCharacters(in: .whitespaces)
            guard !sizeText.isEmpty else {
                throw DockerTransportError.malformedResponse
            }
            guard let size = Int(sizeText, radix: 16), size >= 0 else {
                throw DockerTransportError.malformedResponse
            }
            offset = lineRange.upperBound
            if size == 0 { return decoded }
            chunkCount += 1
            guard chunkCount <= maximumChunkCount else {
                throw DockerTransportError.responseTooLarge
            }
            guard size <= maximumBytes - decoded.count,
                  offset <= data.endIndex - size else {
                throw size > maximumBytes - decoded.count
                    ? DockerTransportError.responseTooLarge
                    : DockerTransportError.malformedResponse
            }
            let end = offset + size
            decoded.append(data[offset..<end])
            guard end <= data.endIndex - lineBreak.count,
                  data[end..<(end + lineBreak.count)] == lineBreak else {
                throw DockerTransportError.malformedResponse
            }
            offset = end + lineBreak.count
        }
    }

    private static func checkParserDeadline(_ deadline: TimeInterval) throws {
        guard ProcessInfo.processInfo.systemUptime < deadline else {
            throw DockerTransportError.timedOut
        }
    }
}
