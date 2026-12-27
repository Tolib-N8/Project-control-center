import AppKit
import OSLog

/// Orbit для помощника (Assistant Link): день, сигналы, задачи и проекты — тем же, что видно в окне, и
/// «Начать разработку» / «Стоп» — через карточку помощника (они открывают и закрывают программы).
/// Уведомления Orbit (сигналы, утренняя сводка, план недели) идут помощнику, пока он подписан.
@MainActor
final class AssistantBridge {
    static let shared = AssistantBridge()
    static let tool = "orbit"
    private static let log = Logger(subsystem: "Orbit", category: "assistant")

    private var server: AssistantLink.Server?
    private weak var app: AppState?

    nonisolated static let actions: [AssistantLink.Action] = [
        .init("today", "Сегодня: план дня (проекты, часы, следующий шаг), таймер работы, срочные задачи и задачи на сегодня, главные сигналы — то же, что утренняя сводка."),
        .init("signals", "Сигналы Orbit (не закоммичено больше суток, ветка отстала от main, тесты падают, проект заброшен…): все или одного проекта.",
              params: ["project": .init("string", "Проект, если нужен один")]),
        .init("tasks", "Открытые задачи: все или одного проекта, срочные и с ближайшим сроком первыми.",
              params: ["project": .init("string", "Проект, если нужен один")]),
        .init("project", "Один проект: здоровье, ветка и изменения, что о нём думает Orbit, следующие шаги, сигналы, задачи.",
              params: ["project": .init("string", "Имя проекта")], required: ["project"]),
        .init("add_task", "Добавить задачу в проект.",
              params: ["project": .init("string", "Имя проекта"), "title": .init("string", "Текст задачи"),
                       "urgent": .init("boolean", "Срочная"), "due": .init("string", "Срок: yyyy-MM-dd, today или tomorrow")],
              required: ["project", "title"]),
        .init("done_task", "Отметить задачу сделанной (или вернуть: undo: true). Задача — по словам из её текста.",
              params: ["project": .init("string", "Имя проекта"), "title": .init("string", "Слова из текста задачи"),
                       "undo": .init("boolean", "Вернуть в открытые")],
              required: ["title"]),
        .init("start", "«Начать разработку» проекта — когда пользователь сам садится за проект («начни работу над X», «сажусь за X»): открыть его программы и ссылки и запустить таймер работы. Это не задача агенту.",
              params: ["project": .init("string", "Имя проекта")], required: ["project"], risky: true),
        .init("stop", "Остановить таймер работы (и закрыть то, что открыла «Начать разработку», если так настроено).", risky: true),
    ]

    func start(app: AppState) {
        guard server == nil, let id = Bundle.main.bundleIdentifier, Notifier.enabled else { return }
        self.app = app
        let path = AssistantLink.socketPath(for: id)
        let server = AssistantLink.Server(socket: path) { request in await AssistantBridge.shared.handle(request) }
        do {
            try server.start()
        } catch {
            Self.log.error("assistant link: \(error.localizedDescription, privacy: .public)")
            return
        }
        self.server = server
        AssistantNews.server = server
        let manifest = AssistantLink.Manifest(
            id: id, name: "Orbit", tool: Self.tool,
            about: "Проекты пользователя и его неделя: план дня, сигналы о проблемах в проектах, задачи, таймер работы, «Начать разработку».",
            app: Bundle.main.bundlePath, pid: getpid(), socket: path, events: true, actions: Self.actions)
        do { try AssistantLink.write(manifest) } catch {
            Self.log.error("assistant manifest: \(error.localizedDescription, privacy: .public)")
        }
    }

    func stop() {
        AssistantNews.server = nil
        server?.stop()
        server = nil
    }

    // MARK: - Запросы

    func handle(_ r: AssistantLink.Request) async -> AssistantLink.Reply {
        guard let app, app.config.onboarded else { return .failure("Orbit ещё не настроен: открой его окно") }
        switch r.action {
        case "today": return .text(today(app))
        case "signals": return listSignals(r, app)
        case "tasks": return listTasks(r, app)
        case "project": return project(r, app)
        case "add_task": return addTask(r, app)
        case "done_task": return doneTask(r, app)
        case "start": return start(r, app)
        case "stop": return stop(r, app)
        default: return .failure("нет действия \(r.action)")
        }
    }

