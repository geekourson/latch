//
//  OpenVPNManagementClient.swift
//  Latch
//
//  Le socket de pilotage d'un tunnel (§16) : une connexion Unix, des lignes
//  dans les deux sens. Le sens des lignes est dans `OpenVPNManagement`.
//

import Foundation

final class OpenVPNManagementClient {

    enum ClientError: LocalizedError {
        case pathTooLong
        case connect(errno: Int32)

        var errorDescription: String? {
            switch self {
            case .pathTooLong:
                return "Chemin du socket de pilotage trop long."
            case .connect(let code):
                return "Socket de pilotage injoignable : \(String(cString: strerror(code)))."
            }
        }
    }

    let path: String
    /// Chaque ligne reçue, sur le fil principal.
    var onLine: ((String) -> Void)?
    /// Le socket s'est fermé : openvpn s'est arrêté.
    var onClose: (() -> Void)?

    private var descriptor: Int32 = -1
    private var source: DispatchSourceRead?
    private var buffer = Data()
    private let queue = DispatchQueue(label: "app.latch.Latch.vpn-management")

    init(path: String) {
        self.path = path
    }

    deinit { close() }

    func connect() throws {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ClientError.connect(errno: errno) }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else {
            Darwin.close(fd)
            throw ClientError.pathTooLong
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard status == 0 else {
            let code = errno
            Darwin.close(fd)
            throw ClientError.connect(errno: code)
        }
        // Un openvpn qui disparaît ne doit pas tuer Latch d'un SIGPIPE.
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))

        descriptor = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.read() }
        self.source = source
        source.resume()
    }

    /// Envoie une commande. Une commande qui contient un retour à la ligne
    /// en deviendrait deux : elle est refusée en amont, par
    /// `OpenVPNManagement.quote`.
    func send(_ command: String) {
        guard descriptor >= 0, !command.contains("\n") else { return }
        let data = Array((command + "\n").utf8)
        var offset = 0
        while offset < data.count {
            let written = data[offset...].withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
            if written <= 0 { break }
            offset += written
        }
    }

    func close() {
        source?.cancel()
        source = nil
        if descriptor >= 0 {
            Darwin.close(descriptor)
            descriptor = -1
        }
    }

    private func read() {
        var chunk = [UInt8](repeating: 0, count: 4096)
        let count = Darwin.read(descriptor, &chunk, chunk.count)
        guard count > 0 else {
            close()
            DispatchQueue.main.async { [weak self] in self?.onClose?() }
            return
        }
        buffer.append(contentsOf: chunk[0..<count])
        var lines: [String] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            var text = String(decoding: line, as: UTF8.self)
            if text.hasSuffix("\r") { text.removeLast() }
            lines.append(text)
        }
        guard !lines.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            lines.forEach { self?.onLine?($0) }
        }
    }
}
