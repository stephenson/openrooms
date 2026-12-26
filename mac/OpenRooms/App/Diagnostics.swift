import Foundation
import Sentry

enum Diagnostics {
    static let dsn = UserDefaults.standard.string(forKey: "SentryDSN") ?? ""

    static func start() {
        let info = Bundle.main.infoDictionary
        guard UserDefaults.standard.bool(forKey: "ShareErrorReports"), !dsn.isEmpty else {
            if SentrySDK.isEnabled { SentrySDK.close() }
            return
        }
        SentrySDK.start { options in
            options.dsn = dsn
            options.releaseName = "openrooms-mac@" + (info?["CFBundleShortVersionString"] as? String ?? "dev")
            options.sendDefaultPii = false
            options.enableMemoryIntrospection = false
            options.enableSwizzling = false
            options.enableCaptureFailedRequests = false
            options.enableNetworkTracking = false
            options.enableAutoSessionTracking = false
            options.enableMetrics = false
            options.sendClientReports = false
            options.enableAutoBreadcrumbTracking = false
            options.maxBreadcrumbs = 0
            options.beforeSend = { event in
                guard UserDefaults.standard.bool(forKey: "ShareErrorReports") else { return nil }
                event.user = nil
                event.serverName = nil
                event.request = nil
                event.breadcrumbs = nil
                event.extra = nil
                event.context = nil
                event.debugMeta?.forEach { image in
                    image.codeFile = image.codeFile.map { URL(fileURLWithPath: $0).lastPathComponent }
                }
                let stacks = [event.stacktrace] + (event.threads ?? []).map(\.stacktrace) + (event.exceptions ?? []).map(\.stacktrace)
                for stack in stacks.compactMap({ $0 }) {
                    stack.registers = [:]
                    for frame in stack.frames {
                        frame.package = frame.package.map { URL(fileURLWithPath: $0).lastPathComponent }
                        frame.fileName = frame.fileName.map { URL(fileURLWithPath: $0).lastPathComponent }
                    }
                }
                event.threads?.forEach { $0.name = nil }
                event.exceptions?.forEach {
                    $0.value = nil
                    $0.mechanism?.data = nil
                    $0.mechanism?.desc = nil
                }
                if event.exceptions != nil { event.message = nil }
                return event
            }
        }
    }

    static func report(_ operation: StaticString, _ error: Error? = nil) {
        guard SentrySDK.isEnabled else { return }
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
        let code: Int?
        if let clientError = error as? RoomClientError {
            guard case .unexpectedStatus(let status) = clientError else { return }
            code = status
        } else {
            code = error.map { ($0 as NSError).code }
        }
        let event = Event(level: .error)
        let category = error.map { String(reflecting: type(of: $0)) } ?? "WebRTC"
        let title = "\(operation): \(category)" + (code.map { " (\($0))" } ?? "")
        event.message = SentryMessage(formatted: title)
        event.fingerprint = [title]
        SentrySDK.capture(event: event)
    }
}
