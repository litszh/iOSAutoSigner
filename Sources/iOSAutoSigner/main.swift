// iOSAutoSigner — re-sign and reinstall free-provisioning iOS apps
// before their 7-day profile expires. Config: apps.json (see apps.example.json).
// Apple ID via IOSAUTOSIGNER_APPLE_ID env or config; password only in keychain.

import Foundation
import Security
import ApplicationServices
import CoreGraphics

// MARK: - Constants

let kAppName = "iOSAutoSigner"
let kAppleID = ProcessInfo.processInfo.environment["IOSAUTOSIGNER_APPLE_ID"] ?? "you@example.com"
let kKeychainService = "org.iosautosigner.helper.appleid"

let kDeviceID = ProcessInfo.processInfo.environment["IOSAUTOSIGNER_DEVICE_ID"] ?? ""
let kWindowDays = 5
let kAppsConfigPath = ProcessInfo.processInfo.environment["IOSAUTOSIGNER_APPS"] ?? (FileManager.default.homeDirectoryForCurrentUser.path + "/Library/Application Support/iOSAutoSigner/apps.json")

// MARK: - App config (apps.json; onboarding a new app edits that file only)

struct AppConfig: Decodable {
    var id: String
    var displayName: String
    var projectDir: String
    var xcodeproj: String
    var scheme: String
    var appBundleRel: String
    var bundleId: String
    var profileNames: [String]
    var destination: String
    var derivedDataDir: String
    var extraBuildSettings: [String]
    var windowDays: Int
    var backupSourceDir: String?
    var backupPrefix: String?
    var backupKeepLatest: Int?
    var deviceId: String
    var deviceName: String

    enum CodingKeys: String, CodingKey {
        case id, displayName, projectDir, xcodeproj, scheme, appBundleRel, bundleId,
             profileNames, destination, derivedDataDir, extraBuildSettings, windowDays,
             backupSourceDir, backupPrefix, backupKeepLatest, deviceId, deviceName
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        displayName = try c.decode(String.self, forKey: .displayName)
        projectDir = try c.decode(String.self, forKey: .projectDir)
        xcodeproj = try c.decode(String.self, forKey: .xcodeproj)
        scheme = try c.decode(String.self, forKey: .scheme)
        appBundleRel = try c.decode(String.self, forKey: .appBundleRel)
        bundleId = try c.decode(String.self, forKey: .bundleId)
        profileNames = try c.decode([String].self, forKey: .profileNames)
        destination = try c.decode(String.self, forKey: .destination)
        derivedDataDir = try c.decodeIfPresent(String.self, forKey: .derivedDataDir) ?? ".derived-device"
        extraBuildSettings = try c.decodeIfPresent([String].self, forKey: .extraBuildSettings) ?? []
        windowDays = try c.decodeIfPresent(Int.self, forKey: .windowDays) ?? kWindowDays
        backupSourceDir = try c.decodeIfPresent(String.self, forKey: .backupSourceDir)
        backupPrefix = try c.decodeIfPresent(String.self, forKey: .backupPrefix)
        backupKeepLatest = try c.decodeIfPresent(Int.self, forKey: .backupKeepLatest)
        deviceId = try c.decodeIfPresent(String.self, forKey: .deviceId) ?? kDeviceID
        deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName) ?? "My iPhone"
    }
}

struct AppsFile: Decodable { var apps: [AppConfig] }

func legacyExampleConfig() -> AppConfig {
    let json = """
    {"id":"myapp","displayName":"MyApp","projectDir":"/Users/YOURNAME/code/MyApp","xcodeproj":"MyApp.xcodeproj","scheme":"MyApp","appBundleRel":".derived-device/Build/Products/Release-iphoneos/MyApp.app","bundleId":"com.example.myapp","profileNames":["XC com example myapp","iOS Team Provisioning Profile: com.example.myapp"],"destination":"generic/platform=iOS"}
    """
    return try! JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
}

func loadAppConfigs() -> [AppConfig] {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: kAppsConfigPath)),
          let parsed = try? JSONDecoder().decode(AppsFile.self, from: data) else {
        log("apps config: \(kAppsConfigPath) missing or unparseable — falling back to the built-in example-only config")
        return [legacyExampleConfig()]
    }
    var seen = Set<String>()
    var apps: [AppConfig] = []
    for app in parsed.apps {
        guard !app.id.isEmpty, !app.projectDir.isEmpty, !app.scheme.isEmpty,
              !app.appBundleRel.isEmpty, !app.bundleId.isEmpty, !app.profileNames.isEmpty,
              !app.destination.isEmpty else {
            log("apps config: skipping entry with missing required fields (id=\(app.id))")
            continue
        }
        guard seen.insert(app.id).inserted else {
            log("apps config: skipping duplicate id \(app.id)")
            continue
        }
        apps.append(app)
    }
    guard !apps.isEmpty else {
        log("apps config: no valid entries — falling back to the built-in example-only config")
        return [legacyExampleConfig()]
    }
    log("apps config: loaded \(apps.map(\.id).joined(separator: ", "))")
    return apps
}
let kProfileTTLDays = 7
let kNotifyCooldownSeconds: TimeInterval = 6 * 3600
let kRecoveryCooldownSeconds: TimeInterval = 3600
let kLockStaleSeconds: TimeInterval = 7200


let kWatchLabel = "org.iosautosigner.helper"
let kRefreshNowLabel = "org.iosautosigner.helper.refresh-now"

let kHome = FileManager.default.homeDirectoryForCurrentUser.path
let kLogPath = kHome + "/Library/Logs/ios-autosigner.log"
let kSupportDir = kHome + "/Library/Application Support/iOSAutoSigner"
let kStatePath = kSupportDir + "/state.json"
let kNotifyPath = kSupportDir + "/last-notify.json"
let kCodeFilePath = kSupportDir + "/verification-code.txt"
let kLockDir = kSupportDir + "/.lock"

// MARK: - Logging

private let logDateFormatter: DateFormatter = {
    let df = DateFormatter()
    df.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return df
}()

func log(_ msg: String) {
    let line = "[\(logDateFormatter.string(from: Date()))] \(msg)\n"
    let dir = (kLogPath as NSString).deletingLastPathComponent
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let data = Data(line.utf8)
    if FileManager.default.fileExists(atPath: kLogPath) {
        if let fh = try? FileHandle(forWritingTo: URL(fileURLWithPath: kLogPath)) {
            defer { try? fh.close() }
            do { try fh.seekToEnd(); try fh.write(contentsOf: data) } catch { /* best effort */ }
        }
    } else {
        try? data.write(to: URL(fileURLWithPath: kLogPath), options: [.atomic])
    }
    FileHandle.standardError.write(data)
}

// MARK: - Shell helpers

/// Run a short command, capturing stdout/stderr. Returns (exitCode, stdout, stderr, timedOut).
func runCaptured(_ launchPath: String, _ args: [String], cwd: String? = nil,
                 timeout: TimeInterval = 60) -> (Int32, String, String, Bool) {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: launchPath)
    proc.arguments = args
    if let cwd = cwd { proc.currentDirectoryURL = URL(fileURLWithPath: cwd) }
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe
    do { try proc.run() } catch {
        return (-1, "", "launch failed: \(error)", false)
    }
    // Drain stdout/stderr CONCURRENTLY while the child runs. JSON trees
    // are 90-130KB, far over the 64KB pipe buffer: reading only after
    // exit deadlocked (child blocked on write, parent waited for exit),
    // so every big `see --json` burned its whole timeout and came back
    // truncated. The drain threads return when the child's write ends close.
    final class DataBox { var data = Data(); private let lock = NSLock(); func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() } }
    let outBox = DataBox()
    let errBox = DataBox()
    let drainGroup = DispatchGroup()
    for (pipe, box) in [(outPipe, outBox), (errPipe, errBox)] {
        drainGroup.enter()
        let handle = pipe.fileHandleForReading
        DispatchQueue.global().async {
            box.append(handle.readDataToEndOfFile())
            drainGroup.leave()
        }
    }
    var timedOut = false
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global().async {
        proc.waitUntilExit()
        group.leave()
    }
    if group.wait(timeout: .now() + timeout) == .timedOut {
        timedOut = true
        proc.terminate()
        // Bounded wait: a wedged child that ignores SIGTERM must not hang
        // the helper forever. Escalate to SIGKILL after 2 seconds.
        if group.wait(timeout: .now() + 2) == .timedOut {
            kill(proc.processIdentifier, SIGKILL)
            _ = group.wait(timeout: .now() + 2)
        }
    }
    drainGroup.wait()
    let out = String(data: outBox.data, encoding: .utf8) ?? ""
    let err = String(data: errBox.data, encoding: .utf8) ?? ""
    return (proc.terminationStatus, out, err, timedOut)
}

/// Run a long command (build/install), streaming stdout+stderr to a file.
/// Returns (exitCode, timedOut).
func runToFile(_ launchPath: String, _ args: [String], cwd: String, outputPath: String,
               timeout: TimeInterval = 1800) -> (Int32, Bool) {
    FileManager.default.createFile(atPath: outputPath, contents: nil)
    guard let fh = try? FileHandle(forWritingTo: URL(fileURLWithPath: outputPath)) else {
        return (-1, false)
    }
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: launchPath)
    proc.arguments = args
    proc.currentDirectoryURL = URL(fileURLWithPath: cwd)
    proc.standardOutput = fh
    proc.standardError = fh
    var timedOut = false
    do { try proc.run() } catch {
        try? fh.close()
        return (-1, false)
    }
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global().async {
        proc.waitUntilExit()
        group.leave()
    }
    if group.wait(timeout: .now() + timeout) == .timedOut {
        timedOut = true
        proc.terminate()
        proc.waitUntilExit()
    }
    try? fh.close()
    return (proc.terminationStatus, timedOut)
}

// MARK: - State

func statePath(for app: AppConfig) -> String { kSupportDir + "/state-\(app.id).json" }

func readStateFile(_ path: String) -> [String: Any]? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    return obj
}

func loadState(for app: AppConfig) -> [String: Any] {
    try? FileManager.default.createDirectory(atPath: kSupportDir, withIntermediateDirectories: true)
    if let obj = readStateFile(statePath(for: app)) { return obj }
    return [:]
}

func saveState(_ state: [String: Any], for app: AppConfig) {
    try? FileManager.default.createDirectory(atPath: kSupportDir, withIntermediateDirectories: true)
    guard let data = try? JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted]) else {
        log("state: [\(app.id)] FAILED to serialize state; not saving")
        return
    }
    // NOTE: do NOT write to a .tmp file and moveItem() it into place —
    // moveItem fails when the destination already exists, which silently
    // dropped every state update after the first write .
    // data.write(.atomic) replaces the destination itself.
    do {
        try data.write(to: URL(fileURLWithPath: statePath(for: app)), options: [.atomic])
    } catch {
        log("state: [\(app.id)] FAILED to write state file: \(error)")
    }
}

let kSharedStatePath = kSupportDir + "/shared.json"

func loadSharedState() -> [String: Any] {
    if let obj = readStateFile(kSharedStatePath) { return obj }
    // The recovery cooldown used to live in the single-app state; seed the
    // shared copy from it once so a cooldown in progress is not lost.
    if let legacy = readStateFile(kStatePath),
       let last = legacy["last_recovery_attempt_epoch"] {
        return ["last_recovery_attempt_epoch": last]
    }
    return [:]
}

func saveSharedState(_ state: [String: Any]) {
    try? FileManager.default.createDirectory(atPath: kSupportDir, withIntermediateDirectories: true)
    guard let data = try? JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted]) else { return }
    try? data.write(to: URL(fileURLWithPath: kSharedStatePath), options: [.atomic])
}

func isoString(_ date: Date) -> String {
    let df = DateFormatter()
    df.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
    return df.string(from: date)
}

// MARK: - Notification (macOS banner, posted from the GUI session)

private func appleScriptEscape(_ s: String) -> String {
    s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
}

/// Post a macOS notification, rate-limited to once per reason per cooldown window.
func notify(title: String, message: String, reason: String) {
    let now = Date().timeIntervalSince1970
    var lastEpoch = 0.0
    var lastReason = ""
    if let data = try? Data(contentsOf: URL(fileURLWithPath: kNotifyPath)),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        lastEpoch = obj["epoch"] as? Double ?? 0
        lastReason = obj["reason"] as? String ?? ""
    }
    if reason == lastReason && now - lastEpoch < kNotifyCooldownSeconds {
        log("notify skipped (cooldown, reason=\(reason))")
        return
    }
    let script = "display notification \"\(appleScriptEscape(message))\" with title \"\(appleScriptEscape(title))\" sound name \"default\""
    let (code, _, err, _) = runCaptured("/usr/bin/osascript", ["-e", script], timeout: 30)
    if code == 0 {
        log("notify posted: \(title) — \(message)")
    } else {
        log("notify FAILED (osascript exit \(code)): \(err.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines))")
    }
    let obj: [String: Any] = ["epoch": now, "reason": reason]
    if let data = try? JSONSerialization.data(withJSONObject: obj) {
        try? data.write(to: URL(fileURLWithPath: kNotifyPath), options: [.atomic])
    }
}

// MARK: - Single-instance lock (shared with the old script's lock dir)

func acquireLock() -> Bool {
    let fm = FileManager.default
    try? fm.createDirectory(atPath: (kLockDir as NSString).deletingLastPathComponent,
                            withIntermediateDirectories: true)
    do {
        try fm.createDirectory(atPath: kLockDir, withIntermediateDirectories: false)
        return true
    } catch {
        if let attrs = try? fm.attributesOfItem(atPath: kLockDir),
           let mdate = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(mdate) > kLockStaleSeconds {
            try? fm.removeItem(atPath: kLockDir)
            do {
                try fm.createDirectory(atPath: kLockDir, withIntermediateDirectories: false)
                return true
            } catch { return false }
        }
        return false
    }
}

func releaseLock() {
    try? FileManager.default.removeItem(atPath: kLockDir)
}

// MARK: - Environment checks (no GUI needed)

/// Is the Xcode Apple ID account present? (defaults read of the account list.)
func accountPresent() -> Bool {
    let (code, out, err, _) = runCaptured("/usr/bin/defaults",
        ["read", "com.apple.dt.Xcode", "DVTDeveloperAccountManagerAppleIDLists"], timeout: 15)
    if code != 0 {
        log("account check: defaults read failed (exit \(code)): \(err.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines))")
        return false
    }
    // The list holds UUID identifiers (e.g. identifier = "49F9E6DC-..."), NOT
    // email addresses — a non-empty list is the signal. (Verified 2026-11-12:
    // after Jun signed in, the list held one identifier and no email.)
    // The "@" fallback covers a future Xcode that stores emails instead.
    if out.contains("identifier = \"") || out.contains("@") { return true }
    return false
}

