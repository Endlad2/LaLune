// SPDX-License-Identifier: Apache-2.0
//
// Классический AppDelegate для Flutter 3.29.
//
// НЕ использует FlutterImplicitEngineDelegate / FlutterImplicitEngineBridge —
// эти типы доступны только при сборке через `flutter build ios` (или
// Runner.xcodeproj от flutter create), но НЕ экспортируются в
// Flutter.framework, который создаётся `flutter build ios-framework`.
//
// Приложение поднимает Backend (HTTP API) на 127.0.0.1:1062 и следит за
// его жизнью каждые 3 секунды.

import Flutter
import UIKit
import BackgroundTasks
import UserNotifications
import WebKit

@main
@objc class AppDelegate: FlutterAppDelegate, UIDocumentPickerDelegate {

    private var backend: Backend?
    private var watchdogTimer: Timer?
    private var sessionExport: (directory: URL, result: FlutterResult)?

    private var soarChannel: FlutterMethodChannel?
    private let soarQueue = DispatchQueue(label: "com.lalune.soar-import")
    // This state is owned by soarQueue and independent of the selected VPN.
    private var soarImports: [Int: UnsafeMutableRawPointer] = [:]
    private var configLinkChannel: FlutterMethodChannel?
    private var pendingConfigLink: String?
    private var configLinkReady = false

    func offerConfigLink(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "lalune", url.absoluteString.count <= 65536 else { return false }
        let value = url.absoluteString
        let payload = value.dropFirst("lalune://".count)
        // Leave named app callbacks, e.g. OAuth URLs with a path/query, to existing handlers.
        guard payload.range(of: "^[A-Za-z0-9_-]{8,}={0,2}$", options: .regularExpression) != nil else { return false }
        if configLinkReady {
            configLinkChannel?.invokeMethod("open", arguments: value)
        } else {
            pendingConfigLink = value
        }
        return true
    }

    override func application(_ app: UIApplication, open url: URL,
                              options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
        if offerConfigLink(url) { return true }
        return super.application(app, open: url, options: options)
    }

    /// Called by SceneDelegate once the real Flutter window exists.
    func attach(window: UIWindow) {
        self.window = window
        backend?.attach(window: window)
        guard let controller = window.rootViewController as? FlutterViewController else { return }
        soarChannel?.setMethodCallHandler(nil)
        let soar = FlutterMethodChannel(name: "lalune/soar", binaryMessenger: controller.binaryMessenger)
        soarChannel = soar
        soar.setMethodCallHandler { [weak self] call, result in
            guard let self else {
                result(FlutterError(code: "soar_unavailable", message: nil, details: nil))
                return
            }
            let arguments = call.arguments as? [String: Any]
            switch call.method {
            case "startSocks":
                guard let config = arguments?["config"] as? String,
                      (2...65536).contains(config.utf8.count),
                      !config.utf8.contains(0) else {
                    result(FlutterError(code: "invalid_config", message: "Invalid Soar configuration", details: nil))
                    return
                }
                self.soarQueue.async {
                    guard self.soarImports.count < 4,
                          let handle = config.withCString({ lalune_soar_start($0, 0) }) else {
                        DispatchQueue.main.async {
                            result(FlutterError(code: "soar_start_failed", message: "Could not start Soar SOCKS5", details: nil))
                        }
                        return
                    }
                    let port = Int(lalune_soar_port(handle))
                    guard port != 0, self.soarImports[port] == nil else {
                        lalune_soar_stop(handle)
                        DispatchQueue.main.async {
                            result(FlutterError(code: "soar_start_failed", message: "Invalid Soar listener", details: nil))
                        }
                        return
                    }
                    self.soarImports[port] = handle
                    DispatchQueue.main.async { result(port) }
                }
            case "stopSocks":
                let port = arguments?["port"] as? Int
                self.soarQueue.async {
                    if let port, let handle = self.soarImports.removeValue(forKey: port) {
                        lalune_soar_stop(handle)
                    }
                    DispatchQueue.main.async { result(nil) }
                }
            default:
                result(FlutterMethodNotImplemented)
            }
        }
        let links = FlutterMethodChannel(
            name: "com.lalune/config-links", binaryMessenger: controller.binaryMessenger
        )
        configLinkChannel = links
        configLinkReady = false
        links.setMethodCallHandler { [weak self] call, result in
            guard let self, call.method == "takeInitial" else {
                result(FlutterMethodNotImplemented)
                return
            }
            result(self.pendingConfigLink)
            self.pendingConfigLink = nil
            self.configLinkReady = true
        }
        let channel = FlutterMethodChannel(
            name: "com.lalune/wb-chat-session", binaryMessenger: controller.binaryMessenger
        )
        channel.setMethodCallHandler { [weak self, weak controller] call, result in
            if call.method == "login" {
                guard let controller, controller.presentedViewController == nil,
                      let script = call.arguments as? String, !script.isEmpty
                else {
                    result(FlutterError(code: "wb_chat_unavailable", message: nil, details: nil))
                    return
                }
                let login = WbChatLoginController(script: script, result: result)
                let navigation = UINavigationController(rootViewController: login)
                navigation.modalPresentationStyle = .fullScreen
                controller.present(navigation, animated: true)
                return
            }
            guard call.method == "export" else {
                result(FlutterMethodNotImplemented)
                return
            }
            guard let self, let controller, let bytes = call.arguments as? FlutterStandardTypedData else {
                result(FlutterError(code: "invalid_session", message: nil, details: nil))
                return
            }
            self.exportWbSession(bytes.data, from: controller, result: result)
        }
        let maxChannel = FlutterMethodChannel(
            name: "com.lalune/max-binding", binaryMessenger: controller.binaryMessenger
        )
        maxChannel.setMethodCallHandler { [weak controller] call, result in
            guard call.method == "open" else {
                result(FlutterMethodNotImplemented)
                return
            }
            guard let controller, controller.presentedViewController == nil else {
                result(FlutterError(code: "max_binding_busy", message: nil, details: nil))
                return
            }
            let navigation = UINavigationController(rootViewController: MaxBindingController(result: result))
            navigation.modalPresentationStyle = .fullScreen
            controller.present(navigation, animated: true)
        }
    }

