import Darwin
import XCTest
@testable import Orbit

/// Связь с помощником: разбор запросов, сокет и новости, проекты и задачи по словам из речи.
final class AssistantLinkTests: XCTestCase {
    func testRequestsAndReplies() throws {
        let r = try XCTUnwrap(AssistantLink.request(from: Data(#"{"id":"7","action":"add_task","args":{"project":"parking","title":"Починить кассу","urgent":true}}"#.utf8)))
        XCTAssertEqual(r.action, "add_task")
        XCTAssertEqual(r.string("project"), "parking")
        XCTAssertEqual(r.bool("urgent"), true)
        let p = try XCTUnwrap(AssistantLink.request(from: Data(#"{"id":2,"action":"start","args":{"project":"orbit"},"preview":true}"#.utf8)))
        XCTAssertTrue(p.preview)
        XCTAssertEqual(p.id, "2")
        XCTAssertNil(AssistantLink.request(from: Data("{}".utf8)))
        let line = try XCTUnwrap(try JSONSerialization.jsonObject(with: AssistantLink.line(.card(title: "Т", detail: "Д"), id: "2")) as? [String: Any])
        XCTAssertEqual(line["card"] as? [String: String], ["title": "Т", "detail": "Д"])
    }

    func testOnlyStartAndStopAskFirst() {
        let risky = AssistantBridge.actions.filter(\.risky).map(\.name)
        XCTAssertEqual(risky, ["start", "stop"], "они открывают и закрывают программы; остальное — данные и задачи")
        for a in AssistantBridge.actions { for r in a.required { XCTAssertNotNil(a.params[r], "\(a.name): \(r)") } }
    }

    func testProjectsByWhatIsSaid() {
        let projects = [(name: "Global Parking", folder: "parking-main"), (name: "Orbit", folder: "project-controll-centre"),
                        (name: "mac-assis", folder: "mac-assis"), (name: "Splitroute", folder: "Splitruote")]
        XCTAssertEqual(AssistantBridge.matchProject("parking", in: projects), 0)
        XCTAssertEqual(AssistantBridge.matchProject("parking-main", in: projects), 0)
        XCTAssertEqual(AssistantBridge.matchProject("орбит", in: projects), nil, "кириллицей Orbit не назван — модель пишет имя из списка")
        XCTAssertEqual(AssistantBridge.matchProject("Mac Assis", in: projects), 2)
        XCTAssertEqual(AssistantBridge.matchProject("splitroute", in: projects), 3)
        XCTAssertEqual(AssistantBridge.matchProject("splitruote", in: projects), 3)
        XCTAssertNil(AssistantBridge.matchProject("", in: projects))
    }

    func testTasksByTheirWords() {
        let a = UUID(), b = UUID(), c = UUID()
        let tasks = [(a, "Починить кассу выезда"), (b, "Обновить README"), (c, "Починить отчёт по кассе")]
        XCTAssertEqual(AssistantBridge.matchTasks("кассу выезда", in: tasks), [a])
        XCTAssertEqual(AssistantBridge.matchTasks("починить", in: tasks), [a, c], "двусмысленно — обе")
        XCTAssertEqual(AssistantBridge.matchTasks("readme", in: tasks), [b])
        XCTAssertEqual(AssistantBridge.matchTasks("отчет", in: tasks), [c], "ё и е — одно")
        XCTAssertEqual(AssistantBridge.matchTasks("на", in: tasks), [], "короткие слова не ищутся")
    }

    func testDueDates() {
        let now = ISO8601DateFormatter().date(from: "2026-12-27T10:00:00Z")!
        XCTAssertEqual(AssistantBridge.dueKey("today", now: now)?.count, 10)
        XCTAssertEqual(AssistantBridge.dueKey("2027-01-05", now: now), "2027-01-05")
        XCTAssertNil(AssistantBridge.dueKey("когда-нибудь", now: now))
    }

    func testSocketAnswersAndTellsNews() async throws {
        let folder = (NSTemporaryDirectory() as NSString).appendingPathComponent("al-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let server = AssistantLink.Server(socket: folder + "/o.sock") { r in .text("\(r.action) \(r.string("project") ?? "")") }
        try server.start()
        defer { server.stop() }
        let ask = try LinkClient(folder + "/o.sock")
        defer { ask.close() }
        try ask.send(#"{"id":"1","action":"tasks","args":{"project":"parking"}}"#)
        XCTAssertEqual(try ask.reply()["text"] as? String, "tasks parking")
        let watch = try LinkClient(folder + "/o.sock")
        defer { watch.close() }
        try watch.send(#"{"id":"w","action":"watch"}"#)
        XCTAssertEqual(try watch.reply()["ok"] as? Bool, true)
        XCTAssertEqual(server.broadcast(event: "orbit", text: "Orbit · утренняя сводка — parking 2 ч"), 1)
        XCTAssertEqual(try watch.reply()["text"] as? String, "Orbit · утренняя сводка — parking 2 ч")
    }
}

/// Простой клиент для проверки: строка туда, строка обратно.
private final class LinkClient {
    let fd: Int32
    var buffer = Data()

    init(_ path: String) throws {
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard ok == 0 else { throw AssistantLink.LinkError("connect \(errno)") }
    }

    func send(_ line: String) throws {
        let d = Data((line + "\n").utf8)
        _ = d.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, d.count, 0) }
    }

    func reply() throws -> [String: Any] {
        var chunk = [UInt8](repeating: 0, count: 65536)
        while buffer.firstIndex(of: 0x0A) == nil {
            let n = recv(fd, &chunk, chunk.count, 0)
            guard n > 0 else { throw AssistantLink.LinkError("нет ответа") }
            buffer.append(contentsOf: chunk[0..<n])
        }
        let nl = buffer.firstIndex(of: 0x0A)!
        let line = buffer[buffer.startIndex..<nl]
        buffer.removeSubrange(buffer.startIndex...nl)
        return try JSONSerialization.jsonObject(with: line) as? [String: Any] ?? [:]
    }

    func close() { Darwin.close(fd) }
}
