import AppIntents
import Foundation

enum ProjectionIntentNotifications {
    static let start = Notification.Name("xingge.projection.start")
    static let stop = Notification.Name("xingge.projection.stop")
    static let diagnostics = Notification.Name("xingge.projection.diagnostics")

    static func name(for command: CarLifeProjectionCommand) -> Notification.Name {
        switch command {
        case .start: return start
        case .stop: return stop
        case .diagnostics: return diagnostics
        }
    }

    /// Reverse lookup so the app can watch all three names and dispatch straight to the command.
    static func command(for name: Notification.Name) -> CarLifeProjectionCommand? {
        switch name {
        case start: return .start
        case stop: return .stop
        case diagnostics: return .diagnostics
        default: return nil
        }
    }

    static var all: [Notification.Name] { [start, stop, diagnostics] }
}

/// App Intents run outside the SwiftUI view hierarchy. The pending UserDefaults value covers
/// the cold-launch ordering; the notification covers an already-running app.
enum ProjectionIntentBridge {
    static func request(_ command: CarLifeProjectionCommand) {
        CarLifePendingProjectionCommand.store(command)
        let name = ProjectionIntentNotifications.name(for: command)
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: name, object: nil)
        }
    }
}

struct StartProjectionIntent: AppIntent {
    static var title: LocalizedStringResource = "开始投屏"
    static var description = IntentDescription("启动本机 CarPlay，并连接已保存的车机 Wi-Fi。")
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult {
        ProjectionIntentBridge.request(.start)
        return .result()
    }
}

struct StopProjectionIntent: AppIntent {
    static var title: LocalizedStringResource = "停止投屏"
    static var description = IntentDescription("停止本机 CarPlay 与车机连接。")
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult {
        ProjectionIntentBridge.request(.stop)
        return .result()
    }
}

struct ShowDiagnosticsIntent: AppIntent {
    static var title: LocalizedStringResource = "打开诊断"
    static var description = IntentDescription("打开诊断与日志页面。")
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult {
        ProjectionIntentBridge.request(.diagnostics)
        return .result()
    }
}

struct XingGeAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartProjectionIntent(),
            phrases: ["开始\(.applicationName)投屏", "启动\(.applicationName)"],
            shortTitle: "开始投屏",
            systemImageName: "play.circle.fill"
        )
        AppShortcut(
            intent: StopProjectionIntent(),
            phrases: ["停止\(.applicationName)投屏"],
            shortTitle: "停止投屏",
            systemImageName: "stop.circle.fill"
        )
        AppShortcut(
            intent: ShowDiagnosticsIntent(),
            phrases: ["打开\(.applicationName)诊断"],
            shortTitle: "打开诊断",
            systemImageName: "doc.text.magnifyingglass"
        )
    }
}