    private func exportWbSession(_ data: Data, from controller: UIViewController, result: @escaping FlutterResult) {
        guard sessionExport == nil, controller.presentedViewController == nil else {
            result(FlutterError(code: "export_busy", message: nil, details: nil))
            return
        }
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = directory.appendingPathComponent("session.wb-session")
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: false)
            try data.write(to: file, options: [.atomic, .completeFileProtection])
        } catch {
            try? files.removeItem(at: directory)
            result(FlutterError(code: "export_failed", message: nil, details: nil))
            return
        }
        sessionExport = (directory, result)
        let picker = UIDocumentPickerViewController(forExporting: [file], asCopy: true)
        picker.delegate = self
        controller.present(picker, animated: true)
    }

    private func finishSessionExport(saved: Bool) {
        guard let export = sessionExport else { return }
        sessionExport = nil
        try? FileManager.default.removeItem(at: export.directory)
        export.result(saved)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        finishSessionExport(saved: !urls.isEmpty)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finishSessionExport(saved: false)
    }

    private let API_URL = URL(string: "http://127.0.0.1:1062/ping")!
    private let BG_TASK_ID = "com.lalune.lalune.refresh"

    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        registerBackgroundTask()
        scheduleBackgroundRefresh()
        requestNotificationPermission()

        // При сборке через flutter build ios-framework плагины не регистрируются
        // автоматически нашим кастомным AppDelegate. Без этого shared_preferences
        // и другие Flutter-плагины дают MissingPluginException.
        GeneratedPluginRegistrant.register(with: self)

        // Стартуем Backend (HTTP API).
        let b = Backend.shared
        b.attach(window: self.window)
        b.run()
        self.backend = b
        NSLog("[LaLune] Backend.run() called")

        startApiWatchdog()

        return super.application(application, didFinishLaunchingWithOptions: launchOptions)
    }

    // ============================================================
    //  Уведомления
    // ============================================================

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(
            options: [.alert, .sound, .badge]
        ) { granted, error in
            if let error = error {
                NSLog("[LaLune] notifications: \(error.localizedDescription)")
            } else {
                NSLog("[LaLune] notifications granted=\(granted)")
            }
        }
    }

    // ============================================================
    //  Watchdog
    // ============================================================

    private func startApiWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) {
            [weak self] _ in
            self?.checkApi()
        }
    }

    private func checkApi() {
        var req = URLRequest(url: API_URL)
        req.timeoutInterval = 1.5
        req.httpMethod = "GET"
        URLSession.shared.dataTask(with: req) { [weak self] _, resp, _ in
            guard let self = self else { return }
            let ok = (resp as? HTTPURLResponse).map {
                (200..<300).contains($0.statusCode)
            } ?? false
            if !ok {
                NSLog("[LaLune] API not responding — restarting backend")
                DispatchQueue.main.async { self.restartBackend() }
            }
        }.resume()
    }

    private func restartBackend() {
        backend?.stop()
        let b = Backend.shared
        b.attach(window: self.window)
        b.run()
        backend = b
        NSLog("[LaLune] Backend restarted")
    }

    // ============================================================
    //  Background task
    // ============================================================

    private func registerBackgroundTask() {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: BG_TASK_ID,
            using: nil
        ) { task in
            self.handleBackgroundRefresh(task: task as! BGAppRefreshTask)
        }
    }

    private func scheduleBackgroundRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: BG_TASK_ID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            NSLog("[LaLune] BGTask submit failed: \(error.localizedDescription)")
        }
    }

    private func handleBackgroundRefresh(task: BGAppRefreshTask) {
        scheduleBackgroundRefresh()

        task.expirationHandler = {
            self.watchdogTimer?.invalidate()
        }

        var req = URLRequest(url: API_URL)
        req.timeoutInterval = 1.5
        URLSession.shared.dataTask(with: req) { [weak self] _, resp, _ in
            guard let self = self else {
                task.setTaskCompleted(success: false)
                return
            }
            let ok = (resp as? HTTPURLResponse).map {
                (200..<300).contains($0.statusCode)
            } ?? false
            if !ok {
                DispatchQueue.main.async { self.restartBackend() }
            }
            task.setTaskCompleted(success: true)
        }.resume()
    }
}

