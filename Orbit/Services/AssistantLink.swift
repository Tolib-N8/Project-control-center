import Darwin
import Foundation

/// Связь с помощником (Assistant Link, протокол 1): описание действий в общей папке и Unix-сокет только для
/// этого пользователя. Помощник читает описание, вызывает действия и подписывается на новости (`watch`).
/// Сообщения — JSON в одну строку. Тот же договор, что у Splitroute и Soundflow; описание протокола — у помощника (ASSISTANT-LINK.md).
enum AssistantLink {
    static let protocolVersion = 1
    static let lineLimit = 256 * 1024

    static var folder: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AssistantLink", isDirectory: true)
    }

    struct Param: Codable, Sendable, Equatable {
        var type: String
        var about: String
        var values: [String]?

        init(_ type: String, _ about: String, values: [String]? = nil) {
            self.type = type
            self.about = about
            self.values = values
        }
    }

    struct Action: Codable, Sendable, Equatable {
        var name: String
        var about: String
        var params: [String: Param]
        var required: [String]
        var risky: Bool

        init(_ name: String, _ about: String, params: [String: Param] = [:], required: [String] = [], risky: Bool = false) {
            self.name = name
            self.about = about
            self.params = params
            self.required = required
            self.risky = risky
        }
    }

    struct Manifest: Codable, Sendable, Equatable {
        var `protocol` = AssistantLink.protocolVersion
        var id: String
        var name: String
        var tool: String
        var about: String
        var app: String
        var pid: Int32
        var socket: String
        var events: Bool
        var actions: [Action]
    }

    /// Описание — атомарно, права 600, папка 700: читать их должен только этот пользователь.
    static func write(_ manifest: Manifest, to folder: URL = folder) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = folder.appendingPathComponent(manifest.id + ".json")
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try enc.encode(manifest).write(to: url, options: .atomic)
        chmod(url.path, 0o600)
    }

    /// Сокет рядом с описанием, если путь влезает в sockaddr_un, иначе — во временную папку пользователя.
    static func socketPath(for id: String, in folder: URL = folder) -> String {
        let near = folder.appendingPathComponent(id + ".sock").path
        if near.utf8.count < 100 { return near }
        return (NSTemporaryDirectory() as NSString).appendingPathComponent("al-" + id + ".sock")
    }

    enum Value: Sendable, Equatable {
        case string(String)
        case number(Double)
        case bool(Bool)
    }

    struct Request: Sendable, Equatable {
        var id = ""
        var action: String
        var args: [String: Value] = [:]
        var preview = false

        func string(_ key: String) -> String? {
            switch args[key] {
            case .string(let s)?:
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : t
            case .number(let n)?: return n == n.rounded() ? String(Int(n)) : String(n)
            case .bool(let b)?: return b ? "true" : "false"
            case nil: return nil
            }
        }

        /// Число и из строки: модели пишут и 30, и "30", и "-20".
        func number(_ key: String) -> Double? {
            switch args[key] {
            case .number(let n)?: return n
            case .string(let s)?: return Double(s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "%", with: "").replacingOccurrences(of: ",", with: "."))
            default: return nil
            }
        }

        func bool(_ key: String) -> Bool? {
            switch args[key] {
            case .bool(let b)?: return b
            case .string(let s)?: return ["true", "yes", "да", "1"].contains(s.lowercased()) ? true : ["false", "no", "нет", "0"].contains(s.lowercased()) ? false : nil
            case .number(let n)?: return n != 0
            case nil: return nil
            }
        }
    }

    enum Reply: Sendable, Equatable {
        case text(String)
        case card(title: String, detail: String)
        case failure(String)
    }

    /// Разбор строки запроса; nil — это не запрос.
    static func request(from line: Data) -> Request? {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let action = object["action"] as? String else { return nil }
        var args: [String: Value] = [:]
        for (key, raw) in object["args"] as? [String: Any] ?? [:] {
            if let n = raw as? NSNumber {
                args[key] = CFGetTypeID(n) == CFBooleanGetTypeID() ? .bool(n.boolValue) : .number(n.doubleValue)
            } else if let s = raw as? String {
                args[key] = .string(s)
            }
        }
        let id = (object["id"] as? String) ?? (object["id"] as? NSNumber).map { $0.stringValue } ?? ""
        return Request(id: id, action: action, args: args, preview: object["preview"] as? Bool ?? false)
    }

    /// Ответ одной строкой с `\n`.
    static func line(_ reply: Reply, id: String) -> Data {
        var object: [String: Any] = ["id": id]
        switch reply {
        case .text(let t): object["ok"] = true; object["text"] = t
        case .card(let title, let detail): object["ok"] = true; object["card"] = ["title": title, "detail": detail]
        case .failure(let e): object["ok"] = false; object["error"] = e
        }
        return encode(object)
    }

    static func eventLine(_ event: String, text: String) -> Data { encode(["event": event, "text": text]) }

    private static func encode(_ object: [String: Any]) -> Data {
        var data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        data.append(0x0A)
        return data
    }

    // MARK: - Сервер

    /// Принимает соединения только от этого пользователя, отвечает через `handler`, рассылает новости подписавшимся.
    final class Server: @unchecked Sendable {
        typealias Handler = @Sendable (Request) async -> Reply

        private final class Client {
            let fd: Int32
            let source: DispatchSourceRead
            var buffer = Data()
            var watching = false
            init(fd: Int32, source: DispatchSourceRead) {
                self.fd = fd
                self.source = source
            }
        }

        let path: String
        private let handler: Handler
        private let queue = DispatchQueue(label: "Orbit.assistant-link")
        private var listener: Int32 = -1
        private var accepting: DispatchSourceRead?
        private var clients: [Int32: Client] = [:]

        init(socket path: String, handler: @escaping Handler) {
            self.path = path
            self.handler = handler
        }

        var watchers: Int { queue.sync { clients.values.filter(\.watching).count } }

        func start() throws {
            try queue.sync {
                guard listener < 0 else { return }
                // При первом запуске папки ещё нет: без неё bind не получится.
                try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true,
                                                         attributes: [.posixPermissions: 0o700])
                unlink(path)
                let fd = socket(AF_UNIX, SOCK_STREAM, 0)
                guard fd >= 0 else { throw LinkError("socket: \(errno)") }
                var addr = sockaddr_un()
                addr.sun_family = sa_family_t(AF_UNIX)
                let bytes = Array(path.utf8)
                guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); throw LinkError("путь сокета длинный") }
                withUnsafeMutableBytes(of: &addr.sun_path) { raw in
                    raw.copyBytes(from: bytes)
                    raw[bytes.count] = 0
                }
                let bound = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
                }
                guard bound == 0, listen(fd, 8) == 0 else { close(fd); throw LinkError("bind: \(errno)") }
                chmod(path, 0o600)
                listener = fd
                let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
                source.setEventHandler { [weak self] in self?.accept() }
                source.resume()
                accepting = source
            }
        }

        func stop() {
            queue.sync {
                accepting?.cancel()
                accepting = nil
                if listener >= 0 { close(listener) }
                listener = -1
                for fd in Array(clients.keys) { drop(fd) }
                unlink(path)
            }
        }

        /// Новость всем подписанным; возвращает, сколько их было.
        @discardableResult
        func broadcast(event: String, text: String) -> Int {
            let line = AssistantLink.eventLine(event, text: text)
            return queue.sync {
                let watching = clients.values.filter(\.watching)
                for c in watching { write(line, to: c.fd) }
                return watching.count
            }
        }

        private func accept() {
            let fd = Darwin.accept(listener, nil, nil)
            guard fd >= 0 else { return }
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { close(fd); return }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            clients[fd] = Client(fd: fd, source: source)
            source.setEventHandler { [weak self] in self?.read(fd) }
            source.resume()
        }

        private func read(_ fd: Int32) {
            guard let c = clients[fd] else { return }
            var chunk = [UInt8](repeating: 0, count: 65536)
            let n = recv(fd, &chunk, chunk.count, 0)
            guard n > 0 else { drop(fd); return }
            c.buffer.append(contentsOf: chunk[0..<n])
            while let nl = c.buffer.firstIndex(of: 0x0A) {
                let line = Data(c.buffer[c.buffer.startIndex..<nl])
                c.buffer.removeSubrange(c.buffer.startIndex...nl)
                handle(line, from: c)
            }
            if c.buffer.count > AssistantLink.lineLimit { drop(fd) }
        }

        private func handle(_ line: Data, from c: Client) {
            guard let request = AssistantLink.request(from: line) else {
                write(AssistantLink.line(.failure("это не запрос"), id: ""), to: c.fd)
                return
            }
            if request.action == "watch" {
                c.watching = true
                write(AssistantLink.line(.text(""), id: request.id), to: c.fd)
                return
            }
            let fd = c.fd
            let handler = self.handler
            Task {
                let reply = await handler(request)
                self.queue.async {
                    guard self.clients[fd] != nil else { return }
                    self.write(AssistantLink.line(reply, id: request.id), to: fd)
                }
            }
        }

        private func write(_ data: Data, to fd: Int32) {
            var sent = 0
            data.withUnsafeBytes { raw in
                while sent < data.count {
                    let n = send(fd, raw.baseAddress! + sent, data.count - sent, 0)
                    if n <= 0 { break }
                    sent += n
                }
            }
            if sent < data.count { drop(fd) }
        }

        private func drop(_ fd: Int32) {
            guard let c = clients.removeValue(forKey: fd) else { return }
            c.source.cancel()
            close(fd)
        }
    }

    struct LinkError: LocalizedError {
        var message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}
