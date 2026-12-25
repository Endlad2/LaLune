// SPDX-License-Identifier: Apache-2.0
//
// AppDelegate для Flutter 3.47 и UIScene lifecycle (iOS 27 требует UIWindowScene).
//
// Flutter-плагины и каналы регистрируются через FlutterImplicitEngineDelegate:
// `GeneratedPluginRegistrant` вызывается из `didInitializeImplicitFlutterEngine`,
// а не из `didFinishLaunchingWithOptions`. Модальные окна (ВБ Чат,
// привязка MAX, LaLune Auth) открываются на текущем FlutterViewController.
//
// Приложение поднимает Backend (HTTP API) на 127.0.0.1:1062.

import Flutter
import UIKit
import UserNotifications
import WebKit

@main
@objc class AppDelegate: FlutterAppDelegate, UIDocumentPickerDelegate, FlutterImplicitEngineDelegate {

    private var backend: Backend?
    private var sessionExport: (directory: URL, result: FlutterResult)?

    private var soarChannel: FlutterMethodChannel?
    private let soarQueue = DispatchQueue(label: "com.lalune.soar-import")
    // This state is owned by soarQueue and independent of the selected VPN.
    private var soarImports: [Int: UnsafeMutableRawPointer] = [:]
    private var configLinkChannel: FlutterMethodChannel?
    private var pendingConfigLink: String?
    private var configLinkReady = false
    private var bindingEventChannel: FlutterMethodChannel?
    private var pendingBindingEvents: [[String: Any]] = []
    private var bindingEventsReady = false
    private var channelsInstalled = false
    /// Window owned by SceneDelegate. Kept separate from FlutterAppDelegate.window
    /// so the scene lifecycle never tries to move a window owned by the app delegate.
    private weak var hostWindow: UIWindow?