    private func today(_ app: AppState) -> String {
        var lines = ["План на сегодня: " + app.morningBrief().replacingOccurrences(of: "\n", with: "; ")]
        if let pid = app.timerProjectId {
            lines.append("Таймер: \(app.projectName(pid)), \(Duration.text(minutes: max(1, Int(app.timerElapsed / 60))))" + (app.timerPaused ? ", на паузе." : "."))
        }
        let open = app.tasks.filter { !$0.done }
        let todayKey = DateFormat.isoDay.string(from: app.now)
        let hot = open.filter { $0.urgent || ($0.due.map { $0 <= todayKey } ?? false) }
        if !hot.isEmpty { lines.append("Срочно и на сегодня: " + hot.prefix(6).map { taskLine($0, app) }.joined(separator: "; ") + ".") }
        let signals = app.activeSignals.sorted { ($0.severity == .critical ? 0 : 1) < ($1.severity == .critical ? 0 : 1) }
        if !signals.isEmpty {
            lines.append("Сигналов: \(signals.count). Главные: " + signals.prefix(3).map { "\(app.projectName($0.projectId)) — \($0.title)" }.joined(separator: "; ") + ".")
        }
        return lines.joined(separator: "\n")
    }

    private func listSignals(_ r: AssistantLink.Request, _ app: AppState) -> AssistantLink.Reply {
        var signals = app.activeSignals
        if let name = r.string("project") {
            guard let p = findProject(name, app) else { return .failure(projectsHint(name, app)) }
            signals = signals.filter { $0.projectId == p.id }
        }
        guard !signals.isEmpty else { return .text("Активных сигналов нет.") }
        let lines = signals.sorted { ($0.severity == .critical ? 0 : 1, $0.detectedAt) < ($1.severity == .critical ? 0 : 1, $1.detectedAt) }
            .prefix(20).map { s in "\(app.projectName(s.projectId)) · \(s.severity.title.lowercased()) · \(s.title)" + (s.detail.isEmpty ? "" : " — \(s.detail)") }
        return .text("Активных сигналов: \(signals.count).\n" + lines.joined(separator: "\n"))
    }

    private func taskLine(_ t: ProjectTask, _ app: AppState) -> String {
        var line = "\(app.projectName(t.projectId)): \(t.title)"
        if t.urgent { line += " (срочно)" }
        if let due = t.due { line += " (срок \(due))" }
        return line
    }

    private func sortedOpen(_ tasks: [ProjectTask]) -> [ProjectTask] {
        tasks.filter { !$0.done }.sorted { a, b in
            (a.urgent ? 0 : 1, a.due ?? "9999", a.createdAt) < (b.urgent ? 0 : 1, b.due ?? "9999", b.createdAt)
        }
    }

    private func listTasks(_ r: AssistantLink.Request, _ app: AppState) -> AssistantLink.Reply {
        var tasks = app.tasks
        if let name = r.string("project") {
            guard let p = findProject(name, app) else { return .failure(projectsHint(name, app)) }
            tasks = tasks.filter { $0.projectId == p.id }
        }
        let open = sortedOpen(tasks)
        guard !open.isEmpty else { return .text("Открытых задач нет.") }
        return .text("Открытых задач: \(open.count).\n" + open.prefix(25).map { taskLine($0, app) }.joined(separator: "\n"))
    }