/// Is the iPhone home and paired? (devicectl list devices.)
func phoneAvailable(deviceId: String = kDeviceID) -> (available: Bool, detail: String) {
    let (code, out, err, _) = runCaptured("/usr/bin/xcrun", ["devicectl", "list", "devices"], timeout: 120)
    if code != 0 {
        return (false, "devicectl failed (exit \(code)): \(err.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines))")
    }
    for line in out.components(separatedBy: "\n") where line.contains(deviceId) {
        if line.contains("available (paired)") || line.contains("connected") {
            return (true, line.trimmingCharacters(in: CharacterSet.whitespaces))
        }
        return (false, line.trimmingCharacters(in: CharacterSet.whitespaces))
    }
    return (false, "device \(deviceId) not listed")
}

/// Expiry of the embedded provisioning profile inside a built .app (nil if unreadable).
func profileExpiry(of appPath: String) -> Date? {
    let prov = appPath + "/embedded.mobileprovision"
    guard FileManager.default.fileExists(atPath: prov) else { return nil }
    let (code, out, _, _) = runCaptured("/usr/bin/security", ["cms", "-D", "-i", prov], timeout: 30)
    guard code == 0 else { return nil }
    guard let keyRange = out.range(of: "<key>ExpirationDate</key>") else { return nil }
    let after = out[keyRange.upperBound...]
    guard let d1 = after.range(of: "<date>"), let d2 = after.range(of: "</date>") else { return nil }
    let dateStr = String(after[d1.upperBound..<d2.lowerBound])
    return ISO8601DateFormatter().date(from: dateStr)
}

/// Is the dedicated keychain item present? (Does NOT read the password.)
/// Native Security-framework lookup: only this binary is trusted for the
/// item, so no other program (and no `security` CLI call) can read it.
func keychainItemPresent() -> Bool {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: kKeychainService,
        kSecAttrAccount as String: kAppleID,
        kSecReturnAttributes as String: true,
        kSecMatchLimit as String: kSecMatchLimitOne
    ]
    var item: CFTypeRef?
    return SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess
}

/// Read the Apple ID password from the dedicated keychain item. Never logged.
/// Native Security-framework read: the password value lives only in this
/// process memory, never in a child process argument list or pipe.
func readKeychainPassword() -> String? {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: kKeychainService,
        kSecAttrAccount as String: kAppleID,
        kSecReturnData as String: true,
        kSecMatchLimit as String: kSecMatchLimitOne
    ]
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
          let data = item as? Data else { return nil }
    let pw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines) ?? ""
    return pw.isEmpty ? nil : pw
}

/// Is a LaunchAgent job loaded in gui/501?
func agentLoaded(_ label: String) -> Bool {
    let (code, out, _, _) = runCaptured("/bin/launchctl", ["print", "gui/501/\(label)"], timeout: 15)
    return code == 0 && out.contains(label)
}

// MARK: - Accessibility helpers

/// Is the Accessibility API usable right now? (False when the helper lacks the
/// TCC grant, or when there is no GUI session, e.g. over SSH.)
func axAvailable() -> (available: Bool, detail: String) {
    if AXIsProcessTrusted() { return (true, "trusted") }
    let systemWide = AXUIElementCreateSystemWide()
    var value: AnyObject?
    let err = AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &value)
    if err == .success { return (true, "ok") }
    if err == .apiDisabled { return (false, "Accessibility not granted to this process (kAXErrorAPIDisabled)") }
    if err == .cannotComplete { return (false, "no GUI session (kAXErrorCannotComplete, -25204) — Accessibility can only be checked from the GUI session") }
    return (false, "AX unavailable (error \(err.rawValue))")
}

func axCopy(_ element: AXUIElement, _ attr: String) -> AnyObject? {
    var value: AnyObject?
    let err = AXUIElementCopyAttributeValue(element, attr as CFString, &value)
    guard err == .success else { return nil }
    return value
}

/// Copy an attribute whose value is itself an AXUIElement (menu bar, focused
/// application). Uses unsafeDowncast because a conditional `as? AXUIElement`
/// is rejected in Swift 6 (always-succeeding downcast).
func axCopyElement(_ element: AXUIElement, _ attr: String) -> AXUIElement? {
    guard let value = axCopy(element, attr) else { return nil }
    return unsafeDowncast(value, to: AXUIElement.self)
}

func axChildren(_ element: AXUIElement) -> [AXUIElement] {
    guard let raw = axCopy(element, kAXChildrenAttribute) as? [AXUIElement] else { return [] }
    return raw
}

func axRole(_ element: AXUIElement) -> String {
    (axCopy(element, kAXRoleAttribute) as? String) ?? ""
}

func axSubrole(_ element: AXUIElement) -> String {
    (axCopy(element, kAXSubroleAttribute) as? String) ?? ""
}

func axTitle(_ element: AXUIElement) -> String {
    if let t = axCopy(element, kAXTitleAttribute) as? String, !t.isEmpty { return t }
    // AXStaticText leaves carry their text only in kAXValueAttribute
    // (sidebar labels, headings). The String cast keeps numbers/bools out.
    if let v = axCopy(element, kAXValueAttribute) as? String, !v.isEmpty { return v }
    return ""
}

func axDescription(_ element: AXUIElement) -> String {
    (axCopy(element, kAXDescriptionAttribute) as? String) ?? ""
}

func axPlaceholder(_ element: AXUIElement) -> String {
    (axCopy(element, kAXPlaceholderValueAttribute) as? String) ?? ""
}

/// Depth-first search for an element matching role and/or a title/description/
/// placeholder substring. Budget caps the nodes visited (keeps a huge tree
/// from hanging the run).
func axFind(_ root: AXUIElement, role: String? = nil, titleContains: String? = nil,
            depth: Int = 0, budget: inout Int) -> AXUIElement? {
    if budget <= 0 || depth > 12 { return nil }
    budget -= 1
    let r = axRole(root)
    let t = axTitle(root)
    let d = axDescription(root)
    let p = axPlaceholder(root)
    let roleOK = role == nil || r == role!
    let titleOK: Bool
    if let needle = titleContains {
        titleOK = t.localizedCaseInsensitiveContains(needle)
            || d.localizedCaseInsensitiveContains(needle)
            || p.localizedCaseInsensitiveContains(needle)
    } else {
        titleOK = true
    }
    if roleOK && titleOK && (role != nil || titleContains != nil) { return root }
    for child in axChildren(root) {
        if let found = axFind(child, role: role, titleContains: titleContains, depth: depth + 1, budget: &budget) {
            return found
        }
    }
    return nil
}

/// True when any descendant of `el` (within `depth` levels) has a title
/// containing `text`. Sidebar labels live in AXStaticText leaves; the
/// selectable unit is the ancestor AXRow, which itself carries no text.
func axSubtreeHasText(_ el: AXUIElement, _ text: String, depth: Int, budget: inout Int) -> Bool {
    guard depth > 0, budget > 0 else { return false }
    for child in axChildren(el) {
        budget -= 1
        if axTitle(child).localizedCaseInsensitiveContains(text) { return true }
        if axSubtreeHasText(child, text, depth: depth - 1, budget: &budget) { return true }
    }
    return false
}

/// Read the AXSelected attribute (nil when the element has none).
func axIsSelected(_ el: AXUIElement) -> Bool? {
    axCopy(el, kAXSelectedAttribute) as? Bool
}

/// Type `value` into `field` with real key events (focus, Cmd-A,
/// keystroke typing). Sheets that validate on editing events see this;
/// an AX set-value can leave them waiting.
func typeFieldValue(_ field: AXUIElement, _ value: String, what: String) -> Bool {
    guard axFocus(field) else {
        log("field '\(what)': could not focus for typing")
        return false
    }
    if let cmdA = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true) {
        cmdA.flags = .maskCommand
        cmdA.post(tap: .cghidEventTap)
        if let cmdAUp = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) {
            cmdAUp.post(tap: .cghidEventTap)
        }
    }
    if typeText(value) {
        log("field '\(what)': value typed via keystrokes")
        return true
    }
    log("field '\(what)': typing failed")
    return false
}

/// Post a left click at the centre of `el` (screen coordinates).
/// AX positions use a top-left origin; CGEvent mouse positions use the
/// Quartz bottom-left origin, so Y must be flipped by the main display
/// height. Without the flip the click lands vertically mirrored and
/// registers nowhere (the observed "clicks did not register").
func axClick(_ el: AXUIElement) -> Bool {
    guard let posRef = axCopy(el, kAXPositionAttribute),
          let sizeRef = axCopy(el, kAXSizeAttribute) else { return false }
    let posVal = unsafeDowncast(posRef, to: AXValue.self)
    let sizeVal = unsafeDowncast(sizeRef, to: AXValue.self)
    var point = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(posVal, .cgPoint, &point),
          AXValueGetValue(sizeVal, .cgSize, &size) else { return false }
    let screenH = CGDisplayBounds(CGMainDisplayID()).height
    let axCenter = CGPoint(x: point.x + size.width / 2, y: point.y + size.height / 2)
    let center = screenH > 0 ? CGPoint(x: axCenter.x, y: screenH - axCenter.y) : axCenter
    log("axClick: AX origin=(\(point.x), \(point.y)) size=(\(size.width), \(size.height)) screenH=\(screenH) click at=(\(center.x), \(center.y))")
    guard let moved = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                              mouseCursorPosition: center, mouseButton: .left),
          let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                             mouseCursorPosition: center, mouseButton: .left),
          let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                           mouseCursorPosition: center, mouseButton: .left) else { return false }
    moved.post(tap: .cghidEventTap)
    Thread.sleep(forTimeInterval: 0.1)
    down.post(tap: .cghidEventTap)
    Thread.sleep(forTimeInterval: 0.1)
    up.post(tap: .cghidEventTap)
    return true
}

/// Click into a field with a real mouse click, so AppKit installs the
/// field editor through the normal event queue before any keystrokes
/// arrive. Returns true when a freshly re-discovered field reports focus
/// afterwards.
func clickIntoField(app: AXUIElement, field: AXUIElement, what: String) -> Bool {
    guard axClick(field) else {
        log("clickIntoField '\(what)': could not post the click")
        return false
    }
    Thread.sleep(forTimeInterval: 0.5)
    guard let fresh = rediscoverPasswordField(app: app) else {
        log("clickIntoField '\(what)': password field gone after click")
        return false
    }
    let focused = axIsFocused(fresh)
    log("clickIntoField '\(what)': focused after click = \(focused)")
    return focused
}

/// Move keyboard focus onto the password field with Tab key events, which
/// travel through AppKit's key-view loop (unlike an AX focus set). Tabs
/// from wherever focus currently is; after each Tab, re-discover the
/// field and check focus. Returns the focused field, or nil.
func tabOntoField(app: AXUIElement) -> AXUIElement? {
    for tab in 1...8 {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: false) else {
            return nil
        }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.4)
        if let fresh = rediscoverPasswordField(app: app), axIsFocused(fresh) {
            log("tabOntoField: password field focused after \(tab) Tab(s)")
            return fresh
        }
    }
    log("tabOntoField: password field never focused after 8 Tabs")
    return nil
}

/// Select an outline row: no-op when already selected, AXSelected set when
/// available, coordinate click as the fallback.
func axSelectRow(_ el: AXUIElement) -> Bool {
    if axIsSelected(el) == true { return true }
    if AXUIElementSetAttributeValue(el, kAXSelectedAttribute as CFString, true as CFTypeRef) == .success {
        return true
    }
    return axClick(el)
}

/// Find the AXRow whose subtree holds `text` (e.g. a sidebar pane row),
/// so the caller presses the selectable row instead of its label text.
func axFindRowContaining(_ root: AXUIElement, text: String, budget: inout Int) -> AXUIElement? {
    guard budget > 0 else { return nil }
    budget -= 1
    if axRole(root) == kAXRowRole as String {
        var probe = budget
        if axSubtreeHasText(root, text, depth: 3, budget: &probe) { return root }
    }
    for child in axChildren(root) {
        if let found = axFindRowContaining(child, text: text, budget: &budget) { return found }
    }
    return nil
}

/// Depth-first search below `root`: the root itself is never a match.
/// (Xcode 26 titles the Settings window after the selected pane, so a
/// contains-search from the window would return the window itself.)
func axFindBelow(_ root: AXUIElement, role: String? = nil, titleContains: String? = nil,
                 budget: inout Int) -> AXUIElement? {
    for child in axChildren(root) {
        if let found = axFind(child, role: role, titleContains: titleContains, budget: &budget) {
            return found
        }
    }
    return nil
}

func axFindAny(_ root: AXUIElement, titles: [String], budget: inout Int) -> AXUIElement? {
    for title in titles {
        budget = 8000
        if let el = axFind(root, titleContains: title, budget: &budget) { return el }
    }
    return nil
}

func axPress(_ element: AXUIElement) -> Bool {
    AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
}

func axSetValue(_ element: AXUIElement, _ value: String) -> Bool {
    AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, value as CFTypeRef) == .success
}

func axFocus(_ element: AXUIElement) -> Bool {
    AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, true as CFTypeRef) == .success
}

/// True when the element reports itself enabled. A missing enabled
/// attribute is treated as enabled (most elements do not expose it).
func axIsEnabled(_ element: AXUIElement) -> Bool {
    if let v = axCopy(element, kAXEnabledAttribute) as? Bool { return v }
    return true
}

/// True when the element reports keyboard focus.
func axIsFocused(_ element: AXUIElement) -> Bool {
    (axCopy(element, kAXFocusedAttribute) as? Bool) == true
}

/// Re-discover the sign-in sheet's password field from a fresh window +
/// sheet lookup. Sheet element references go stale when the sheet
/// rebuilds between steps; typing through a stale reference silently
/// goes nowhere.
func rediscoverPasswordField(app: AXUIElement) -> AXUIElement? {
    guard let freshWin = findSettingsWindow(app: app),
          let s = findSignInSheet(app: app, settingsWin: freshWin) else { return nil }
    var b = 8000
    let fs = collectTextFields(s, budget: &b)
    return fs.first(where: {
        axSubrole($0) == "AXSecureTextField"
            || axPlaceholder($0).localizedCaseInsensitiveContains("password")
            || axTitle($0).localizedCaseInsensitiveContains("password")
    })
}

