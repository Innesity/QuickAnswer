// QuickAnswer — menu-bar app that watches the clipboard for screenshots (e.g. from Shottr),
// sends them to Claude and shows only the answer option in a macOS notification.

import AppKit
import CryptoKit
import ServiceManagement
import UserNotifications

// MARK: - Configuration

enum Config {
    static let apiURL = URL(string: "https://api.anthropic.com/v1/messages")!
    static let apiVersion = "2026-10-21"
    static let fallbackBeta = "server-side-fallback-2026-07-01"
    static let pollInterval: TimeInterval = 0.4
    static let maxImageSide = 2000          // px; larger screenshots are downscaled
    static let requestTimeout: TimeInterval = 90

    static let models: [(id: String, label: String)] = [
        ("claude-opus-5-5", "Claude Opus 5.5 (cel mai precis)"),
        ("claude-sonnet-5-5", "Claude Sonnet 5.5 (echilibrat)"),
        ("claude-haiku-5-5", "Claude Haiku 5.5 (cel mai rapid)"),
    ]
    static let defaultModel = "claude-opus-5-5"

    static let systemPrompt = """
    You receive a screenshot that contains a question — usually a multiple-choice quiz or test \
    question, often in Romanian. Work out the correct answer.

    Reply with ONLY the answer, nothing else:
    - Multiple choice with labelled options: reply with just the label(s), e.g. `B` or `A, C` \
    when several options are correct.
    - Options without labels: reply with the shortest unambiguous text of the correct option \
    (at most ~8 words).
    - Not multiple choice: reply with the shortest possible answer (a number, word or short phrase).
    - No question visible in the image: reply exactly `?`.

    No explanations, no preamble, no Markdown.
    """
}

// MARK: - Log (~/Library/Logs/QuickAnswer.log)

enum Log {
    private static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/QuickAnswer.log")
    static func write(_ msg: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(msg)\n"
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }
}

// MARK: - Settings

enum Settings {
    private static let d = UserDefaults.standard
    static var enabled: Bool {
        get { d.object(forKey: "enabled") as? Bool ?? true }
        set { d.set(newValue, forKey: "enabled") }
    }
    static var model: String {
        get { d.string(forKey: "model") ?? Config.defaultModel }
        set { d.set(newValue, forKey: "model") }
    }
}

// MARK: - API key storage
// Stored in ~/Library/Application Support/QuickAnswer/api_key with 0600 permissions
// (a Keychain item would trigger an access prompt after every rebuild of an ad-hoc signed app).

enum KeyStore {
    private static var dir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("QuickAnswer", isDirectory: true)
    }
    private static var file: URL { dir.appendingPathComponent("api_key") }

    static func load() -> String? {
        guard let s = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        let key = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }

    @discardableResult
    static func save(_ key: String) -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            try? fm.removeItem(at: file)
            guard fm.createFile(atPath: file.path, contents: Data(key.utf8),
                                attributes: [.posixPermissions: 0o600]) else { return false }
            return true
        } catch { return false }
    }

    static func delete() { try? FileManager.default.removeItem(at: file) }
}

// MARK: - Image preparation

enum ImagePrep {
    /// Reads an image from the pasteboard (PNG or TIFF) and returns PNG data, downscaled if needed.
    static func pngFromPasteboard(_ pb: NSPasteboard) -> Data? {
        let types = pb.types ?? []
        // Copying a file in Finder puts its icon on the pasteboard — ignore that.
        if types.contains(.fileURL) { return nil }
        guard let raw = pb.data(forType: .png) ?? pb.data(forType: .tiff),
              let rep = NSBitmapImageRep(data: raw), let cg = rep.cgImage else { return nil }

        let w = cg.width, h = cg.height
        guard w >= 16, h >= 16 else { return nil }
        let scale = min(1.0, Double(Config.maxImageSide) / Double(max(w, h)))
        if scale >= 1.0 {
            return rep.representation(using: .png, properties: [:])
        }
        let nw = Int(Double(w) * scale), nh = Int(Double(h) * scale)
        guard let ctx = CGContext(data: nil, width: nw, height: nh, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: nw, height: nh))
        guard let scaled = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: scaled).representation(using: .png, properties: [:])
    }
}

