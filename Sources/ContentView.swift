import SwiftUI
import WebKit

struct ContentView: View {
    @EnvironmentObject private var reminderManager: ReminderManager
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        AunglanWebView(reminderManager: reminderManager)
            .ignoresSafeArea()
            .onChange(of: scenePhase) { phase in
                if phase == .background {
                    reminderManager.handleDidEnterBackground()
                } else if phase == .active {
                    reminderManager.handleDidBecomeActive()
                }
            }
    }
}

struct AunglanWebView: UIViewRepresentable {
    let reminderManager: ReminderManager

    func makeCoordinator() -> Coordinator {
        Coordinator(reminderManager: reminderManager)
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.userContentController.add(context.coordinator, name: "aunglanPWA")

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.allowsBackForwardNavigationGestures = true
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        context.coordinator.webView = webView

        if let url = URL(string: "https://tko80.github.io/Aunglan-iPhone/") {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        Task { @MainActor in
            let ok = await reminderManager.isNotificationAuthorized()
            let js = ok
                ? "localStorage.setItem('aunglan_noti_enabled','1');if(document.getElementById('notify')){document.getElementById('notify').textContent='✅ iPhone Notifications Enabled';}"
                : "localStorage.removeItem('aunglan_noti_enabled');if(document.getElementById('notify')){document.getElementById('notify').textContent='🔔 Enable iPhone Notifications';}"
            webView.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        let reminderManager: ReminderManager
        weak var webView: WKWebView?

        init(reminderManager: ReminderManager) {
            self.reminderManager = reminderManager
        }

        private func openExternally(_ url: URL) {
            DispatchQueue.main.async {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if let str = message.body as? String {
                if str == "syncNotiState" {
                    Task { @MainActor in
                        let ok = await reminderManager.isNotificationAuthorized()
                        let js = ok
                            ? "localStorage.setItem('aunglan_noti_enabled','1');if(document.getElementById('notify')){document.getElementById('notify').textContent='✅ iPhone Notifications Enabled';}"
                            : "localStorage.removeItem('aunglan_noti_enabled');if(document.getElementById('notify')){document.getElementById('notify').textContent='🔔 Enable iPhone Notifications';}"
                        self.webView?.evaluateJavaScript(js, completionHandler: nil)
                    }
                } else if str == "showHelp" || str == "requestNoti" {
                    Task { @MainActor in
                        let ok = await reminderManager.requestPermissionIfNeeded(openSettingsIfDenied: true)
                        if ok {
                            self.webView?.evaluateJavaScript(
                                "localStorage.setItem('aunglan_noti_enabled','1');if(document.getElementById('notify')){document.getElementById('notify').textContent='✅ iPhone Notifications Enabled';}alert('✅ iPhone Notifications ဖွင့်ပြီးပါပြီ');",
                                completionHandler: nil
                            )
                        }
                    }
                }
            } else if let dict = message.body as? [String: Any] {
                let type = dict["type"] as? String ?? ""
                let ann = dict["announcement"] as? String ?? ""
                let loc = dict["location"] as? String ?? ""
                let updatedAt = dict["updated_at"] as? String ?? ""
                Task { @MainActor in
                    if type == "syncState" {
                        reminderManager.recordKnownSignature(
                            announcement: ann,
                            location: loc,
                            updatedAt: updatedAt
                        )
                    } else if type == "newUpdate" {
                        reminderManager.recordKnownSignature(
                            announcement: ann,
                            location: loc,
                            updatedAt: updatedAt
                        )
                        if UIApplication.shared.applicationState != .active {
                            await reminderManager.scheduleLockScreenReminder(
                                announcement: ann,
                                location: loc,
                                updatedAt: updatedAt
                            )
                        }
                    }
                }
            }
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }

            let scheme = (url.scheme ?? "").lowercased()
            let host = (url.host ?? "").lowercased()

            if ["tel", "sms", "mailto", "kbzpay", "viber"].contains(scheme) {
                decisionHandler(.cancel)
                openExternally(url)
                return
            }
            if scheme == "https" && host == "apps.apple.com" {
                decisionHandler(.cancel)
                openExternally(url)
                return
            }
            if scheme == "http" || scheme == "https" {
                decisionHandler(.allow)
                return
            }

            decisionHandler(.cancel)
            openExternally(url)
        }

        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping () -> Void) {
            let alert = UIAlertController(title: "Aunglan", message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
            present(alert, from: webView)
        }

        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping (Bool) -> Void) {
            let alert = UIAlertController(title: "Aunglan", message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(false) })
            alert.addAction(UIAlertAction(title: "Continue", style: .default) { _ in completionHandler(true) })
            present(alert, from: webView)
        }

        private func present(_ alert: UIAlertController, from webView: WKWebView) {
            guard let controller = webView.window?.rootViewController else {
                return
            }
            var top = controller
            while let presented = top.presentedViewController { top = presented }
            top.present(alert, animated: true)
        }
    }
}

@main
struct AunglanApp: App {
    @StateObject private var reminderManager = ReminderManager.shared

    init() {
        ReminderManager.shared.configure()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(reminderManager)
        }
    }
}