    func offerConfigLink(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "lalune", url.absoluteString.count <= 65536 else { return false }
        // `lalune://bindings?...` comes from the Safari script and carries an
        // account profile, a VK authorize URL, or an extraction error.
        if url.host?.lowercased() == "bindings" {
            return handleBindingLink(url)
        }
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

    private func handleBindingLink(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return false
        }
        let items = components.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first(where: { $0.name == name })?.value
        }
        if let authorize = value("authorize"),
           let target = URL(string: authorize),
           target.scheme?.lowercased() == "https" {
            DispatchQueue.main.async { UIApplication.shared.open(target) }
            return true
        }
        if let error = value("error") {
            emitBindingEvent(["type": "error", "message": error])
            return true
        }
        if let data = value("data") {
            guard let backend else {
                emitBindingEvent([
                    "type": "error",
                    "message": "Сервис привязок ещё не запущен",
                ])
                return true
            }
            var result = backend.importBindingsProfile(data)
            let ok = (result["ok"] as? Bool) == true
            result["type"] = ok ? "import" : "error"
            emitBindingEvent(result)
            return true
        }
        emitBindingEvent(["type": "error", "message": "Некорректная ссылка привязок"])
        return true
    }

    private func emitBindingEvent(_ event: [String: Any]) {
        if bindingEventsReady {
            bindingEventChannel?.invokeMethod("event", arguments: event)
        } else if pendingBindingEvents.count < 32 {
            pendingBindingEvents.append(event)
        }
    }

    override func application(_ app: UIApplication, open url: URL,
                              options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
        if offerConfigLink(url) { return true }
        return super.application(app, open: url, options: options)
    }

    /// Registers the generated plugins on the actual implicit Flutter engine.
    /// With the UIScene lifecycle this is the only safe plugin registration
    /// point; registering from didFinishLaunching would happen before the
    /// scene's Flutter engine exists.
    func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
        GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
        installChannels(messenger: engineBridge.applicationRegistrar.messenger())
    }

    func attach(window: UIWindow) {
        hostWindow = window
        backend?.attach(window: window)
        if !channelsInstalled,
           let controller = window.rootViewController as? FlutterViewController {
            installChannels(messenger: controller.binaryMessenger)
        }
    }

    /// The Flutter view controller that hosts the UI, if the scene is up.
    var flutterController: FlutterViewController? {
        if let controller = hostWindow?.rootViewController as? FlutterViewController {
            return controller
        }
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                if let controller = window.rootViewController as? FlutterViewController {
                    return controller
                }
            }
        }
        return nil
    }

    private func installChannels(messenger: FlutterBinaryMessenger) {
        guard !channelsInstalled else { return }
        channelsInstalled = true
        soarChannel?.setMethodCallHandler(nil)
        let soar = FlutterMethodChannel(name: "lalune/soar", binaryMessenger: messenger)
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
            name: "com.lalune/config-links", binaryMessenger: messenger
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
        let bindingEvents = FlutterMethodChannel(
            name: "com.lalune/binding-events", binaryMessenger: messenger
        )
        bindingEventChannel = bindingEvents
        bindingEventsReady = false
        bindingEvents.setMethodCallHandler { [weak self] call, result in
            guard call.method == "ready" else {
                result(FlutterMethodNotImplemented)
                return
            }
            guard let self else {
                result(nil)
                return
            }
            self.bindingEventsReady = true
            let pending = self.pendingBindingEvents
            self.pendingBindingEvents.removeAll()
            for event in pending {
                self.bindingEventChannel?.invokeMethod("event", arguments: event)
            }
            result(nil)
        }
        let channel = FlutterMethodChannel(
            name: "com.lalune/wb-chat-session", binaryMessenger: messenger
        )
        channel.setMethodCallHandler { [weak self] call, result in
            if call.method == "login" {
                guard let self, let controller = self.flutterController,
                      controller.presentedViewController == nil,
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
            guard let self, let controller = self.flutterController,
                  let bytes = call.arguments as? FlutterStandardTypedData else {
                result(FlutterError(code: "invalid_session", message: nil, details: nil))
                return
            }
            self.exportWbSession(bytes.data, from: controller, result: result)
        }
        let maxChannel = FlutterMethodChannel(
            name: "com.lalune/max-binding", binaryMessenger: messenger
        )
        maxChannel.setMethodCallHandler { [weak self] call, result in
            guard call.method == "open" else {
                result(FlutterMethodNotImplemented)
                return
            }
            guard let self, let controller = self.flutterController,
                  controller.presentedViewController == nil else {
                result(FlutterError(code: "max_binding_busy", message: nil, details: nil))
                return
            }
            let navigation = UINavigationController(rootViewController: MaxBindingController(result: result))
            navigation.modalPresentationStyle = .fullScreen
            controller.present(navigation, animated: true)
        }
        let bindings = FlutterMethodChannel(
            name: "com.lalune/bindings", binaryMessenger: messenger
        )
        bindings.setMethodCallHandler { [weak self] call, result in
            guard call.method == "directory" else {
                result(FlutterMethodNotImplemented)
                return
            }
            result(self?.bindingDirectory())
        }
        let auth = FlutterMethodChannel(
            name: "com.lalune/lalune-auth", binaryMessenger: messenger
        )
        auth.setMethodCallHandler { [weak self] call, result in
            guard call.method == "open" else {
                result(FlutterMethodNotImplemented)
                return
            }
            guard let self,
                  let raw = call.arguments as? String,
                  let url = URL(string: raw),
                  url.scheme?.lowercased() == "https",
                  url.host == "13.143.161.84",
                  url.port == 8446,
                  let controller = self.flutterController,
                  controller.presentedViewController == nil else {
                result(FlutterError(code: "lalune_auth_busy", message: nil, details: nil))
                return
            }
            let navigation = UINavigationController(
                rootViewController: LaLuneAuthController(url: url, result: result)
            )
            navigation.modalPresentationStyle = .fullScreen
            controller.present(navigation, animated: true)
        }
    }

    /// Shared App Group directory of the app and the tunnel extension.
    func bindingDirectory() -> String {
        let directory: URL
        if let container = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: "group.dev.lalune") {
            directory = container.appendingPathComponent("la-lune", isDirectory: true)
        } else {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            directory = docs.appendingPathComponent("la-lune", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.path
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

    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        let backend = Backend.shared
        self.backend = backend
        backend.run()
        requestNotificationPermission()
        if let url = launchOptions?[.url] as? URL { _ = offerConfigLink(url) }
        let launched = super.application(application, didFinishLaunchingWithOptions: launchOptions)
        VpnNotification.shared.configure()
        return launched
    }

    override func applicationDidBecomeActive(_ application: UIApplication) {
        appBecameActive()
        super.applicationDidBecomeActive(application)
    }

    override func applicationDidEnterBackground(_ application: UIApplication) {
        appEnteredBackground()
        super.applicationDidEnterBackground(application)
    }

    /// Foreground transition from UISceneDelegate. Only the control-plane
    /// listener is recovered; a working VPN tunnel is never restarted just
    /// because the UI changed state.
    func appBecameActive() {
        if let hostWindow { attach(window: hostWindow) }
        backend?.recoverHttpListener()
        backend?.setForeground(true)
    }

    func appEnteredBackground() {
        backend?.setForeground(false)
    }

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

/// LaLune Auth: a WKWebView on our own site while the public Soar profile is
/// temporarily connected. The site posts the Rawline account profile through
/// `window.webkit.messageHandlers.laluneAuth`; the controller closes itself
/// and returns that JSON to Dart, which imports it through the local backend.
final class LaLuneAuthController: UIViewController, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    private let url: URL
    private var result: FlutterResult?
    private var webView: WKWebView?
    private var finished = false

    init(url: URL, result: @escaping FlutterResult) {
        self.url = url
        self.result = result
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "LaLune Auth"
        view.backgroundColor = .systemBackground
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .close, target: self, action: #selector(cancel)
        )
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(self, name: "laluneAuth")
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.navigationDelegate = self
        web.uiDelegate = self
        web.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(web)
        NSLayoutConstraint.activate([
            web.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            web.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            web.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
        ])
        webView = web
        web.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60))
    }

    @objc private func cancel() { finish(nil) }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil,
           let url = navigationAction.request.url,
           url.scheme?.lowercased() == "https" {
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == "laluneAuth" else { return }
        if let text = message.body as? String {
            if text == "cancel" { finish(nil) } else { finish(text) }
            return
        }
        if let object = message.body as? [String: Any],
           JSONSerialization.isValidJSONObject(object),
           let data = try? JSONSerialization.data(withJSONObject: object),
           let text = String(data: data, encoding: .utf8) {
            finish(text)
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let target = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        if target.scheme?.lowercased() == "lalune" {
            var value: String?
            if let components = URLComponents(url: target, resolvingAgainstBaseURL: false) {
                value = components.queryItems?
                    .first(where: { $0.name == "profile" || $0.name == "data" })?.value
            }
            finish(value)
            decisionHandler(.cancel)
            return
        }
        // The VK password grant may be unavailable from a server address.
        // The fallback opens VK's own OAuth page; when it redirects to
        // blank.html with `#access_token=...`, turn that token into the same
        // Rawline profile and close the WebView.
        if let profile = vkProfile(from: target) {
            finish(profile)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let url = webView.url, let profile = vkProfile(from: url) else { return }
        finish(profile)
    }

    private func vkProfile(from target: URL) -> String? {
        guard target.scheme?.lowercased() == "https",
              let host = target.host?.lowercased(),
              host == "oauth.vk.com" || host == "oauth.vk.ru"
                  || host == "vk.com" || host == "vk.ru",
              target.path == "/blank.html",
              let fragment = target.fragment, !fragment.isEmpty else { return nil }
        var params: [String: String] = [:]
        for pair in fragment.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            guard let key = parts.first else { continue }
            let value = parts.count > 1
                ? String(parts[1]).removingPercentEncoding ?? String(parts[1])
                : ""
            params[String(key)] = value
        }
        guard let token = params["access_token"],
              (16...4096).contains(token.count),
              !token.contains(where: { $0.isWhitespace }) else { return nil }
        var entry: [String: Any] = ["token": token]
        if let user = params["user_id"], !user.isEmpty {
            entry["user"] = user
        }
        if let life = Int(params["expires_in"] ?? ""), life > 0 {
            entry["expires"] = Int(Date().timeIntervalSince1970) + life
        }
        let profile: [String: Any] = [
            "rawline_accounts": 1,
            "vk": [entry],
        ]
        guard JSONSerialization.isValidJSONObject(profile),
              let data = try? JSONSerialization.data(withJSONObject: profile),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }

    private func finish(_ value: String?) {
        guard !finished else { return }
        finished = true
        webView?.configuration.userContentController
            .removeScriptMessageHandler(forName: "laluneAuth")
        webView?.stopLoading()
        let callback = result
        result = nil
        dismiss(animated: true) { callback?(value) }
    }
}