    private func project(_ r: AssistantLink.Request, _ app: AppState) -> AssistantLink.Reply {
        guard let p = findProject(r.string("project") ?? "", app) else { return .failure(projectsHint(r.string("project") ?? "", app)) }
        var lines = ["Проект \(p.name) (\(p.path))."]
        if let snap = app.activeSnapshots.first(where: { $0.config.id == p.id }) {
            if let h = app.health[p.id] { lines.append("Здоровье: \(h)/100.") }
            let repo = snap.repo
            var git = "Ветка \(repo.branch)"
            if !repo.changes.isEmpty { git += ", не закоммичено файлов: \(repo.changes.count)" }
            if repo.behindMain > 0 { git += ", отстаёт от \(repo.mainBranch ?? "main") на \(repo.behindMain)" }
            if repo.ahead > 0 { git += ", не отправлено коммитов: \(repo.ahead)" }
            lines.append(git + ".")
            lines.append("Orbit: \(app.headline(snap)). \(app.cardSummary(snap))")
            let steps = app.nextSteps(snap)
            if !steps.isEmpty { lines.append("Следующие шаги: " + steps.prefix(3).joined(separator: "; ") + ".") }
        } else if p.archived {
            lines.append("В архиве.")
        }
        let signals = app.activeSignals.filter { $0.projectId == p.id }
        if !signals.isEmpty { lines.append("Сигналы: " + signals.map(\.title).joined(separator: "; ") + ".") }
        let open = sortedOpen(app.tasks(for: p.id))
        if !open.isEmpty { lines.append("Задачи (\(open.count)): " + open.prefix(8).map(\.title).joined(separator: "; ") + ".") }
        if app.timerProjectId == p.id { lines.append("Сейчас над ним идёт работа, \(Duration.text(minutes: max(1, Int(app.timerElapsed / 60)))).") }
        return .text(lines.joined(separator: "\n"))
    }

    private func addTask(_ r: AssistantLink.Request, _ app: AppState) -> AssistantLink.Reply {
        guard let p = findProject(r.string("project") ?? "", app) else { return .failure(projectsHint(r.string("project") ?? "", app)) }
        guard let title = r.string("title") else { return .failure("нужен текст задачи (title)") }
        guard let task = app.addTask(p.id, title: title) else { return .failure("задача не добавилась") }
        let due = r.string("due").flatMap { dueKey($0, now: app.now) }
        if r.bool("urgent") == true || due != nil {
            app.updateTask(task.id) { t in
                if r.bool("urgent") == true { t.urgent = true }
                if let due { t.due = due }
            }
        }
        return .text("Задача в \(p.name): «\(task.title)»" + (r.bool("urgent") == true ? ", срочная" : "") + (due.map { ", срок \($0)" } ?? "") + ".")
    }

    /// "today", "tomorrow", "сегодня", "завтра" или yyyy-MM-dd.
    nonisolated static func dueKey(_ text: String, now: Date) -> String? {
        let t = text.lowercased().trimmingCharacters(in: .whitespaces)
        let cal = Calendar(identifier: .gregorian)
        let f = DateFormatter()
        f.calendar = cal
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        if ["today", "сегодня"].contains(t) { return f.string(from: now) }
        if ["tomorrow", "завтра"].contains(t) { return cal.date(byAdding: .day, value: 1, to: now).map(f.string) }
        return f.date(from: t).map(f.string)
    }
    private func dueKey(_ text: String, now: Date) -> String? { Self.dueKey(text, now: now) }

    private func doneTask(_ r: AssistantLink.Request, _ app: AppState) -> AssistantLink.Reply {
        guard let words = r.string("title") else { return .failure("нужны слова из текста задачи (title)") }
        let undo = r.bool("undo") == true
        var pool = app.tasks.filter { $0.done == undo }
        if let name = r.string("project") {
            guard let p = findProject(name, app) else { return .failure(projectsHint(name, app)) }
            pool = pool.filter { $0.projectId == p.id }
        }
        let found = Self.matchTasks(words, in: pool.map { ($0.id, $0.title) })
        guard found.count == 1, let task = pool.first(where: { $0.id == found[0] }) else {
            if found.isEmpty { return .failure("не нашла \(undo ? "сделанной " : "открытой ")задачи со словами «\(words)»") }
            let titles = pool.filter { found.contains($0.id) }.prefix(5).map { "«\($0.title)» (\(app.projectName($0.projectId)))" }
            return .failure("подходит несколько: \(titles.joined(separator: ", ")) — уточни")
        }
        app.updateTask(task.id) { $0.completedAt = undo ? nil : Date() }
        return .text(undo ? "Задача снова открыта: «\(task.title)»." : "Сделано: «\(task.title)» (\(app.projectName(task.projectId))).")
    }