// MARK: - Claude API

enum ClaudeError: LocalizedError {
    case noAPIKey, http(Int, String), refusal, empty, badResponse
    var errorDescription: String? {
        switch self {
        case .noAPIKey: return "Lipsește API key-ul (meniu → Setează API Key…)"
        case .http(let code, let msg): return "Eroare API \(code): \(msg)"
        case .refusal: return "Claude a refuzat cererea"
        case .empty: return "Răspuns gol"
        case .badResponse: return "Răspuns invalid de la API"
        }
    }
}

enum Claude {
    static func answer(pngData: Data, apiKey: String, model: String) async throws -> String {
        // Haiku has no server-side refusal fallback; Opus 5.5 / Sonnet 5.5 do.
        let useFallbacks = !model.contains("haiku")

        var body: [String: Any] = [
            "model": model,
            "max_tokens": 8000,
            "system": Config.systemPrompt,
            "output_config": ["effort": "low"],
            "messages": [[
                "role": "user",
                "content": [
                    ["type": "image",
                     "source": ["type": "base64", "media_type": "image/png",
                                "data": pngData.base64EncodedString()]],
                    ["type": "text", "text": "Care este răspunsul corect?"],
                ],
            ]],
        ]
        if useFallbacks { body["fallbacks"] = "default" }

        var req = URLRequest(url: Config.apiURL, timeoutInterval: Config.requestTimeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue(Config.apiVersion, forHTTPHeaderField: "anthropic-version")
        if useFallbacks { req.setValue(Config.fallbackBeta, forHTTPHeaderField: "anthropic-beta") }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ClaudeError.http(status, String(data: data, encoding: .utf8) ?? "")
        }
        guard status == 200 else {
            let msg = (json["error"] as? [String: Any])?["message"] as? String ?? "necunoscută"
            throw ClaudeError.http(status, msg)
        }
        if json["stop_reason"] as? String == "refusal" { throw ClaudeError.refusal }
        guard let content = json["content"] as? [[String: Any]] else { throw ClaudeError.badResponse }

        let text = content
            .filter { $0["type"] as? String == "text" }
            .compactMap { $0["text"] as? String }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ClaudeError.empty }
        return text
    }
}

// MARK: - Notifications