/// Find the sheet's Next/Continue button from a fresh window + sheet
/// lookup, or nil when there is no sheet right now.
func findNextButton(app: AXUIElement) -> AXUIElement? {
    guard let freshWin = findSettingsWindow(app: app),
          let s = findSignInSheet(app: app, settingsWin: freshWin) else { return nil }
    var b = 8000
    if let nb = axFind(s, titleContains: "Next", budget: &b) { return nb }
    b = 8000
    return axFind(s, titleContains: "Continue", budget: &b)
}

func axWindows(of app: AXUIElement) -> [AXUIElement] {
    (axCopy(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
}

func findWindow(app: AXUIElement, titleContains: String) -> AXUIElement? {
    for w in axWindows(of: app) where axTitle(w).localizedCaseInsensitiveContains(titleContains) {
        return w
    }
    return nil
}

/// Xcode 26 titles the Settings window after the selected pane
/// ("Apple Accounts", "General", ...), never "Settings" -- matching on
/// the title alone can never succeed. Identify the window by content:
/// the Accounts-pane button or the sidebar row.
/// The sign-in sheet, re-discovered fresh each call: a sheet element
/// goes stale when the sheet rebuilds between steps, and polling the old
/// reference then sees the previous step's fields forever.
func findSignInSheet(app: AXUIElement, settingsWin: AXUIElement) -> AXUIElement? {
    var b = 8000
    if let s = axFind(settingsWin, role: kAXSheetRole as String, budget: &b) { return s }
    b = 8000
    if let w = axFind(app, titleContains: "Sign In", budget: &b) { return w }
    b = 8000
    if let w = axFind(app, titleContains: "Apple ID", budget: &b) { return w }
    return nil
}

func findSettingsWindow(app: AXUIElement) -> AXUIElement? {
    for w in axWindows(of: app) {
        if axTitle(w).localizedCaseInsensitiveContains("Settings") { return w }
        var b = 8000
        if axFind(w, titleContains: "Add Apple Account", budget: &b) != nil { return w }
        b = 8000
        if axFind(w, titleContains: "Apple Accounts", budget: &b) != nil { return w }
    }
    return nil
}

/// All text fields (including secure ones) under a root element.
func collectTextFields(_ root: AXUIElement, budget: inout Int, depth: Int = 0) -> [AXUIElement] {
    var out: [AXUIElement] = []
    if budget <= 0 || depth > 12 { return out }
    budget -= 1
    if axRole(root) == kAXTextFieldRole as String { out.append(root) }
    for child in axChildren(root) {
        out += collectTextFields(child, budget: &budget, depth: depth + 1)
    }
    return out
}

/// All static text values under a root element (for reading a displayed code).
func collectStaticTexts(_ root: AXUIElement, budget: inout Int, depth: Int = 0) -> [String] {
    var out: [String] = []
    if budget <= 0 || depth > 12 { return out }
    budget -= 1
    if axRole(root) == kAXStaticTextRole as String,
       let v = axCopy(root, kAXValueAttribute) as? String, !v.isEmpty {
        out.append(v)
    }
    for child in axChildren(root) {
        out += collectStaticTexts(child, budget: &budget, depth: depth + 1)
    }
    return out
}

func waitFor(_ description: String, timeout: TimeInterval, _ condition: () -> AXUIElement?) -> AXUIElement? {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let el = condition() { return el }
        Thread.sleep(forTimeInterval: 0.5)
    }
    log("TIMEOUT waiting for \(description) (\(Int(timeout))s)")
    return nil
}

func pidOfApp(_ name: String) -> pid_t? {
    let (code, out, _, _) = runCaptured("/usr/bin/pgrep", ["-x", name], timeout: 15)
    guard code == 0 else { return nil }
    let first = out.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
        .components(separatedBy: "\n").first ?? ""
    guard let pid = Int32(first), pid > 0 else { return nil }
    return pid_t(pid)
}

func waitForPid(_ name: String, timeout: TimeInterval) -> pid_t? {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let pid = pidOfApp(name) { return pid }
        Thread.sleep(forTimeInterval: 1)
    }
    return nil
}

func launchApp(_ name: String) {
    _ = runCaptured("/usr/bin/open", ["-a", name], timeout: 30)
}

// MARK: - CGEvent typing (fallback when AX set-value fails)

/// Minimal US-layout virtual-key map for the characters that occur in an
/// email address or a typical password. Returns (keyCode, needsShift).
func keyCodeFor(_ ch: Character) -> (CGKeyCode, Bool)? {
    let lower: [Character: CGKeyCode] = [
        "a": 0, "b": 11, "c": 8, "d": 2, "e": 14, "f": 3, "g": 5, "h": 4, "i": 34,
        "j": 38, "k": 40, "l": 37, "m": 46, "n": 45, "o": 31, "p": 35, "q": 12,
        "r": 15, "s": 1, "t": 17, "u": 32, "v": 9, "w": 13, "x": 7, "y": 16, "z": 6,
        "0": 29, "1": 18, "2": 19, "3": 20, "4": 21, "5": 23, "6": 22, "7": 26,
        "8": 28, "9": 25,
        "`": 50, "-": 27, "=": 24, "[": 33, "]": 30, "\\": 42, ";": 41, "'": 39,
        ",": 43, ".": 47, "/": 44, " ": 49,
    ]
    let shifted: [Character: CGKeyCode] = [
        "A": 0, "B": 11, "C": 8, "D": 2, "E": 14, "F": 3, "G": 5, "H": 4, "I": 34,
        "J": 38, "K": 40, "L": 37, "M": 46, "N": 45, "O": 31, "P": 35, "Q": 12,
        "R": 15, "S": 1, "T": 17, "U": 32, "V": 9, "W": 13, "X": 7, "Y": 16, "Z": 6,
        "~": 50, "!": 18, "@": 19, "#": 20, "$": 21, "%": 23, "^": 22, "&": 26,
        "*": 28, "(": 25, ")": 29, "_": 27, "+": 24, "{": 33, "}": 30, "|": 42,
        ":": 41, "\"": 39, "<": 43, ">": 47, "?": 44,
    ]
    if let code = lower[ch] { return (code, false) }
    if let code = shifted[ch] { return (code, true) }
    return nil
}

func typeText(_ text: String) -> Bool {
    for ch in text {
        guard let (code, shift) = keyCodeFor(ch) else {
            log("typeText: no keycode for character (password contains an untypable character)")
            return false
        }
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else {
            return false
        }
        if shift { down.flags = .maskShift }  // key-up carries NO flags (latched modifier otherwise)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.02)
    }
    // Release any latched modifier key.
    if let clear = CGEvent(keyboardEventSource: nil, virtualKey: 56, keyDown: false) {
        clear.flags = []
        clear.post(tap: .cghidEventTap)
    }
    return true
}

/// Set a text field's value: AX set-value first, CGEvent typing as fallback.
func setFieldValue(_ field: AXUIElement, _ value: String, what: String) -> Bool {
    if axSetValue(field, value) {
        log("field '\(what)': value set via AX")
        return true
    }
    log("field '\(what)': AX set-value failed, trying keystroke typing")
    guard axFocus(field) else {
        log("field '\(what)': could not focus for typing")
        return false
    }
    // Select any existing content first (Cmd-A) so typing replaces it.
    if let cmdA = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true) {
        cmdA.flags = .maskCommand
        cmdA.post(tap: .cghidEventTap)
        if let cmdAUp = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) {
            cmdAUp.post(tap: .cghidEventTap)
        }
    }
    if typeText(value) {
        log("field '\(what)': value typed via keystrokes")
        return true
    }
    log("field '\(what)': typing failed")
    return false
}

// MARK: - Xcode account recovery (GUI automation)

/// Open Xcode Settings via the app menu (Xcode -> Settings...).
/// The Cmd+, fallback lives in openXcodeSettings.
func openXcodeSettingsViaMenu(app: AXUIElement) -> Bool {
    var budget = 8000
    guard let menuBar = axCopyElement(app, kAXMenuBarAttribute) else {
        log("Xcode Settings: no menu bar found")
        return false
    }
    guard let xcodeMenuItem = axFind(menuBar, role: kAXMenuBarItemRole as String,
                                     titleContains: "Xcode", budget: &budget) else {
        log("Xcode Settings: 'Xcode' menu not found")
        return false
    }
    guard axPress(xcodeMenuItem) else {
        log("Xcode Settings: could not open the Xcode menu")
        return false
    }
    Thread.sleep(forTimeInterval: 0.5)
    budget = 8000
    guard let settingsItem = axFind(menuBar, role: kAXMenuItemRole as String,
                                    titleContains: "Settings", budget: &budget) else {
        log("Xcode Settings: 'Settings' menu item not found")
        return false
    }
    guard axPress(settingsItem) else {
        log("Xcode Settings: could not press the Settings menu item")
        return false
    }
    return true
}

/// Open Xcode Settings: menu traversal first, Cmd+, keystroke (CGEvent)
/// when the menu path does not surface the window. Each attempt is
/// followed by a poll, because a cold Xcode takes seconds to surface
/// its UI. Verified against the live tree: the Settings window is only
/// identifiable by content.
func openXcodeSettings(app: AXUIElement) -> Bool {
    _ = openXcodeSettingsViaMenu(app: app)
    if pollSettingsWindow(app: app, timeout: 10) { return true }
    log("Xcode Settings: menu path did not surface the window; trying Cmd+,")
    _ = AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, true as CFTypeRef)
    Thread.sleep(forTimeInterval: 0.5)
    guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 43, keyDown: true),
          let up = CGEvent(keyboardEventSource: nil, virtualKey: 43, keyDown: false) else {
        return false
    }
    down.flags = .maskCommand
    down.post(tap: .cghidEventTap)
    up.post(tap: .cghidEventTap)
    return pollSettingsWindow(app: app, timeout: 15)
}

/// Poll for the Settings window until timeout.
func pollSettingsWindow(app: AXUIElement, timeout: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if findSettingsWindow(app: app) != nil { return true }
        Thread.sleep(forTimeInterval: 0.5)
    }
    return false
}

/// Wait until Xcode has at least one window (its UI exists). A fresh
/// launch after quit/reboot needs seconds before menu/keystroke input
/// has any effect; acting earlier drops the input silently.
func waitForXcodeUI(app: AXUIElement, timeout: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if !axWindows(of: app).isEmpty { return true }
        Thread.sleep(forTimeInterval: 0.5)
    }
    return false
}

/// Fetch a 2FA verification code from System Settings
/// (Apple Account -> Sign-In & Security -> Get Verification Code).
/// The mini is a trusted device, so this works even offline.
/// Returns the 6 digits, or nil. Never logs the code.
func getVerificationCodeFromSystemSettings() -> String? {
    log("2FA: opening System Settings to fetch a verification code")
    launchApp("System Settings")
    guard let pid = waitForPid("System Settings", timeout: 30) else {
        log("2FA: System Settings did not launch")
        return nil
    }
    let app = AXUIElementCreateApplication(pid)
    _ = AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, true as CFTypeRef)
    Thread.sleep(forTimeInterval: 1.5)

    // Apple Account row in the sidebar ("Apple Account" in macOS 15+,
    // "Apple ID" in older releases; fall back to the user's name).
    var budget = 8000
    guard let accountRow = axFindAny(app, titles: ["Apple Account", "Apple ID", "Jun"], budget: &budget),
          axPress(accountRow) else {
        log("2FA: Apple Account row not found in System Settings sidebar")
        return nil
    }
    Thread.sleep(forTimeInterval: 1.5)
    budget = 8000
    guard let signInRow = axFind(app, titleContains: "Sign-In & Security", budget: &budget),
          axPress(signInRow) else {
        log("2FA: 'Sign-In & Security' row not found")
        return nil
    }
    Thread.sleep(forTimeInterval: 1.5)
    budget = 8000
    guard let codeButton = axFind(app, titleContains: "Get Verification Code", budget: &budget),
          axPress(codeButton) else {
        log("2FA: 'Get Verification Code' button not found")
        return nil
    }
    Thread.sleep(forTimeInterval: 1.5)
    // The code is shown in a dialog; read every static text and look for 6 digits.
    budget = 8000
    let texts = collectStaticTexts(app, budget: &budget)
    for text in texts {
        let digits = text.filter { $0.isNumber }
        if digits.count == 6, let _ = Int(digits) {
            log("2FA: verification code obtained from System Settings (6 digits)")
            return digits
        }
    }
    log("2FA: code dialog appeared but no 6-digit code could be read (texts: \(texts))")
    return nil
}

/// Wait for Jun to supply a 2FA code by writing it to the code file.
/// the operator writes it from the VM:
///   'printf "123456" > ~/Library/Application\ Support/iOSAutoSigner/verification-code.txt; chmod 600 ...'
/// The file is deleted immediately after being read.
func waitForManualCode(timeout: TimeInterval) -> String? {
    let deadline = Date().addingTimeInterval(timeout)
    log("2FA: waiting up to \(Int(timeout))s for a manual code at \(kCodeFilePath)")
    while Date() < deadline {
        if let raw = try? String(contentsOfFile: kCodeFilePath, encoding: .utf8) {
            let digits = raw.filter { $0.isNumber }
            try? FileManager.default.removeItem(atPath: kCodeFilePath)
            if digits.count == 6 {
                log("2FA: manual code received (6 digits)")
                return digits
            }
            log("2FA: code file did not contain 6 digits; ignoring")
        }
        Thread.sleep(forTimeInterval: 5)
    }
    log("2FA: timed out waiting for a manual code")
    return nil
}


// MARK: - Peekaboo driving
//
// The helper's own AX typing cannot land keystrokes in the secure
// password field: setting kAXFocusedAttribute does not install the
// secure field editor, and the helper's clicks were landing at
// vertically mirrored coordinates (AX top-left vs Quartz bottom-left).
// Peekaboo's foreground key delivery is the verified working path:
// `press Return` advances the sheet and `type` lands in the secure
// field (Next enables), from ANY caller chain, because the Peekaboo
// bridge daemon owns the trusted GUI session. All recovery UI driving
// goes through the helpers below; the old AX sheet code is not used.

let kPeekabooPath = "/opt/homebrew/bin/peekaboo"