    /// Задачи, в тексте которых есть все слова (по началу слова, без регистра и «ё»).
    nonisolated static func matchTasks(_ words: String, in tasks: [(UUID, String)]) -> [UUID] {
        func plain(_ s: String) -> [String] {
            s.lowercased().replacingOccurrences(of: "ё", with: "е").split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }
        let wanted = plain(words).filter { $0.count >= 3 }
        guard !wanted.isEmpty else { return [] }
        return tasks.filter { _, title in
            let have = plain(title)
            return wanted.allSatisfy { w in have.contains { $0.hasPrefix(String(w.prefix(max(3, w.count - 2)))) } }
        }.map(\.0)
    }

    private func start(_ r: AssistantLink.Request, _ app: AppState) -> AssistantLink.Reply {
        guard let p = findProject(r.string("project") ?? "", app) else { return .failure(projectsHint(r.string("project") ?? "", app)) }
        let items = LaunchSet.items(for: p).filter(\.enabled).map(\.name)
        if r.preview {
            var detail = items.isEmpty ? "Откроется только таймер работы." : "Откроется: \(items.joined(separator: ", ")). Запустится таймер работы."
            if app.config.devNewDesktop && !items.isEmpty { detail += " На отдельном рабочем столе." }
            if let other = app.timerProjectId, other != p.id { detail += " Таймер \(app.projectName(other)) остановится." }
            return .card(title: "Начать разработку \(p.name)?", detail: detail)
        }
        app.startDevelopment(p.id)
        return .text("Начинаю разработку \(p.name)" + (items.isEmpty ? ": таймер идёт." : ": открываю \(items.joined(separator: ", ")), таймер идёт."))
    }

    private func stop(_ r: AssistantLink.Request, _ app: AppState) -> AssistantLink.Reply {
        guard let pid = app.timerProjectId else { return .failure("таймер и так не идёт") }
        let minutes = max(1, Int(app.timerElapsed / 60))
        if r.preview {
            let closes = app.config.devCloseOnStop ? " Закроется то, что открыла «Начать разработку»: программы сами спросят про несохранённое." : ""
            return .card(title: "Остановить работу над \(app.projectName(pid))?", detail: "Таймер: \(Duration.text(minutes: minutes)).\(closes)")
        }
        app.stopTimer()
        return .text("Работа над \(app.projectName(pid)) остановлена: \(Duration.text(minutes: minutes)).")
    }

    // MARK: - Имена из речи

    func findProject(_ word: String, _ app: AppState) -> ProjectConfig? {
        Self.matchProject(word, in: app.config.projects.map { ($0.name, ($0.path as NSString).lastPathComponent) })
            .flatMap { i in app.config.projects[i] }
    }

    private func projectsHint(_ word: String, _ app: AppState) -> String {
        "нет проекта «\(word)»; есть: " + app.config.activeProjects.map(\.name).joined(separator: ", ")
    }

    /// Номер проекта по имени или папке: точно, по началу, по вхождению; «-», «_» и пробелы не важны.
    nonisolated static func matchProject(_ word: String, in projects: [(name: String, folder: String)]) -> Int? {
        func plain(_ s: String) -> String {
            s.lowercased().replacingOccurrences(of: "ё", with: "е").filter { $0.isLetter || $0.isNumber }
        }
        let w = plain(word)
        guard !w.isEmpty else { return nil }
        let keys = projects.map { [plain($0.name), plain($0.folder)] }
        return keys.firstIndex { $0.contains(w) }
            ?? keys.firstIndex { $0.contains { $0.hasPrefix(w) } }
            ?? keys.firstIndex { $0.contains { $0.contains(w) || (w.count >= 4 && w.contains($0)) } }
    }
}

/// Новости помощнику из любого места: уведомления Orbit шлются с разных потоков.
enum AssistantNews {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _server: AssistantLink.Server?

    static var server: AssistantLink.Server? {
        get { lock.withLock { _server } }
        set { lock.withLock { _server = newValue } }
    }

    /// true — помощник подписан и получил новость: своё уведомление не нужно.
    static func tell(_ title: String, _ body: String) -> Bool {
        guard let server else { return false }
        return server.broadcast(event: "orbit", text: body.isEmpty ? title : "\(title) — \(body)") > 0
    }
}