final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()

    func setup() {
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func show(_ text: String) {
        let content = UNMutableNotificationContent()
        content.title = text
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        center.add(req) { error in
            guard error != nil else { return }
            // Fallback if notifications for this app are not authorised.
            let escaped = text.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", "display notification \"\" with title \"\(escaped)\""]
            try? p.run()
        }
    }

    // Show banners even though the app is technically "active".
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let notifier = Notifier()
    private var timer: Timer?
    private var lastChangeCount = NSPasteboard.general.changeCount
    private var lastImageHash: String?
    private var busy = false

    private var enabledItem: NSMenuItem!
    private var lastAnswerItem: NSMenuItem!
    private var loginItem: NSMenuItem!
    private var modelItems: [NSMenuItem] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.write("launched; api key \(KeyStore.load() == nil ? "missing" : "present")")
        notifier.setup()
        buildMenu()
        updateIcon()
        timer = Timer.scheduledTimer(withTimeInterval: Config.pollInterval, repeats: true) { [weak self] _ in
            self?.checkPasteboard()
        }
        if KeyStore.load() == nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.promptForAPIKey() }
        }
    }

    // MARK: Menu

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()

        enabledItem = NSMenuItem(title: "Activ (analizează screenshot-urile)", action: #selector(toggleEnabled), keyEquivalent: "")
        enabledItem.target = self
        menu.addItem(enabledItem)

        lastAnswerItem = NSMenuItem(title: "Ultimul răspuns: —", action: nil, keyEquivalent: "")
        lastAnswerItem.isEnabled = false
        menu.addItem(lastAnswerItem)

        let analyzeNow = NSMenuItem(title: "Analizează clipboard-ul acum", action: #selector(analyzeNow), keyEquivalent: "")
        analyzeNow.target = self
        menu.addItem(analyzeNow)

        menu.addItem(.separator())

        let modelMenu = NSMenu()
        for m in Config.models {
            let item = NSMenuItem(title: m.label, action: #selector(selectModel(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = m.id
            modelMenu.addItem(item)
            modelItems.append(item)
        }
        let modelRoot = NSMenuItem(title: "Model", action: nil, keyEquivalent: "")
        modelRoot.submenu = modelMenu
        menu.addItem(modelRoot)

        let keyItem = NSMenuItem(title: "Setează API Key…", action: #selector(promptForAPIKey), keyEquivalent: "")
        keyItem.target = self
        menu.addItem(keyItem)

        loginItem = NSMenuItem(title: "Pornește la login", action: #selector(toggleLogin), keyEquivalent: "")
        loginItem.target = self
        menu.addItem(loginItem)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Ieșire", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        statusItem.menu = menu
        refreshMenuState()
    }

    private func refreshMenuState() {
        enabledItem.state = Settings.enabled ? .on : .off
        for item in modelItems { item.state = (item.representedObject as? String) == Settings.model ? .on : .off }
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    private func updateIcon() {
        let name: String
        if busy { name = "hourglass" }
        else if Settings.enabled { name = "questionmark.circle" }
        else { name = "questionmark.circle.dashed" }
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "QuickAnswer")
            ?? NSImage(systemSymbolName: "questionmark.circle", accessibilityDescription: "QuickAnswer")
        img?.isTemplate = true
        statusItem.button?.image = img
    }

    @objc private func toggleEnabled() {
        Settings.enabled.toggle()
        // Don't analyse whatever was copied while paused.
        lastChangeCount = NSPasteboard.general.changeCount
        refreshMenuState()
        updateIcon()
    }

    @objc private func selectModel(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        Settings.model = id
        refreshMenuState()
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            notifier.show("Nu am putut schimba pornirea la login: \(error.localizedDescription)")
        }
        refreshMenuState()
    }

    @objc private func promptForAPIKey() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Anthropic API Key"
        alert.informativeText = "Lipește cheia API de la console.anthropic.com. Este salvată local, doar pentru utilizatorul tău."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "sk-ant-…"
        alert.accessoryView = field
        alert.addButton(withTitle: "Salvează")
        alert.addButton(withTitle: "Anulează")
        if KeyStore.load() != nil { alert.addButton(withTitle: "Șterge cheia") }
        alert.window.initialFirstResponder = field

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            let key = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { return }
            notifier.show(KeyStore.save(key) ? "API key salvat ✓" : "Nu am putut salva cheia")
        case .alertThirdButtonReturn:
            KeyStore.delete()
            notifier.show("API key șters")
        default:
            break
        }
    }

    // MARK: Clipboard

    private func checkPasteboard() {
        let pb = NSPasteboard.general
        guard pb.changeCount != lastChangeCount else { return }
        lastChangeCount = pb.changeCount
        guard Settings.enabled else { return }
        analyze(pb, force: false)
    }

    @objc private func analyzeNow() {
        lastChangeCount = NSPasteboard.general.changeCount
        analyze(NSPasteboard.general, force: true)
    }

    private func analyze(_ pb: NSPasteboard, force: Bool) {
        guard !busy else { return }
        guard let png = ImagePrep.pngFromPasteboard(pb) else {
            if force { notifier.show("Nu există nicio imagine în clipboard") }
            return
        }
        let hash = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
        if !force && hash == lastImageHash { return }
        lastImageHash = hash

        guard let key = KeyStore.load() else {
            notifier.show(ClaudeError.noAPIKey.localizedDescription)
            return
        }

        busy = true
        updateIcon()
        let model = Settings.model
        Log.write("image detected (\(png.count / 1024) KB), asking \(model)")
        let started = Date()
        Task {
            let message: String
            do {
                message = try await Claude.answer(pngData: png, apiKey: key, model: model)
            } catch {
                message = "⚠️ " + ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
            Log.write(String(format: "result after %.1fs: %@", Date().timeIntervalSince(started), message))
            await MainActor.run {
                self.busy = false
                self.updateIcon()
                self.lastAnswerItem.title = "Ultimul răspuns: \(message.prefix(60))"
                self.notifier.show(message)
            }
        }
    }
}

// MARK: - Entry point

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