/// Run peekaboo with an argv array (no shell). Returns (exitCode, stdout, stderr).
func peekabooRun(_ args: [String], timeout: TimeInterval = 60) -> (Int32, String, String) {
    let started = Date()
    let (code, out, err, timedOut) = runCaptured(kPeekabooPath, args, timeout: timeout)
    let elapsed = Date().timeIntervalSince(started)
    if timedOut || elapsed > 3.0 {
        log("peekaboo: \(args.joined(separator: " ")) -> exit=\(code) timedOut=\(timedOut) in \(String(format: "%.1f", elapsed))s")
    }
    return (code, out, err)
}

/// Gate for Peekaboo driving: the binary must exist. Nothing more is
/// checked here on purpose: `bridge status` is an inspection view, not
/// the execution path -- with the daemon idle-dead it reports the local
/// fallback, while real automation commands start the daemon on demand
/// (verified: daemon pid 71291 started on demand, sees work from the
/// SSH chain once a window exists). A probe `see` is also wrong here:
/// it needs a window, and Xcode may have none until Settings opens.
/// The first real `see` in the flow (the Settings poll) is the proof;
/// its failure path logs the diagnostic output.
func peekabooAvailable() -> (available: Bool, detail: String) {
    guard FileManager.default.fileExists(atPath: kPeekabooPath) else {
        return (false, "peekaboo binary missing at \(kPeekabooPath)")
    }
    return (true, "binary present; daemon starts on demand")
}

/// Parsed state of the Xcode UI from one `see` tree.
struct PeekState {
    var settingsContent = false
    var accountsPane = false
    var sheetPresent = false
    var hasPasswordField = false
    var hasEmailField = false
    var emailValue = ""
    var nextEnabled: Bool? = nil
    var passwordBulletCount: Int? = nil
    var accountLocked = false
    var hasAgreeButton = false
    var hasVerificationSheet = false
    var hasContinueButton = false
    var lineCount = 0
    var sheetWindowIndex: Int? = nil
    var settingsWindowIndex: Int? = nil
}

/// Window indexes where the sheet / Settings were last seen. The default
/// `see` only shows one window (usually the project window); the sign-in
/// sheet and the Settings window live in their own windows, so recovery
/// must look at all of them. -1 = unknown.
var cachedSheetWindowIndex = -1
var cachedSettingsWindowIndex = -1

/// Restart the Peekaboo bridge daemon from this process's own chain. The
/// daemon inherits the GUI visibility of whatever spawned it: an
/// SSH-spawned daemon is blind (SR=N/AX=N/ES=N, "No windows are
/// available"). Restarting here makes the next on-demand spawn match the
/// chain running recovery (a Terminal-chain run gets a seeing daemon).
func peekabooRestartDaemon() {
    _ = runCaptured("/usr/bin/pkill", ["-f", "peekaboo daemon run"], timeout: 15)
    Thread.sleep(forTimeInterval: 2.0)
    log("Peekaboo bridge daemon restarted (respawns on next command)")
}

/// Parse one `see --tree` output into a PeekState (shared by the
/// single-window and multi-window readers).
func parsePeekTreeLines(_ lines: [String], into st: inout PeekState) {
    for line in lines {
        let low = line.lowercased()
        let isField = low.contains("[textfield]")
        if low.contains("accounts") && !low.contains("apple account") { st.settingsContent = true }
        if low.contains("add apple account") { st.accountsPane = true; st.settingsContent = true }
        if low.contains("no accounts") { st.accountsPane = true; st.settingsContent = true }
        if low.contains("sheet") { st.sheetPresent = true }
        if isField && low.contains("password") && !low.contains("forgot") {
            st.hasPasswordField = true
            if let r1 = line.range(of: "value=\""),
               let r2 = line[r1.upperBound...].range(of: "\"") {
                st.passwordBulletCount = String(line[r1.upperBound..<r2.lowerBound]).count
            }
        }
        if low.contains("entered incorrectly") || low.contains("retrieve it") || low.contains("for your protection") { st.accountLocked = true }
        if isField && low.contains("email or phone") {
            st.hasEmailField = true
            if let r1 = line.range(of: "value=\""),
               let r2 = line[r1.upperBound...].range(of: "\"") {
                st.emailValue = String(line[r1.upperBound..<r2.lowerBound])
            }
        }
        if low.contains("[button]") && low.contains("next") {
            st.nextEnabled = !low.contains("disabled")
        }
        if low.contains("[button]") && low.contains("agree") { st.hasAgreeButton = true }
        if low.contains("verification code") { st.hasVerificationSheet = true }
        if low.contains("[button]") && (low.contains("continue") || low.contains("verify")) {
            st.hasContinueButton = true
        }
    }
}

/// Read one Xcode window's tree: the default window when `index` is nil,
/// otherwise the window at that index. An out-of-range index yields an
/// error line and an empty state.
func peekSeeOneWindow(_ index: Int?) -> PeekState {
    var st = PeekState()
    var args = ["see", "--app", "Xcode"]
    if let idx = index { args += ["--window-index", "\(idx)"] }
    args += ["--tree", "--no-screenshot"]
    let (_, out, _) = peekabooRun(args, timeout: 60)
    let lines = out.components(separatedBy: "\n")
    st.lineCount = lines.count
    parsePeekTreeLines(lines, into: &st)
    if let idx = index {
        if st.sheetPresent || st.hasEmailField || st.hasPasswordField { st.sheetWindowIndex = idx }
        if st.settingsContent || st.accountsPane { st.settingsWindowIndex = idx }
    }
    return st
}

/// Merge `source` into `target`. Scalars (email value, bullet count, Next
/// state) are taken from `source` when it has them and `preferScalars` is
/// set -- the sheet window is the only one that carries them.
func mergePeekState(_ source: PeekState, into target: inout PeekState, preferScalars: Bool) {
    target.settingsContent = target.settingsContent || source.settingsContent
    target.accountsPane = target.accountsPane || source.accountsPane
    target.sheetPresent = target.sheetPresent || source.sheetPresent
    target.hasPasswordField = target.hasPasswordField || source.hasPasswordField
    target.hasEmailField = target.hasEmailField || source.hasEmailField
    target.accountLocked = target.accountLocked || source.accountLocked
    target.hasAgreeButton = target.hasAgreeButton || source.hasAgreeButton
    target.hasVerificationSheet = target.hasVerificationSheet || source.hasVerificationSheet
    target.hasContinueButton = target.hasContinueButton || source.hasContinueButton
    target.lineCount += source.lineCount
    if preferScalars {
        if !source.emailValue.isEmpty { target.emailValue = source.emailValue }
        if let n = source.passwordBulletCount { target.passwordBulletCount = n }
        if let e = source.nextEnabled { target.nextEnabled = e }
    }
    if let idx = source.sheetWindowIndex { target.sheetWindowIndex = idx }
    if let idx = source.settingsWindowIndex { target.settingsWindowIndex = idx }
}

/// Merged state of the Xcode UI: the default window plus, when known, the
/// windows holding the sheet and Settings.
func peekSeeXcode() -> PeekState {
    var st = peekSeeOneWindow(nil)
    if cachedSheetWindowIndex >= 0 {
        let sheet = peekSeeOneWindow(cachedSheetWindowIndex)
        mergePeekState(sheet, into: &st, preferScalars: true)
    }
    if cachedSettingsWindowIndex >= 0, cachedSettingsWindowIndex != cachedSheetWindowIndex {
        let settings = peekSeeOneWindow(cachedSettingsWindowIndex)
        mergePeekState(settings, into: &st, preferScalars: false)
    }
    return st
}

/// Fresh sheet state: re-scan windows in order until one yields the
/// sheet's scalars (email value / password bullets). The cached window
/// index can point at a stale or partial window, so verification reads
/// must not trust it (the email step verified empty forever while the
/// field held the address). Updates the cache from what is found.
func peekFreshSheetState() -> PeekState {
    var st = peekSeeOneWindow(nil)
    for idx in 0...11 {
        if (st.hasEmailField && !st.emailValue.isEmpty) || st.passwordBulletCount != nil { break }
        let w = peekSeeOneWindow(idx)
        mergePeekState(w, into: &st, preferScalars: true)
    }
    if let s = st.sheetWindowIndex { cachedSheetWindowIndex = s }
    if let s = st.settingsWindowIndex { cachedSettingsWindowIndex = s }
    return st
}

/// Scan every Xcode window (default + indexes 0...11) and merge what each
/// one shows. Only used at decision points where the default view shows
/// nothing: the sheet and Settings open in their own windows and the
/// default `see` never shows them (the 20:06 run died on exactly this).
/// Updates the cached window indexes when the sheet / Settings are found.
func peekScanXcodeWindows() -> PeekState {
    var st = peekSeeOneWindow(nil)
    for idx in 0...11 {
        let w = peekSeeOneWindow(idx)
        if w.lineCount <= 1 { continue }
        mergePeekState(w, into: &st, preferScalars: true)
    }
    if let s = st.sheetWindowIndex { cachedSheetWindowIndex = s }
    if let s = st.settingsWindowIndex { cachedSettingsWindowIndex = s }
    if st.sheetPresent || st.settingsContent {
        log("Peekaboo window scan: sheet window=\(String(describing: st.sheetWindowIndex)) settings window=\(String(describing: st.settingsWindowIndex))")
    }
    return st
}

/// Press chords in the foreground (e.g. ["Return"], ["cmd+comma"]).
/// Peekaboo press takes macOS key names joined with '+'.
func peekPress(_ chords: [String], app: String? = nil) -> Bool {
    var args = ["press"] + chords
    if let app = app { args += ["--app", app] }
    args += ["--foreground"]
    let (code, out, err) = peekabooRun(args, timeout: 30)
    if code != 0 {
        log("peekaboo press \(chords.joined(separator: "+")) failed (exit \(code)): \((err + out).trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))")
        return false
    }
    return true
}

/// Type text into the foreground focus. The text and the command output
/// are NEVER logged (output could echo input). Verification is always
/// the following `see` (e.g. Next enabled, email value present).
/// NOTE: peekaboo reports a "not accepted" warning on stderr even when
/// the text lands in a secure field (verified); the exit code is only
/// logged, never treated as failure here.
func peekType(_ text: String, what: String) {
    let (code, _, _) = peekabooRun(["type", "--text", text, "--foreground"], timeout: 30)
    log("peekaboo type (\(what)): dispatched (exit \(code)); verifying via next see")
}

/// Type the password one character at a time, verifying after each
/// character that the secure field's bullet count grew by exactly one.
/// A whole-string type can silently drop characters in a secure field
/// (verified live: 5 bullets for a longer password), and Next enables
/// on a partial password -- so the bullet count is the only proof the
/// full password landed. Never logs the password, its length, or counts.
func peekTypePasswordSlowly(_ password: String) -> Bool {
    if let base = peekFreshSheetState().passwordBulletCount, base > 0 {
        _ = peekPress(["cmd+a"])
        _ = peekPress(["Delete"])
        Thread.sleep(forTimeInterval: 0.3)
    }
    var expected = 0
    for ch in password {
        var landed = false
        for _ in 1...2 {
            peekType(String(ch), what: "password char")
            Thread.sleep(forTimeInterval: 0.35)
            if let n = peekFreshSheetState().passwordBulletCount, n == expected + 1 { landed = true; break }
            Thread.sleep(forTimeInterval: 0.3)
        }
        guard landed else {
            log("ACCOUNT RECOVERY: a password character did not register (bullet count stuck)")
            return false
        }
        expected += 1
    }
    Thread.sleep(forTimeInterval: 0.5)
    let st = peekFreshSheetState()
    guard st.passwordBulletCount == password.count else {
        log("ACCOUNT RECOVERY: bullet count mismatch after typing the password")
        return false
    }
    guard st.nextEnabled == true else {
        log("ACCOUNT RECOVERY: Next still disabled after a fully-registered password")
        return false
    }
    return true
}

/// Press the sheet's Next button via an explicit snapshot receipt.
/// A snapshot-less action on a sheet window fails with an untrustworthy
/// target receipt, and Return does not submit the password sheet (both
/// verified live). Returns true only if the action dispatched.
/// Press a button by its label from a fresh JSON snapshot. The snapshot
/// receipt pins the target window, which is the only press method that
/// works on sheet/dialog windows: id-based presses on partial-semantics
/// window trees are refused ("no trustworthy exact target receipt").
/// `contains` allows prefix matching ("Add Account" hits "Add Account…").
func peekSnapshotPressLabel(_ label: String, contains: Bool = false, app: String = "Xcode", windowIndex: Int?) -> Bool {
    var args = ["see", "--app", app]
    if let idx = windowIndex { args += ["--window-index", "\(idx)"] }
    args += ["--tree", "--json", "--no-screenshot"]
    let (code, out, _) = peekabooRun(args, timeout: 60)
    guard code == 0, let data = out.data(using: .utf8),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let d = json["data"] as? [String: Any],
          let sid = d["snapshot_id"] as? String,
          let elements = d["ui_elements"] as? [[String: Any]] else {
        return false
    }
    let want = label.lowercased()
    for e in elements {
        guard (e["is_actionable"] as? Bool) == true,
              let lab = e["label"] as? String, !lab.isEmpty,
              let id = e["id"] as? String else { continue }
        let low = lab.lowercased()
        if low == want || (contains && low.contains(want)) {
            let (acode, aout, aerr) = peekabooRun(["action", "AXPress", "--on", id, "--snapshot", sid, "--foreground"], timeout: 30)
            if acode == 0 { return true }
            log("peekaboo snapshot press '\(label)' failed (exit \(acode)): \((aerr + aout).trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))")
            return false
        }
    }
    return false
}

/// Press Next in one window's JSON snapshot. The snapshot receipt pins
/// the target window, so the action needs no --window-index (verified
/// live: snapshot + --foreground submits the password sheet).
func pressNextInWindow(_ index: Int?) -> Bool {
    var args = ["see", "--app", "Xcode"]
    if let idx = index { args += ["--window-index", "\(idx)"] }
    args += ["--tree", "--json", "--no-screenshot"]
    let (code, out, _) = peekabooRun(args, timeout: 60)
    guard code == 0, let data = out.data(using: .utf8),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let d = json["data"] as? [String: Any],
          let sid = d["snapshot_id"] as? String,
          let elements = d["ui_elements"] as? [[String: Any]] else {
        return false
    }
    for e in elements {
        guard (e["label"] as? String) == "Next", (e["is_actionable"] as? Bool) == true,
              let id = e["id"] as? String else { continue }
        let (acode, aout, aerr) = peekabooRun(["action", "AXPress", "--on", id, "--snapshot", sid, "--foreground"], timeout: 30)
        if acode == 0 { return true }
        log("ACCOUNT RECOVERY: snapshot Next press failed (exit \(acode)): \((aerr + aout).trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))")
        return false
    }
    return false
}