/// Окно входа в ВБ Чат.
///
/// Сессия не вводится и не передаётся токеном: скрипт
/// `assets/auth/wb_chat_session.js` работает внутри страницы и отдаёт то, что
/// видит браузер. Адрес проверяется каждые три секунды, и как только открыта
/// страница https://chat.wb.ru/profile/privacySettings, сессия сохраняется и
/// сразу импортируется в ядро ToTS.
private final class WbChatLoginController: UIViewController, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    private static let privacyPath = "/profile/privacySettings"
    private static let pollInterval: TimeInterval = 3

    private let script: String
    private var result: FlutterResult?
    private let content = WKUserContentController()
    private var browser: WKWebView?
    private var popup: WKWebView?
    private var poll: Timer?
    private var delivered = false

    init(script: String, result: @escaping FlutterResult) {
        self.script = script
        self.result = result
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { return nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Вход в ВБ Чат"
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .close, target: self, action: #selector(closeWindow)
        )
        content.add(self, name: "laluneWbSession")
        content.addUserScript(WKUserScript(
            source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true
        ))
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.userContentController = content
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        let web = addWebView(configuration)
        browser = web
        web.load(URLRequest(url: URL(string: "https://chat.wb.ru/")!))
        // Требование: адрес проверяется каждые 3 секунды.
        poll = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            self?.checkAddress()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        poll?.invalidate()
        poll = nil
    }

    private func addWebView(_ configuration: WKWebViewConfiguration) -> WKWebView {
        let web = WKWebView(frame: view.bounds, configuration: configuration)
        web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        web.navigationDelegate = self
        web.uiDelegate = self
        view.addSubview(web)
        return web
    }

    /// Сохраняет сессию только на странице настроек конфиденциальности.
    private func checkAddress() {
        guard !delivered, result != nil, let web = browser, let url = web.url else { return }
        guard url.scheme == "https", url.host == "chat.wb.ru",
              url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == Self.privacyPath
        else { return }
        // Сессию отдаёт сама страница: она уже знает и аккаунт, и токен.
        web.evaluateJavaScript("(window.__laluneWbChat && window.__laluneWbChat.session()) || ''") {
            [weak self] value, _ in
            guard let self, let raw = value as? String, !raw.isEmpty else { return }
            self.finish(raw)
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        decisionHandler(navigationAction.request.url?.scheme == "https" ? .allow : .cancel)
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard result != nil, popup == nil, webView === browser, navigationAction.targetFrame == nil,
              navigationAction.sourceFrame.isMainFrame,
              isChat(navigationAction.sourceFrame.securityOrigin)
        else { return nil }
        let child = addWebView(configuration)
        popup = child
        return child
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard webView === popup else { return }
        popup?.removeFromSuperview()
        popup = nil
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, isChat(message.frameInfo.securityOrigin),
              let value = message.body as? String, value.utf8.count <= 32768
        else { return }
        // Сообщение принимается только со страницы настроек, как и в Android.
        guard let url = browser?.url, url.scheme == "https", url.host == "chat.wb.ru",
              url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == Self.privacyPath
        else { return }
        finish(value)
    }

    private func isChat(_ origin: WKSecurityOrigin) -> Bool {
        origin.protocol == "https" && origin.host == "chat.wb.ru" && (origin.port == 0 || origin.port == 443)
    }

    @objc private func closeWindow() {
        if let child = popup {
            child.stopLoading()
            webViewDidClose(child)
        } else {
            finish(nil)
        }
    }

    private func finish(_ value: String?) {
        guard let result, !delivered else { return }
        delivered = true
        poll?.invalidate()
        poll = nil
        self.result = nil
        content.removeScriptMessageHandler(forName: "laluneWbSession")
        browser?.stopLoading()
        popup?.stopLoading()
        dismiss(animated: true) { result(value) }
    }
}

