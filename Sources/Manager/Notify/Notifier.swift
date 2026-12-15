import AppKit
import ManagerKit
import UserNotifications

/// Where notices go. The real one posts macOS notifications; tests record them.
protocol NoticeSink: AnyObject {
    func deliver(_ notice: Notice, title: String, paneID: PaneID)
}

/// Turns terminal summary changes into notifications, only when the user isn't
/// already looking at that terminal, rate-limited per terminal and kind.
final class Notifier {
    let sink: NoticeSink
    private var throttle = NoticeThrottle()
    /// Is the user looking at this pane right now?
    var isLooking: (PaneID) -> Bool = { _ in false }

    private(set) var sent: [Notice] = [] // diagnostics/tests (bounded)

    init(sink: NoticeSink) { self.sink = sink }

    func summaryChanged(_ pane: TermPane, from old: TermStatus, finishedDuration: TimeInterval?) {
        guard let notice = NotificationPolicy.notice(from: old, to: pane.status, finishedDuration: finishedDuration,
                                                     userIsLooking: isLooking(pane.paneID)),
              throttle.allow(notice.kind, for: pane.paneID.uuidString) else { return }
        let folder = pane.cwd.map { ($0 as NSString).lastPathComponent } ?? "terminal"
        sink.deliver(notice, title: "\(notice.title) · \(folder)", paneID: pane.paneID)
        sent.append(notice)
        if sent.count > 50 { sent.removeFirst(sent.count - 50) }
    }

    func forget(_ paneID: PaneID) { throttle.forget(paneID.uuidString) }
}

/// macOS notifications. Permission is requested the first time something is worth sending.
/// Clicking a notification activates the app and focuses that terminal.
final class SystemNoticeSink: NSObject, NoticeSink, UNUserNotificationCenterDelegate {
    var onOpen: ((PaneID) -> Void)?
    private var authorized: Bool?
    private var center: UNUserNotificationCenter { UNUserNotificationCenter.current() }

    /// UNUserNotificationCenter requires a real app bundle; unbundled binaries (swift run, tests) get nil.
    static func makeIfBundled() -> SystemNoticeSink? {
        Bundle.main.bundleIdentifier == nil || Bundle.main.bundleURL.pathExtension != "app" ? nil : SystemNoticeSink()
    }

    private override init() {
        super.init()
        center.delegate = self
    }

    func deliver(_ notice: Notice, title: String, paneID: PaneID) {
        let post = { [weak self] in
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = notice.body
            content.sound = notice.kind == .finished ? nil : .default
            content.userInfo = ["pane": paneID.uuidString]
            content.threadIdentifier = paneID.uuidString
            self?.center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
        switch authorized {
        case true?: post()
        case false?: return
        case nil:
            center.requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
                DispatchQueue.main.async {
                    self?.authorized = granted
                    if granted { post() }
                }
            }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = (response.notification.request.content.userInfo["pane"] as? String).flatMap(UUID.init(uuidString:))
        DispatchQueue.main.async { [weak self] in
            NSApp.activate(ignoringOtherApps: true)
            if let id { self?.onOpen?(id) }
            completionHandler()
        }
    }

    /// While the app is frontmost, still show banners for other terminals (the policy already
    /// suppressed the one being looked at).
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

/// Test sink: records instead of posting.
final class RecordingNoticeSink: NoticeSink {
    private(set) var delivered: [(notice: Notice, title: String, paneID: PaneID)] = []
    func deliver(_ notice: Notice, title: String, paneID: PaneID) { delivered.append((notice, title, paneID)) }
}