func peekPressNextInSheet() -> Bool {
    // Prefer the sheet's own window when known (the sheet is a separate
    // window; the default see only shows the project window).
    if cachedSheetWindowIndex >= 0, pressNextInWindow(cachedSheetWindowIndex) { return true }
    if pressNextInWindow(nil) { return true }
    // Last resort: rescan, then try the discovered sheet window.
    let scanned = peekScanXcodeWindows()
    if let idx = scanned.sheetWindowIndex, idx != cachedSheetWindowIndex,
       pressNextInWindow(idx) { return true }
    log("ACCOUNT RECOVERY: no actionable Next button in the snapshot")
    return false
}

/// Perform an AX action (e.g. AXPress) on the first element whose tree
/// line contains `match` (case-insensitive). Resolves the element id
/// from a fresh `see` in the same pass (ids are per-snapshot).
/// Try one window's tree for `match`: nil = no match here, true/false =
/// pressed / press failed. `windowIndex` selects the window for both the
/// see and the action (nil = default window).
func peekActionOnMatchInTree(_ action: String, match: String, app: String, windowIndex: Int?) -> Bool? {
    var seeArgs = ["see", "--app", app]
    if let idx = windowIndex { seeArgs += ["--window-index", "\(idx)"] }
    seeArgs += ["--tree", "--no-screenshot"]
    let (_, out, _) = peekabooRun(seeArgs, timeout: 60)
    for line in out.components(separatedBy: "\n") {
        if line.lowercased().contains(match.lowercased()),
           let idRange = line.range(of: #"elem_\d+"#, options: .regularExpression) {
            let id = String(line[idRange])
            var actArgs = ["action", action, "--on", id, "--app", app]
            if let idx = windowIndex { actArgs += ["--window-index", "\(idx)"] }
            actArgs += ["--foreground"]
            let (code, aout, aerr) = peekabooRun(actArgs, timeout: 30)
            if code == 0 { return true }
            log("peekaboo action \(action) on \(id) (\(match)) failed (exit \(code)): \((aerr + aout).trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))")
            return false
        }
    }
    return nil
}

func peekActionOnMatch(_ action: String, match: String, app: String = "Xcode") -> Bool {
    if let r = peekActionOnMatchInTree(action, match: match, app: app, windowIndex: nil) { return r }
    // The target may live in another window (Settings / sheet): scan them.
    for idx in 0...11 {
        if let r = peekActionOnMatchInTree(action, match: match, app: app, windowIndex: idx) { return r }
    }
    log("peekaboo action \(action): no tree line matched '\(match)'")
    return false
}

/// Fetch a 2FA verification code via Peekaboo-driven System Settings
/// navigation (same machinery as the Xcode sheet). Returns 6 digits or
/// nil. Never logs the code.
func peekabooVerificationCode() -> String? {
    log("2FA: fetching a verification code via Peekaboo + System Settings")
    launchApp("System Settings")
    guard waitForPid("System Settings", timeout: 30) != nil else {
        log("2FA: System Settings did not launch")
        return nil
    }
    Thread.sleep(forTimeInterval: 1.5)
    var rowOK = false
    for title in ["Apple Account", "Apple ID", "Jun"] {
        if peekActionOnMatch("AXPress", match: title, app: "System Settings") { rowOK = true; break }
        Thread.sleep(forTimeInterval: 0.5)
    }
    guard rowOK else {
        log("2FA: Apple Account row not pressed")
        return nil
    }
    Thread.sleep(forTimeInterval: 1.5)
    guard peekActionOnMatch("AXPress", match: "Sign-In & Security", app: "System Settings") else {
        log("2FA: 'Sign-In & Security' row not pressed")
        return nil
    }
    Thread.sleep(forTimeInterval: 1.5)
    guard peekActionOnMatch("AXPress", match: "Get Verification Code", app: "System Settings") else {
        log("2FA: 'Get Verification Code' button not pressed")
        return nil
    }
    Thread.sleep(forTimeInterval: 1.5)
    let (_, out, _) = peekabooRun(["see", "--app", "System Settings", "--tree", "--no-screenshot"], timeout: 60)
    for line in out.components(separatedBy: "\n") {
        let digits = line.filter { $0.isNumber }
        if digits.count == 6, let _ = Int(digits) {
            log("2FA: verification code obtained from System Settings (6 digits)")
            return digits
        }
    }
    log("2FA: code dialog appeared but no 6-digit code could be read")
    return nil
}


/// Open the project's .xcodeproj in the Xcode GUI so Xcode owns a real
/// window. Peekaboo press/see/menu all need an accessible window; a cold
/// launch on this headless mini has none (press fails with "window not
/// found", sees return nothing, menu list errors). Opening the project
/// is harmless: the GUI app and the later CLI build do not interfere,
/// and the window stays open for later runs. Returns false if no unique
/// project is found or no window appears.
/// True when this run opened the Xcode GUI app itself (account recovery
/// only). The normal renew path never opens it. At the end of the run we
/// close what we opened so no Xcode window is left sitting around.
var xcodeOpenedByUs = false