private final class MaxBindingController: UIViewController, WKNavigationDelegate {
    private var result: FlutterResult?
    private var urlObserver: NSKeyValueObservation?
    private var browser: WKWebView?

    /// Сообщает, сохранён ли вход в MAX. Значение токена не читается: страница
    /// остаётся авторизованной сама и отдаёт TURN через свой сокет.
    private static let sessionProbe = #"""
        (() => {
            let auth = null;
            try { auth = JSON.parse(localStorage.getItem('__oneme_auth') || 'null'); } catch (e) { auth = null; }
            const token = auth && typeof auth.token === 'string' ? auth.token : '';
            return JSON.stringify({ loggedIn: token.length > 0 });
        })()
        """#

    init(result: @escaping FlutterResult) {
        self.result = result
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { return nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Войдите в MAX и откройте группу"
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .close, target: self, action: #selector(cancel)
        )
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.navigationDelegate = self
        browser = web
        view = web
        urlObserver = web.observe(\.url, options: [.new]) { [weak self] web, _ in
            guard let url = web.url?.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
                  url.range(of: #"\Ahttps://web\.max\.ru/-[0-9]+\z"#, options: .regularExpression) != nil
            else { return }
            self?.readSession(groupURL: url)
        }
        web.load(URLRequest(url: URL(string: "https://web.max.ru/")!))
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        decisionHandler(navigationAction.request.url?.scheme == "https" ? .allow : .cancel)
    }

    /// Группа найдена — проверяем вход и отдаём LaLune только группу.
    /// Сессия MAX остаётся в этом WKWebView, через неё же берётся TURN.
    private func readSession(groupURL: String) {
        guard result != nil, let browser else { return }
        browser.evaluateJavaScript(Self.sessionProbe) { [weak self] value, _ in
            guard let self, self.result != nil,
                  let raw = value as? String,
                  let data = raw.data(using: .utf8),
                  let session = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  session["loggedIn"] as? Bool == true
            else { return }
            let binding: [String: Any] = [
                "group_url": groupURL,
                "group_id": String(groupURL.dropFirst("https://web.max.ru/".count)),
            ]
            guard let encoded = try? JSONSerialization.data(withJSONObject: binding),
                  let json = String(data: encoded, encoding: .utf8)
            else { return }
            self.finish(json)
        }
    }

    @objc private func cancel() { finish(nil) }

    private func finish(_ value: String?) {
        guard let result else { return }
        self.result = nil
        urlObserver?.invalidate()
        dismiss(animated: true) { result(value) }
    }
}