func quitXcodeIfOpened() {
    guard xcodeOpenedByUs else { return }
    xcodeOpenedByUs = false
    let (code, _, err, _) = runCaptured("/usr/bin/osascript", ["-e", "tell application \"Xcode\" to quit"], timeout: 30)
    if code == 0 {
        log("Xcode: quit after pipeline (opened by this run)")
    } else {
        log("Xcode: quit request failed (code " + String(code) + "): " + err.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// Close the Terminal window this run is executing in, but only when the
/// trigger asked for it (IOS_AUTOSIGNER_CLOSE_TERMINAL=1). The trigger
/// opens a fresh window just for the run, so closing it leaves no pile
/// of idle windows behind. Manual runs never set the flag and never
/// close anything; LaunchAgent runs have no tty and skip.
func closeOwnTerminalWindowIfRequested() {
    guard ProcessInfo.processInfo.environment["IOS_AUTOSIGNER_CLOSE_TERMINAL"] == "1" else { return }
    let (_, out, _, _) = runCaptured("/usr/bin/tty", [], timeout: 10)
    let tty = out.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !tty.isEmpty, tty != "not a tty" else {
        log("Terminal: no tty — leaving windows alone")
        return
    }
    let script = "tell application \"Terminal\"\n"
        + "repeat with w in windows\n"
        + "repeat with t in tabs of w\n"
        + "if tty of t is \"" + tty + "\" then\n"
        + "close w\n"
        + "return\n"
        + "end if\n"
        + "end repeat\n"
        + "end repeat\n"
        + "end tell"
    let (code, _, err, _) = runCaptured("/usr/bin/osascript", ["-e", script], timeout: 30)
    if code == 0 {
        log("Terminal: closed own window (" + tty + ")")
    } else {
        log("Terminal: close own window failed (code " + String(code) + "): " + err.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

final class UILock {
    static func acquire(holder: String, ttl: Int = 120, wait: Int = 600) -> UILock? { UILock() }
    func startHeartbeat(ttl: Int = 120, interval: TimeInterval = 30) {}
    func release() {}
}

func openXcodeProjectWindow(projectDir: String) -> Bool {
    let fm = FileManager.default
    guard let items = try? fm.contentsOfDirectory(atPath: projectDir) else {
        log("Xcode window: cannot list \(projectDir)")
        return false
    }
    let projects = items.filter { $0.hasSuffix(".xcodeproj") }
    guard projects.count == 1 else {
        log("Xcode window: expected exactly 1 .xcodeproj in \(projectDir), found \(projects.count)")
        return false
    }
    let projPath = (projectDir as NSString).appendingPathComponent(projects[0])
    // Re-issue the open periodically: an `open` sent while Xcode is
    // still starting can be dropped silently.
    var lastOpen = Date.distantPast
    let deadline = Date().addingTimeInterval(60)
    while Date() < deadline {
        if Date().timeIntervalSince(lastOpen) > 10 {
            _ = runCaptured("/usr/bin/open", ["-a", "Xcode", projPath], timeout: 30)
            lastOpen = Date()
        }
        let (_, out, _) = peekabooRun(["see", "--app", "Xcode", "--tree", "--no-screenshot"], timeout: 60)
        if out.contains("Accessibility Tree") {
            log("Xcode window: project window is up")
            xcodeOpenedByUs = true
            return true
        }
        Thread.sleep(forTimeInterval: 2.0)
    }
    log("Xcode window: project window did not appear within 60s")
    return false
}


/// Log the current Xcode tree (truncated) for diagnosis. Called on step
/// failures so the next fix works from evidence, not guesses.
func peekLogTree(_ note: String) {
    let (_, out, err) = peekabooRun(["see", "--app", "Xcode", "--tree", "--no-screenshot"], timeout: 60)
    let text = (out + err).trimmingCharacters(in: .whitespacesAndNewlines)
    log("TREE (\(note)): \(String(text.prefix(2500)))")
    if cachedSheetWindowIndex >= 0 {
        let (_, sout, serr) = peekabooRun(["see", "--app", "Xcode", "--window-index", "\(cachedSheetWindowIndex)", "--tree", "--no-screenshot"], timeout: 60)
        let stext = (sout + serr).trimmingCharacters(in: .whitespacesAndNewlines)
        log("TREE (\(note) / sheet window \(cachedSheetWindowIndex)): \(String(stext.prefix(1200)))")
    }
}


/// Background mouse click on the element matching `query` (text). Unlike
/// AXPress, a click resolves the element fresh on every call and does not
/// depend on the app being frontmost; unlike id-based presses it cannot
/// hit a stale element after the editor UI rebuilds.
func peekClick(query: String, app: String = "Xcode") -> Bool {
    let (code, out, err) = peekabooRun(["click", query, "--app", app], timeout: 60)
    if code == 0 { return true }
    log("peekaboo click '\(query)' failed (exit \(code)): \((err + out).trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))")
    return false
}

/// Press the row whose visible title is exactly `title`
/// (case-insensitive). Text fields are never matched: their placeholder
/// text can contain the same words (the Settings search field held "No
/// Accounts...", which the old substring match mistook for the Accounts
/// row). Returns false if no exact-title row exists.
/// Try one window's tree for an exact-title row (text fields never
/// match). nil = no such row here, true/false = pressed / press failed.
func peekPressRowInTree(titled title: String, app: String, windowIndex: Int?) -> Bool? {
    var seeArgs = ["see", "--app", app]
    if let idx = windowIndex { seeArgs += ["--window-index", "\(idx)"] }
    seeArgs += ["--tree", "--no-screenshot"]
    let (_, out, _) = peekabooRun(seeArgs, timeout: 60)
    let want = title.lowercased()
    for line in out.components(separatedBy: "\n") {
        let low = line.lowercased()
        if low.contains("[textfield]") { continue }
        guard let idRange = line.range(of: #"elem_\d+"#, options: .regularExpression),
              let close = line.range(of: "] ") else { continue }
        var rest = String(line[close.upperBound...])
        if let v = rest.range(of: " value=") { rest = String(rest[..<v.lowerBound]) }
        if let d = rest.range(of: " disabled") { rest = String(rest[..<d.lowerBound]) }
        if rest.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == want {
            let id = String(line[idRange])
            var actArgs = ["action", "AXPress", "--on", id, "--app", app]
            if let idx = windowIndex { actArgs += ["--window-index", "\(idx)"] }
            actArgs += ["--foreground"]
            let (code, aout, aerr) = peekabooRun(actArgs, timeout: 30)
            if code == 0 { return true }
            log("peekaboo row press \(id) ('\(title)') failed (exit \(code)): \((aerr + aout).trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))")
            return false
        }
    }
    return nil
}

func peekPressRow(titled title: String, app: String = "Xcode") -> Bool {
    if let r = peekPressRowInTree(titled: title, app: app, windowIndex: nil) { return r }
    for idx in 0...11 {
        if let r = peekPressRowInTree(titled: title, app: app, windowIndex: idx) { return r }
    }
    log("peekaboo row press: no exact-title row '\(title)'")
    return false
}

/// Drive the full Xcode sign-in. Returns true if the account is present afterwards.
func recoverAccount() -> Bool {
    log("ACCOUNT RECOVERY: starting (Xcode account is missing)")
    log("ACCOUNT RECOVERY: driving via Peekaboo (foreground key delivery)")
    guard let uiLock = UILock.acquire(holder: "ios-autosigner", wait: 600) else {
        log("ACCOUNT RECOVERY: UI lock busy — another program is driving the GUI; will retry next tick")
        return false
    }
    defer { uiLock.release() }
    uiLock.startHeartbeat()
    let (peekOK, peekDetail) = peekabooAvailable()
    guard peekOK else {
        log("ACCOUNT RECOVERY: Peekaboo unavailable — \(peekDetail). Cannot drive the GUI.")
        notify(title: "iOSAutoSigner needs Peekaboo",
               message: "Xcode lost the account and Peekaboo is unavailable, so automatic sign-in cannot run. Check that Peekaboo is installed and authorized.",
               reason: "peekaboo-missing")
        return false
    }
    // Fresh run: forget last run's window indexes, and restart the bridge
    // daemon from this chain so it can actually see windows.
    cachedSheetWindowIndex = -1
    cachedSettingsWindowIndex = -1
    peekabooRestartDaemon()
    guard let password = readKeychainPassword() else {
        log("ACCOUNT RECOVERY: no keychain password item for \(kAppleID).")
        notify(title: "iOSAutoSigner needs your Apple ID password",
               message: "Xcode lost the account and no password is in the keychain. Run scripts/setup.sh once to store it.",
               reason: "password-missing")
        return false
    }

    // 1. Launch Xcode, give it a real window (cold launch on this
    // headless mini has none, and Peekaboo needs one), then open
    // Settings (Cmd+, via Peekaboo).
    // A stale Xcode launched from a non-GUI chain (e.g. SSH) can sit
    // windowless forever: `open -a` then just activates the zombie and
    // no window ever appears. Always start from a fresh instance.
    _ = runCaptured("/usr/bin/pkill", ["-x", "Xcode"], timeout: 15)
    Thread.sleep(forTimeInterval: 3.0)
    launchApp("Xcode")
    guard waitForPid("Xcode", timeout: 60) != nil else {
        log("ACCOUNT RECOVERY: Xcode did not launch within 60s")
        return false
    }
    guard openXcodeProjectWindow(projectDir: appConfigs.first?.projectDir ?? legacyExampleConfig().projectDir) else {
        log("ACCOUNT RECOVERY: cannot get an Xcode window; Peekaboo cannot drive a windowless app")
        return false
    }
    // The Settings window proved flaky to summon (Cmd+, swallowed when
    // Xcode is backgrounded: the 17:24 and 17:29 runs both had the
    // project window up but no Settings). The project editor's Signing
    // & Capabilities pane has its own "Add Account..." button that opens
    // the same Apple ID sheet, so try the editor first and keep Settings
    // as the fallback.
    var viaEditor = false
    if peekPressRow(titled: "Signing & Capabilities") {
        Thread.sleep(forTimeInterval: 2.0)
        // Retry the activation: the editor UI rebuilds after the tab
        // switch, so a single press can hit a stale element and report
        // success while nothing happens (17:33 run). Resolve fresh and
        // re-try until the sheet actually appears.
        let addDeadline = Date().addingTimeInterval(30)
        var addIter = 0
        while Date() < addDeadline {
            if peekSeeXcode().sheetPresent { viaEditor = true; break }
            // Snapshot press with a fresh snapshot each try: id-based
            // clicks are refused on windows whose tree is partial.
            _ = peekSnapshotPressLabel("Add Account", contains: true, windowIndex: nil)
                || peekPressRow(titled: "Add Account…")
            Thread.sleep(forTimeInterval: 2.0)
            addIter += 1
            // The sheet opens in its own window, invisible to the default
            // see: rescan all windows every few tries before giving up.
            if addIter % 3 == 0, peekScanXcodeWindows().sheetPresent { viaEditor = true; break }
        }
        if viaEditor {
            log("ACCOUNT RECOVERY: add-account sheet requested via Signing & Capabilities")
        }
    }
    if !viaEditor {
        // Cmd+, only reaches the frontmost app: activate Xcode first, then
        // re-press inside the poll. A single press is silently swallowed
        // when Xcode is backgrounded.
        _ = runCaptured("/usr/bin/osascript", ["-e", "tell application \"Xcode\" to activate"], timeout: 30)
        Thread.sleep(forTimeInterval: 1.0)
        var settingsSeen = false
        var lastPress = Date.distantPast
        var settingsIter = 0
        let settingsDeadline = Date().addingTimeInterval(30)
        while Date() < settingsDeadline {
            if peekSeeXcode().settingsContent { settingsSeen = true; break }
            if Date().timeIntervalSince(lastPress) > 5 {
                _ = peekPress(["cmd+comma"], app: "Xcode")
                lastPress = Date()
            }
            Thread.sleep(forTimeInterval: 1.0)
            settingsIter += 1
            if settingsIter % 3 == 0, peekScanXcodeWindows().settingsContent { settingsSeen = true; break }
        }
        guard settingsSeen else {
            let (_, diagOut, diagErr) = peekabooRun(["see", "--app", "Xcode", "--tree", "--no-screenshot"], timeout: 60)
            log("ACCOUNT RECOVERY: Xcode Settings did not appear; diagnostic see: \((diagOut + diagErr).trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))")
            peekLogTree("settings-missing")
            return false
        }
        log("ACCOUNT RECOVERY: Xcode Settings is open")

        // 2. Accounts pane. (The empty-state "No Accounts" marker counts as
        // the pane being shown; Xcode remembers the last pane, so Settings
        // usually opens right on it.)
        if !peekSeeXcode().accountsPane {
            _ = peekPressRow(titled: "Accounts")
            Thread.sleep(forTimeInterval: 1.0)
        }
        guard peekSeeXcode().accountsPane else {
            log("ACCOUNT RECOVERY: Accounts pane not shown")
            peekLogTree("accounts-pane-missing")
            return false
        }

        // 3. Add-account control -> sign-in sheet. With zero accounts there
        // is no "Add Apple Account..." button; the add control is the "+"
        // button at the bottom of the sidebar.
        // Snapshot presses across windows: the button is only pressable
        // in the window whose snapshot is complete; partial-semantics
        // windows refuse id-based presses.
        var addOK = false
        let winTargets: [Int?] = [nil, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]
        for idx in winTargets {
            if peekSnapshotPressLabel("Add Apple Account", contains: true, windowIndex: idx) { addOK = true; break }
        }
        if !addOK { addOK = peekPressRow(titled: "+") }
        if !addOK {
            for idx in winTargets {
                if peekSnapshotPressLabel("+", windowIndex: idx) { addOK = true; break }
            }
        }
        guard addOK else {
            log("ACCOUNT RECOVERY: add-account control could not be pressed")
            peekLogTree("add-control-missing")
            return false
        }
        log("ACCOUNT RECOVERY: add-account sheet requested")
    }
    var sheetSeen = false
    var sheetIter = 0
    let sheetDeadline = Date().addingTimeInterval(30)
    while Date() < sheetDeadline {
        let st = peekSeeXcode()
        if st.sheetPresent && (st.hasEmailField || st.hasPasswordField) { sheetSeen = true; break }
        Thread.sleep(forTimeInterval: 1.0)
        sheetIter += 1
        if sheetIter % 3 == 0 {
            let st = peekScanXcodeWindows()
            if st.sheetPresent && (st.hasEmailField || st.hasPasswordField) { sheetSeen = true; break }
        }
    }
    guard sheetSeen else {
        log("ACCOUNT RECOVERY: sign-in sheet did not appear")
        peekLogTree("sheet-missing")
        return false
    }

    // 4. Apple ID. Focus the field, clear whatever is there (a retry
    // must never append a second copy of the address), type, then poll
    // for the exact value: a single immediate read can catch the field
    // before the keystrokes land or read a stale window.
    var emailOK = false
    for _ in 1...2 {
        _ = peekActionOnMatch("AXPress", match: "Email or Phone")
        Thread.sleep(forTimeInterval: 0.5)
        if !peekFreshSheetState().emailValue.isEmpty {
            _ = peekPress(["cmd+a"])
            _ = peekPress(["Delete"])
            Thread.sleep(forTimeInterval: 0.3)
        }
        peekType(kAppleID, what: "Apple ID")
        for _ in 1...5 {
            Thread.sleep(forTimeInterval: 1.0)
            if peekFreshSheetState().emailValue == kAppleID { emailOK = true; break }
        }
        if emailOK { break }
    }
    guard emailOK else {
        log("ACCOUNT RECOVERY: could not enter the Apple ID (value never landed)")
        return false
    }
    log("ACCOUNT RECOVERY: Apple ID entered")

    // Advance to the password step (two-step sheet). Poll for the
    // password field; the step change is slow and variable.
    _ = peekPress(["Return"])
    var pwSeen = false
    let pwDeadline = Date().addingTimeInterval(210)
    while Date() < pwDeadline {
        if peekSeeXcode().hasPasswordField { pwSeen = true; break }
        Thread.sleep(forTimeInterval: 10)
    }
    guard pwSeen else {
        log("ACCOUNT RECOVERY: password step did not appear")
        return false
    }

    // 5. Password. One character at a time with bullet-count proof (see
    // peekTypePasswordSlowly). If Apple already shows the locked /
    // retrieval screen, stop before typing anything.
    if peekFreshSheetState().accountLocked {
        log("ACCOUNT RECOVERY: FAILED -- Apple shows the account locked / password-retrieval screen; not typing")
        return false
    }
    guard peekTypePasswordSlowly(password) else {
        log("ACCOUNT RECOVERY: FAILED -- password did not fully register")
        return false
    }

    // 6. Submit via the sheet's Next button (Return does not submit the
    // password sheet). Then verify the sheet actually advanced off the
    // password step instead of assuming the press worked.
    if !peekPressNextInSheet() { _ = peekPress(["Return"]) }
    log("ACCOUNT RECOVERY: credentials submitted; waiting for the result")
    var advanced = false
    let advDeadline = Date().addingTimeInterval(20)
    while Date() < advDeadline {
        let st = peekFreshSheetState()
        if st.accountLocked {
            log("ACCOUNT RECOVERY: FAILED -- Apple rejected the password (account retrieval required)")
            return false
        }
        if !st.hasPasswordField { advanced = true; break }
        Thread.sleep(forTimeInterval: 2)
    }
    guard advanced else {
        log("ACCOUNT RECOVERY: FAILED -- sheet did not advance off the password step")
        return false
    }

    // 7. Terms sheet, if Apple shows one.
    Thread.sleep(forTimeInterval: 3)
    if peekFreshSheetState().hasAgreeButton {
        if peekActionOnMatch("AXPress", match: "Agree") {
            log("ACCOUNT RECOVERY: accepted a terms sheet")
            Thread.sleep(forTimeInterval: 2)
        }
    }

    // 8. Two-factor sheet, if it appears.
    var saw2FA = false
    let tfaDeadline = Date().addingTimeInterval(60)
    while Date() < tfaDeadline {
        if peekFreshSheetState().hasVerificationSheet { saw2FA = true; break }
        Thread.sleep(forTimeInterval: 2.0)
    }
    if saw2FA {
        log("ACCOUNT RECOVERY: 2FA sheet appeared; fetching the code")
        var code = peekabooVerificationCode()
        if code == nil {
            code = getVerificationCodeFromSystemSettings()
        }
        if code == nil {
            notify(title: "iOSAutoSigner needs a verification code",
                   message: "Xcode sign-in needs a 6-digit verification code that could not be fetched automatically.",
                   reason: "2fa-needed")
            code = waitForManualCode(timeout: 600)
        }
        guard let code = code else {
            log("ACCOUNT RECOVERY: no 2FA code obtained")
            return false
        }
        launchApp("Xcode")
        Thread.sleep(forTimeInterval: 1.0)
        peekType(code, what: "verification code")
        Thread.sleep(forTimeInterval: 0.5)
        if !peekActionOnMatch("AXPress", match: "Continue") {
            _ = peekActionOnMatch("AXPress", match: "Verify")
        }
        _ = peekPress(["Return"])
        log("ACCOUNT RECOVERY: verification code submitted")
    } else {
        log("ACCOUNT RECOVERY: no 2FA sheet appeared (signed straight through, or an error sheet)")
    }

    // 9. Verify the account is back (definitive check: the account list).
    Thread.sleep(forTimeInterval: 3)
    if accountPresent() {
        log("ACCOUNT RECOVERY: SUCCESS — \(kAppleID) is back in Xcode")
        return true
    }
    log("ACCOUNT RECOVERY: FAILED — account still missing after sign-in")
    return false
}


// MARK: - Build / install pipeline

func appendRawToLog(_ data: Data) {
    guard !data.isEmpty else { return }
    let dir = (kLogPath as NSString).deletingLastPathComponent
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    if FileManager.default.fileExists(atPath: kLogPath) {
        if let fh = try? FileHandle(forWritingTo: URL(fileURLWithPath: kLogPath)) {
            defer { try? fh.close() }
            do { try fh.seekToEnd(); try fh.write(contentsOf: data) } catch { /* best effort */ }
        }
    } else {
        try? data.write(to: URL(fileURLWithPath: kLogPath), options: [.atomic])
    }
    FileHandle.standardError.write(data)
}

/// Development team ID. The authoritative source is the last built
/// app's embedded provisioning profile: its TeamIdentifier is the team
/// that actually worked. Next best is a team provisioning profile Xcode
/// downloaded for this app: same team, minted by the account. The
/// codesigning identity's parenthetical is not a source: it names a
/// different team for this account, and Xcode rejects it ("No Account
/// for Team"). The profile is only an oracle here (it may be expired);
/// -allowProvisioningUpdates mints a fresh one at build time.
func developmentTeamID(for app: AppConfig) -> String? {
    let profilePath = (app.projectDir as NSString).appendingPathComponent(app.appBundleRel + "/embedded.mobileprovision")
    if FileManager.default.fileExists(atPath: profilePath) {
        let (code, out, _, _) = runCaptured("/usr/bin/security", ["cms", "-D", "-i", profilePath], timeout: 30)
        if code == 0, let keyRange = out.range(of: "<key>TeamIdentifier</key>") {
            let tail = out[keyRange.upperBound...]
            if let s1 = tail.range(of: "<string>"), let s2 = tail[s1.upperBound...].range(of: "</string>") {
                let id = String(tail[s1.upperBound..<s2.lowerBound])
                if !id.isEmpty { return id }
            }
        }
    }
    return downloadedTeamProfileID(profileNames: app.profileNames)
}

/// TeamIdentifier of the newest downloaded team provisioning profile for
/// one of the given profile names, or nil when Xcode never downloaded one.
func downloadedTeamProfileID(profileNames: [String]) -> String? {
    let dir = kHome + "/Library/Developer/Xcode/UserData/Provisioning Profiles"
    guard let files = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return nil }
    var best: (id: String, expiry: Date)? = nil
    for file in files where file.hasSuffix(".mobileprovision") {
        let path = (dir as NSString).appendingPathComponent(file)
        let (code, out, _, _) = runCaptured("/usr/bin/security", ["cms", "-D", "-i", path], timeout: 30)
        guard code == 0,
              profileNames.contains(where: { out.contains("<string>\($0)</string>") }) else { continue }
        guard let keyRange = out.range(of: "<key>TeamIdentifier</key>") else { continue }
        let tail = out[keyRange.upperBound...]
        guard let s1 = tail.range(of: "<string>"), let s2 = tail[s1.upperBound...].range(of: "</string>") else { continue }
        let id = String(tail[s1.upperBound..<s2.lowerBound])
        guard !id.isEmpty else { continue }
        var expiry = Date.distantPast
        if let dRange = out.range(of: "<key>ExpirationDate</key>") {
            let dTail = out[dRange.upperBound...]
            if let d1 = dTail.range(of: "<date>"), let d2 = dTail[d1.upperBound...].range(of: "</date>"),
               let parsed = ISO8601DateFormatter().date(from: String(dTail[d1.upperBound..<d2.lowerBound])) {
                expiry = parsed
            }
        }
        if best == nil || expiry > best!.expiry { best = (id, expiry) }
    }
    return best?.id
}

// MARK: - Terminal-window build

/// The build runs in a GUI Terminal window, not as a direct child of this
/// helper: a process the launchd agent spawns cannot see the Xcode account
/// or the keychain, so xcodebuild fails there with "No Account for Team"
/// and "No profiles". A Terminal.app child's shell is in the GUI session,
/// where the same command succeeds. The window is titled so the helper can
/// find and close it afterwards.
let kTerminalBuildTitle = "iOSAutoSigner build"

enum TerminalBuildResult {
    case built(exitCode: Int32)
    case windowFailed(String)
    case timedOut
}

private func shellEscape(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

func termBuildPaths(tag: String) -> (script: String, log: String, exit: String) {
    let dir = NSTemporaryDirectory()
    return (dir + "ios-autosigner-termbuild-\(tag).sh",
            dir + "ios-autosigner-termbuild-\(tag).log",
            dir + "ios-autosigner-termbuild-\(tag).exit")
}

/// Run the xcodebuild argv in a fresh Terminal window and wait for the exit
/// status file. The window is opened with osascript `do script`, which
/// works from any caller chain; the script file carries the full command
/// so nothing is typed. A missing sign of life (no log, no exit file)
/// within the grace period means the window never ran the script, which
/// is reported as a window failure, not a build failure.
func runBuildInTerminalWindow(args: [String], paths: (script: String, log: String, exit: String), projectDir: String, timeout: TimeInterval) -> TerminalBuildResult {
    let script = """
        #!/bin/bash
        printf '\\033]0;\(kTerminalBuildTitle)\\007'
        cd \(shellEscape(projectDir))
        /usr/bin/xcrun \(args.map(shellEscape).joined(separator: " ")) > \(shellEscape(paths.log)) 2>&1
        echo $? > \(shellEscape(paths.exit))
        export BUILD_TTY=$(tty)
        ( sleep 2; /usr/bin/osascript -e 'tell application "Terminal"' -e 'repeat with w in windows' -e 'repeat with t in tabs of w' -e 'if tty of t is (system attribute "BUILD_TTY") then close w' -e 'end repeat' -e 'end repeat' -e 'end tell' ) >/dev/null 2>&1 &
        """
    do {
        try script.write(toFile: paths.script, atomically: true, encoding: .utf8)
    } catch {
        return .windowFailed("could not write the build script: \(error)")
    }
    let doScript = "tell application \"Terminal\" to do script \"bash \(appleScriptEscape(paths.script)); exit\""
    let (code, _, err, _) = runCaptured("/usr/bin/osascript", ["-e", doScript], timeout: 60)
    guard code == 0 else {
        return .windowFailed("osascript could not open the Terminal window (exit \(code)): \(err.trimmingCharacters(in: .whitespacesAndNewlines))")
    }
    let graceDeadline = Date().addingTimeInterval(120)
    let deadline = Date().addingTimeInterval(timeout)
    let fm = FileManager.default
    while Date() < deadline {
        if let exitText = try? String(contentsOfFile: paths.exit, encoding: .utf8),
           let exitCode = Int32(exitText.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return .built(exitCode: exitCode)
        }
        if Date() > graceDeadline, !fm.fileExists(atPath: paths.log), !fm.fileExists(atPath: paths.exit) {
            return .windowFailed("no build output after 120s — the Terminal window did not run the script")
        }
        Thread.sleep(forTimeInterval: 5)
    }
    return .timedOut
}

/// Position of the titled build window, from `peekaboo window list`.
func findTerminalBuildWindow() -> (x: Int, y: Int)? {
    let (code, out, _) = peekabooRun(["window", "list", "--app", "Terminal"], timeout: 60)
    guard code == 0 else { return nil }
    var pendingTitle: String? = nil
    for rawLine in out.components(separatedBy: "\n") {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("["), let first = line.firstIndex(of: "\""), let last = line.lastIndex(of: "\""), first < last {
            pendingTitle = String(line[line.index(after: first)..<last])
            continue
        }
        if line.hasPrefix("Position: ("), pendingTitle?.contains(kTerminalBuildTitle) == true {
            let digits = line.filter { $0.isNumber || $0 == "," || $0 == "-" }
            let parts = digits.split(separator: ",").compactMap { Int($0) }
            if parts.count == 2 { return (parts[0], parts[1]) }
        }
        if line.hasPrefix("Size:") || line.hasPrefix("Observation:") { pendingTitle = nil }
    }
    return nil
}

/// Close the titled build window with a click on its close button.
/// AppleScript `close` does not take effect on windows a foreign chain
/// opened with `do script`; the click does. Best effort: a leftover
/// window is untidy but harmless, and the outcome is logged.
func closeTerminalBuildWindow() {
    let (peekOK, peekDetail) = peekabooAvailable()
    guard peekOK else {
        log("BUILD WINDOW: Peekaboo unavailable (\(peekDetail)) — cannot close the build window")
        return
    }
    for _ in 0..<3 {
        guard let pos = findTerminalBuildWindow() else {
            log("BUILD WINDOW: no window titled \"\(kTerminalBuildTitle)\" left open")
            return
        }
        let (code, out, err) = peekabooRun(["click", "--at", "\(pos.x + 20),\(pos.y + 14)", "--global", "--foreground"], timeout: 60)
        guard code == 0 else {
            log("BUILD WINDOW: cleanup click failed (exit \(code)): \((out + err).trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))")
            return
        }
        Thread.sleep(forTimeInterval: 2)
    }
    log("BUILD WINDOW: the titled window is still open after 3 cleanup clicks; leaving it")
}


/// Move this app's downloaded provisioning profiles aside before building.
/// Xcode reuses an unexpired downloaded profile instead of minting a fresh
/// 7-day one, so a day-5 refresh builds a bundle whose profile still dies
/// on day 7 (observed in production). Archiving the matching profiles makes
/// -allowProvisioningUpdates mint a new one. The installed app on the phone
/// is unaffected; archived copies stay for forensics.
func archiveDownloadedProfiles(app: AppConfig) {
    let dir = kHome + "/Library/Developer/Xcode/UserData/Provisioning Profiles"
    guard let files = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return }
    let archiveDir = dir + "/autosigner-archive"
    var moved = 0
    for file in files where file.hasSuffix(".mobileprovision") {
        let path = (dir as NSString).appendingPathComponent(file)
        let (code, out, _, _) = runCaptured("/usr/bin/security", ["cms", "-D", "-i", path], timeout: 30)
        guard code == 0 else { continue }
        let nameMatch = app.profileNames.contains(where: { out.contains("<string>\($0)</string>") })
        let bundleMatch = out.contains(".\(app.bundleId)</string>")
        guard nameMatch || bundleMatch else { continue }
        try? FileManager.default.createDirectory(atPath: archiveDir, withIntermediateDirectories: true)
        let stamp = Int(Date().timeIntervalSince1970)
        let dest = archiveDir + "/\(stamp)-\(app.id)-\(file)"
        do {
            try FileManager.default.moveItem(atPath: path, toPath: dest)
            moved += 1
        } catch {
            log("PROFILE: [\(app.id)] could not archive \(file): \(error)")
        }
    }
    if moved > 0 {
        log("PROFILE: [\(app.id)] archived \(moved) downloaded profile(s) so the build mints a fresh one")
    }
}

/// Close leftover titled build windows. The click-based cleanup could not
/// keep up and 241 windows accumulated by 2026-12-20, slowing every
/// AppleScript call to Terminal. Closing by title in one script, from the
/// same GUI chain that opened them, is the self-healing path; it runs
/// under the UI lock, so no build window is ever closed mid-build.
func closeStaleBuildWindows() {
    let script = """
    tell application "Terminal"
        set targets to windows whose name contains "\(kTerminalBuildTitle)"
        set n to count targets
        repeat with w in targets
            try
                close w
            end try
        end repeat
        return n
    end tell
    """
    let (code, out, err, timedOut) = runCaptured("/usr/bin/osascript", ["-e", script], timeout: 120)
    if timedOut || code != 0 {
        log("BUILD WINDOW: stale-window cleanup failed (exit \(code)\(timedOut ? ", timed out" : "")): \(err.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))")
        return
    }
    let n = out.trimmingCharacters(in: .whitespacesAndNewlines)
    if n != "0" && !n.isEmpty {
        log("BUILD WINDOW: requested close of \(n) leftover build window(s)")
    }
}

func runBuild(app: AppConfig) -> Bool {
    var args = ["xcodebuild", "-project", app.xcodeproj, "-scheme", app.scheme,
                "-configuration", "Release", "-destination", app.destination,
                "-derivedDataPath", app.derivedDataDir, "-allowProvisioningUpdates"]
    args += app.extraBuildSettings
    // The project file lost its development team when the Xcode account
    // vanished; automatic signing needs it as a build-setting override.
    // Skip the oracle when the config already pins the team.
    if !app.extraBuildSettings.contains(where: { $0.hasPrefix("DEVELOPMENT_TEAM=") }) {
        if let team = developmentTeamID(for: app) {
            args.append("DEVELOPMENT_TEAM=\(team)")
        } else {
            log("BUILD: [\(app.id)] could not determine the development team; building without a team override")
        }
    }
    args.append("build")
    guard let uiLock = UILock.acquire(holder: "ios-autosigner", wait: 600) else {
        log("BUILD: [\(app.id)] UI lock busy — another program is driving the GUI; will retry next tick")
        return false
    }
    defer { uiLock.release() }
    uiLock.startHeartbeat()
    closeStaleBuildWindows()
    archiveDownloadedProfiles(app: app)
    let tag = "\(Int(Date().timeIntervalSince1970))-\(ProcessInfo.processInfo.processIdentifier)-\(app.id)"
    let paths = termBuildPaths(tag: tag)
    let result = runBuildInTerminalWindow(args: args, paths: paths, projectDir: app.projectDir, timeout: 1800)
    if let data = try? Data(contentsOf: URL(fileURLWithPath: paths.log)) {
        appendRawToLog(data)
        if let text = String(data: data, encoding: .utf8),
           text.contains("No Accounts") || text.contains("No profiles") {
            log("BUILD: output mentions missing accounts/profiles")
        }
    }
    for path in [paths.script, paths.log, paths.exit] {
        try? FileManager.default.removeItem(atPath: path)
    }
    switch result {
    case .built(let code):
        closeStaleBuildWindows()
        if code != 0 {
            log("BUILD FAILED [\(app.id)] (xcodebuild exit \(code)); will retry next tick")
            return false
        }
        log("BUILD: [\(app.id)] xcodebuild succeeded")
        return true
    case .windowFailed(let why):
        closeStaleBuildWindows()
        log("BUILD WINDOW FAILED [\(app.id)] (\(why)); will retry next tick")
        return false
    case .timedOut:
        log("BUILD WINDOW TIMEOUT [\(app.id)]: no exit status after 1800s; the Terminal window was left open; will retry next tick")
        return false
    }
}

func runInstall(appPath: String, app: AppConfig) -> Bool {
    let tmp = NSTemporaryDirectory() + "ios-autosigner-install-\(Int(Date().timeIntervalSince1970))-\(app.id).log"
    let args = ["devicectl", "device", "install", "app", "--device", app.deviceId, appPath]
    let (code, timedOut) = runToFile("/usr/bin/xcrun", args, cwd: app.projectDir, outputPath: tmp, timeout: 600)
    if let data = try? Data(contentsOf: URL(fileURLWithPath: tmp)) {
        appendRawToLog(data)
    }
    try? FileManager.default.removeItem(atPath: tmp)
    if timedOut {
        log("INSTALL FAILED [\(app.id)]: timed out after 600s; will retry next tick")
        return false
    }
    if code != 0 {
        log("INSTALL FAILED [\(app.id)] (devicectl exit \(code)); will retry next tick")
        return false
    }
    log("INSTALL: [\(app.id)] devicectl install succeeded")
    return true
}

/// Build only, for verifying the Terminal-window path while the phone is
/// away: no phone check, no install, no state change. Exit 0 when the
/// build succeeds and the built profile is readable.
func buildOnlyCommand(app: AppConfig) -> Int32 {
    log("build-only: [\(app.id)] building in a Terminal window (no phone check, no install, no state change)")
    guard acquireLock() else {
        log("build-only: another run is already in progress (lock held)")
        print("build-only: another run is already in progress")
        return 1
    }
    defer { releaseLock() }
    if accountPresent() {
        log("build-only: Xcode account present")
    } else {
        log("build-only: Xcode account missing in defaults (the build will show whether the Terminal chain sees it)")
    }
    guard runBuild(app: app) else {
        print("build-only: BUILD FAILED (see the log)")
        return 1
    }
    let appPath = app.projectDir + "/" + app.appBundleRel
    guard FileManager.default.fileExists(atPath: appPath), let expiry = profileExpiry(of: appPath) else {
        print("build-only: build succeeded but the built profile is unreadable")
        return 1
    }
    let daysOut = expiry.timeIntervalSinceNow / 86400
    print("build-only: BUILD OK; built profile expires \(isoString(expiry)) (\(String(format: "%.1f", daysOut)) days out)")
    return 0
}

/// Manual account-only recovery (no phone/build/install). For testing the
/// recovery path while the phone is away, and for one-off repairs.
/// Exit 0 if the account is present afterwards.
func recoverCommand() -> Int32 {
    log("recover: checking the Xcode account")
    if accountPresent() {
        print("Xcode account is present")
        return 0
    }
    log("recover: account is missing; running recovery (Peekaboo driving)")
    if recoverAccount() {
        print("Xcode account recovered")
        return 0
    }
    print("Xcode account recovery FAILED (see the log)")
    return 1
}

/// Snapshot an app's source tree before an automatic rebuild. Best
/// effort only: a failed snapshot is logged and the build still runs.
func snapshotAppSource(_ app: AppConfig) {
    guard let src = app.backupSourceDir, let prefix = app.backupPrefix else { return }
    let df = DateFormatter()
    df.dateFormat = "yyyyMMdd-HHmmss"
    let dest = "/tmp/\(prefix)-\(df.string(from: Date())).tar.gz"
    let parent = (src as NSString).deletingLastPathComponent
    let base = (src as NSString).lastPathComponent
    var args = ["czf", dest, "-C", parent]
    if !app.derivedDataDir.hasPrefix("/") {
        args += ["--exclude", "\(base)/\(app.derivedDataDir)"]
    }
    args.append(base)
    let (code, _, err, _) = runCaptured("/usr/bin/tar", args, timeout: 300)
    guard code == 0 else {
        log("backup: [\(app.id)] snapshot FAILED (tar exit \(code)): \(err.trimmingCharacters(in: .whitespacesAndNewlines))")
        return
    }
    log("backup: [\(app.id)] snapshot at \(dest)")
    let keep = app.backupKeepLatest ?? 3
    if let files = try? FileManager.default.contentsOfDirectory(atPath: "/tmp") {
        let snaps = files.filter { $0.hasPrefix(prefix + "-") && $0.hasSuffix(".tar.gz") }.sorted()
        if snaps.count > keep {
            for old in snaps.dropLast(keep) {
                try? FileManager.default.removeItem(atPath: "/tmp/" + old)
            }
        }
    }
}

/// One pipeline run over the selected apps. Returns 0 when every due app
/// succeeded (or nothing was due), 1 when any due app failed.
func runPipeline(force: Bool, dryRun: Bool, noRecover: Bool, forceRecovery: Bool = false, apps selected: [AppConfig]) -> Int32 {
    defer { closeOwnTerminalWindowIfRequested() }
    guard acquireLock() else {
        log("tick: another run is already in progress (lock held); exiting")
        return 0
    }
    defer { releaseLock() }
    defer { quitXcodeIfOpened() }

    let now = Date()
    struct Plan { var app: AppConfig; var state: [String: Any]; var ageDays: Double?; var inWindow: Bool; var ageLabel: String }
    var plans: [Plan] = []
    for app in selected {
        var state = loadState(for: app)
        state["last_check_epoch"] = now.timeIntervalSince1970
        state["last_check_iso"] = isoString(now)
        let lastSuccess = state["last_success_epoch"] as? Double ?? 0
        let ageDays: Double? = lastSuccess > 0 ? (now.timeIntervalSince1970 - lastSuccess) / 86400 : nil
        let inWindow: Bool
        let ageLabel: String
        if force {
            inWindow = true
            ageLabel = "forced"
        } else if let age = ageDays, age < Double(app.windowDays) {
            inWindow = false
            ageLabel = "age=\(String(format: "%.1f", age))d"
        } else if ageDays == nil {
            inWindow = true
            ageLabel = "no-state"
        } else if ageDays! >= Double(kProfileTTLDays) {
            inWindow = true
            ageLabel = "EXPIRED age=\(String(format: "%.1f", ageDays!))d"
        } else {
            inWindow = true
            ageLabel = "age=\(String(format: "%.1f", ageDays!))d"
        }
        saveState(state, for: app)
        plans.append(Plan(app: app, state: state, ageDays: ageDays, inWindow: inWindow, ageLabel: ageLabel))
    }
    let due = plans.filter { $0.inWindow }
    if due.isEmpty {
        for plan in plans {
            log("tick: [\(plan.app.id)] profile fresh (\(plan.ageLabel) < \(plan.app.windowDays)d) — skipping")
        }
        return 0
    }
    for plan in due {
        log("tick: [\(plan.app.id)] in window (\(plan.ageLabel))\(force ? " [forced]" : "")\(dryRun ? " [DRY RUN]" : "") — starting pipeline")
    }
    if dryRun {
        log("DRY RUN: would now check the phone, check/recover the Xcode account, build, install, verify the profile")
        return 0
    }

    // Phones home? Per due app device: an absent phone skips only its
    // own apps, never blocks the other phone's refresh.
    var reachable: [Plan] = []
    var deviceCache: [String: (Bool, String)] = [:]
    for plan in due {
        let deviceId = plan.app.deviceId
        if deviceCache[deviceId] == nil { deviceCache[deviceId] = phoneAvailable(deviceId: deviceId) }
        let (ok, detail) = deviceCache[deviceId]!
        if ok {
            reachable.append(plan)
        } else {
            log("tick: [\(plan.app.id)] in-window but \(plan.app.deviceName) not available (\(detail)); will retry next tick")
        }
    }
    if reachable.isEmpty { return 0 }
    for (deviceId, result) in deviceCache where result.0 {
        log("phone available [\(deviceId)]: \(result.1)")
    }

    // Xcode account present? If not, recover it. (once for all due apps)
    if !accountPresent() {
        log("Xcode account is missing — recovery needed")
        if noRecover {
            log("no-recover flag set — skipping GUI recovery")
            notify(title: "iOSAutoSigner: Xcode account is missing",
                   message: "Xcode lost the account; automatic recovery was skipped by a test switch. Sign in to Xcode manually once.",
                   reason: "account-missing")
            return 1
        }
        var shared = loadSharedState()
        let lastAttempt = shared["last_recovery_attempt_epoch"] as? Double ?? 0
        if !forceRecovery && now.timeIntervalSince1970 - lastAttempt < kRecoveryCooldownSeconds {
            log("recovery attempted \(Int(now.timeIntervalSince1970 - lastAttempt))s ago; cooling down, will retry next tick")
            return 1
        }
        shared["last_recovery_attempt_epoch"] = now.timeIntervalSince1970
        saveSharedState(shared)
        if !recoverAccount() {
            log("account recovery FAILED; will retry next tick")
            return 1
        }
        log("account recovery succeeded")
    } else {
        log("Xcode account present")
    }

    var anyFailed = false
    for plan in reachable {
        let app = plan.app
        var state = plan.state
        snapshotAppSource(app)

        // Build.
        guard runBuild(app: app) else { anyFailed = true; continue }

        // Verify the built bundle and its profile. A stale (reused) profile is
        // the exact failure the old script missed .
        let appPath = app.projectDir + "/" + app.appBundleRel
        guard FileManager.default.fileExists(atPath: appPath) else {
            log("ERROR: [\(app.id)] app bundle missing at \(appPath)")
            anyFailed = true
            continue
        }
        guard var expiry = profileExpiry(of: appPath) else {
            log("ERROR: [\(app.id)] cannot read the built profile expiry")
            anyFailed = true
            continue
        }
        var daysOut = expiry.timeIntervalSinceNow / 86400
        log("built profile [\(app.id)] expires \(isoString(expiry)) (\(String(format: "%.1f", daysOut)) days out)")
        if daysOut < 6 {
            log("WARNING: [\(app.id)] built profile is stale (\(String(format: "%.1f", daysOut))d out) — clean-rebuilding once")
            try? FileManager.default.removeItem(atPath: app.projectDir + "/" + app.derivedDataDir)
            guard runBuild(app: app) else { anyFailed = true; continue }
            guard let expiry2 = profileExpiry(of: appPath) else {
                log("ERROR: [\(app.id)] cannot read the profile expiry after clean rebuild")
                anyFailed = true
                continue
            }
            expiry = expiry2
            daysOut = expiry.timeIntervalSinceNow / 86400
            log("after clean rebuild, profile [\(app.id)] expires \(isoString(expiry)) (\(String(format: "%.1f", daysOut)) days out)")
            if daysOut < 6 {
                log("ERROR: [\(app.id)] profile still stale after clean rebuild; will retry next tick")
                anyFailed = true
                continue
            }
        }

        // Install over the existing app (data preserved).
        guard runInstall(appPath: appPath, app: app) else { anyFailed = true; continue }

        // Success.
        state["last_success_epoch"] = now.timeIntervalSince1970
        state["last_success_iso"] = isoString(now)
        state["device_id"] = app.deviceId
        state["last_profile_expiry_iso"] = isoString(expiry)
        saveState(state, for: app)
        log("SUCCESS: [\(app.id)] install refreshed; new profile expires \(isoString(expiry)); next window opens in \(app.windowDays) days")

    }
    return anyFailed ? 1 : 0
}

// MARK: - Subcommands

func statusCommand(apps: [AppConfig]) -> Int32 {
    let account = accountPresent()
    let (axOK, axDetail) = axAvailable()
    let keychain = keychainItemPresent()
    let (phoneOK, phoneDetail) = phoneAvailable()
    let (peekOK, peekDetail) = peekabooAvailable()
    print("""
    iOSAutoSigner status
      Xcode account:       \(account ? "PRESENT (\(kAppleID))" : "MISSING")
      Accessibility:       \(axOK ? "granted" : "NOT GRANTED (\(axDetail))")
      Peekaboo:            \(peekOK ? "available (\(peekDetail))" : "UNAVAILABLE (\(peekDetail))")
      Keychain password:   \(keychain ? "present" : "MISSING (run scripts/setup.sh)")
      iPhone:              \(phoneOK ? "available" : "not available") — \(phoneDetail)
    """)
    for app in apps {
        let state = loadState(for: app)
        let lastSuccess = state["last_success_epoch"] as? Double ?? 0
        let ageStr: String
        if lastSuccess > 0 {
            let age = (Date().timeIntervalSince1970 - lastSuccess) / 86400
            ageStr = String(format: "%.1f days (last success %@)", age, state["last_success_iso"] as? String ?? "")
        } else {
            ageStr = "no-state (never succeeded / no record)"
        }
        let appPath = app.projectDir + "/" + app.appBundleRel
        var profileStr = "no local build yet"
        if let exp = profileExpiry(of: appPath) {
            profileStr = "\(isoString(exp)) (\(String(format: "%.1f", exp.timeIntervalSinceNow / 86400)) days out)"
        }
        print("  \(app.displayName) (\(app.id)) on \(app.deviceName):")
        print("    Profile age:         \(ageStr)")
        print("    Local built profile: \(profileStr)")
        print("    Last success:        \(state["last_success_iso"] as? String ?? "none")")
    }
    print("  Watch agent:         \(agentLoaded(kWatchLabel) ? "loaded" : "NOT LOADED")")
    print("  Refresh-now agent:   \(agentLoaded(kRefreshNowLabel) ? "loaded" : "NOT LOADED")")
    print("  Log:                 \(kLogPath)")
    return 0
}

func checkCommand() -> Int32 {
    if accountPresent() {
        print("account: PRESENT (\(kAppleID))")
        return 0
    }
    print("account: MISSING (\(kAppleID) not in Xcode)")
    return 1
}

func probeCommand(apps: [AppConfig]) -> Int32 {
    print("iOSAutoSigner probe")
    let (axOK, axDetail) = axAvailable()
    print("  Accessibility: \(axOK ? "available" : "UNAVAILABLE — \(axDetail)")")
    print("  Xcode account: \(accountPresent() ? "present" : "MISSING")")
    print("  Keychain item: \(keychainItemPresent() ? "present" : "missing")")
    let (phoneOK, phoneDetail) = phoneAvailable()
    print("  iPhone: \(phoneOK ? "available" : "not available") — \(phoneDetail)")
    for app in apps {
        let appPath = app.projectDir + "/" + app.appBundleRel
        if let exp = profileExpiry(of: appPath) {
            print("  \(app.displayName) local built profile expiry: \(isoString(exp))")
        } else {
            print("  \(app.displayName) local built profile: unreadable (no build yet or no profile)")
        }
    }
    if axOK {
        let systemWide = AXUIElementCreateSystemWide()
        if let focused = axCopyElement(systemWide, kAXFocusedApplicationAttribute),
           let pidNum = axCopy(focused, "AXPID") as? NSNumber {
            print("  Frontmost app pid: \(pidNum.int32Value)")
            for w in axWindows(of: focused) {
                print("    window: '\(axTitle(w))' role=\(axRole(w))")
            }
        } else {
            print("  (could not determine the frontmost app)")
        }
    }
    return 0
}

func usage() {
    print("""
    iOSAutoSigner — autonomous Xcode account recovery + re-sign/reinstall for the apps in apps.json.
    Usage:
      ios-autosigner status [app]                  Show account / phone / profile / agent status (all apps, or one)
      ios-autosigner check                         Exit 0 if the Xcode account is present, else 1
      ios-autosigner build-only [app]              Build in a Terminal window only: no phone check, no install, no state change
      ios-autosigner watch [--dry-run] [--no-recover] [--force] [--force-recovery] [app]
                                                   One periodic tick (windowed unless --force)
      ios-autosigner recover                         Recover the Xcode account only (no phone/build/install)
      ios-autosigner refresh-now [--dry-run] [--no-recover] [app]
                                                   Full pipeline now, ignoring the window
      ios-autosigner probe [app]                   Diagnostics (AX, account, phone, keychain, profile)
      ios-autosigner notify-test                   Post a test macOS notification (GUI session only)
      ios-autosigner help
    Apps come from \(kAppsConfigPath); adding an app there needs no code change or rebuild.
    """)
}

// MARK: - Main

let appConfigs = loadAppConfigs()

let args = Array(CommandLine.arguments.dropFirst())
let cmd = args.first ?? "help"
let rest = Array(args.dropFirst())
let flags = Set(rest)
let dryRun = flags.contains("--dry-run")
let noRecover = flags.contains("--no-recover")
let force = flags.contains("--force")
let forceRecovery = flags.contains("--force-recovery")
let appArg = rest.first(where: { !$0.hasPrefix("--") })

func resolveApps() -> [AppConfig]? {
    guard let id = appArg else { return appConfigs }
    guard let match = appConfigs.first(where: { $0.id == id }) else {
        print("unknown app: \(id) (known: \(appConfigs.map(\.id).joined(separator: ", ")))")
        return nil
    }
    return [match]
}

var exitCode: Int32 = 0
switch cmd {
case "status":
    if let apps = resolveApps() { exitCode = statusCommand(apps: apps) } else { exitCode = 2 }
case "check":
    exitCode = checkCommand()
case "build-only":
    if let apps = resolveApps(), let app = apps.first { exitCode = buildOnlyCommand(app: app) } else { exitCode = 2 }
case "watch":
    log("tick: watch started (dryRun=\(dryRun) noRecover=\(noRecover) force=\(force))")
    if let apps = resolveApps() { exitCode = runPipeline(force: force, dryRun: dryRun, noRecover: noRecover, forceRecovery: forceRecovery, apps: apps) } else { exitCode = 2 }
case "recover":
    exitCode = recoverCommand()
case "refresh-now":
    log("refresh-now started (dryRun=\(dryRun) noRecover=\(noRecover))")
    if let apps = resolveApps() { exitCode = runPipeline(force: true, dryRun: dryRun, noRecover: noRecover, forceRecovery: forceRecovery, apps: apps) } else { exitCode = 2 }
case "probe":
    if let apps = resolveApps() { exitCode = probeCommand(apps: apps) } else { exitCode = 2 }
case "notify-test":
    // Diagnostic only: post a test macOS notification (GUI session) and log it.
    notify(title: "iOSAutoSigner test",
           message: "Notifications are working. (Test only — no action needed.)",
           reason: "test-\(Int(Date().timeIntervalSince1970))")
    print("test notification requested (see the log for the result)")
case "help", "--help", "-h":
    usage()
default:
    print("unknown command: \(cmd)\n")
    usage()
    exitCode = 2
}
exit(exitCode)
