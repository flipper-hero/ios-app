import AppIntents
import Foundation
import Observation
import FlipperKit
import AgentKit

struct ChatEntry: Identifiable {
    enum Kind { case user, assistant, tool, error }
    enum ToolStatus { case running, ok, error, denied, blocked }
    let id = UUID()
    var kind: Kind
    var text: String
    var tool = ""
    var status = ToolStatus.ok
    var output = ""
    var image: Data?
    var expandedByDefault = false
}

struct PendingApproval: Identifiable {
    let id = UUID()
    let request: ApprovalRequest
    fileprivate let continuation: CheckedContinuation<Bool, Never>?
}

/// Thread-safe snapshot of the approval flags for the executor, which runs off the main actor.
final class PolicyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = false
    private var asksAfterUntrusted = true
    private var autoApproveMedium = false
    private var engagement = EngagementState.inactive
    func set(enabled: Bool, asksAfterUntrusted: Bool, autoApproveMedium: Bool, engagement: EngagementState) {
        lock.withLock {
            self.enabled = enabled
            self.asksAfterUntrusted = asksAfterUntrusted
            self.autoApproveMedium = autoApproveMedium
            self.engagement = engagement
        }
    }
    var snapshot: (enabled: Bool, asksAfterUntrusted: Bool, autoApproveMedium: Bool, engagement: EngagementState) {
        lock.withLock { (enabled, asksAfterUntrusted, autoApproveMedium, engagement) }
    }
}

struct ShortcutGate: ApprovalGate {
    let confirm: @Sendable (ApprovalRequest) async -> Bool
    func decide(_ request: ApprovalRequest) async -> Bool { await confirm(request) }
}

final class UIApprovalGate: ApprovalGate, @unchecked Sendable {
    private let present: @Sendable (ApprovalRequest, CheckedContinuation<Bool, Never>) -> Void
    init(present: @escaping @Sendable (ApprovalRequest, CheckedContinuation<Bool, Never>) -> Void) { self.present = present }
    func decide(_ request: ApprovalRequest) async -> Bool {
        await withCheckedContinuation { present(request, $0) }
    }
}

/// Forwards PM5 agent calls to whichever PM5 client is currently connected.
final class LivePM5Box: PM5Controlling, @unchecked Sendable {
    private let lock = NSLock()
    private var current: PM5Client?

    func set(_ client: PM5Client?) {
        lock.withLock { current = client }
    }

    func run(_ operation: PM5Operation) async throws -> String {
        guard let client = lock.withLock({ current }) else {
            throw PM5Error.notConnected
        }
        return try await client.run(operation)
    }
}

/// Forwards Flipper agent calls to the currently connected RPC client, or throws `.notConnected`.
final class LiveFlipperBox: FlipperControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var current: FlipperRPCClient?

    func set(_ client: FlipperRPCClient?) {
        lock.withLock { current = client }
    }

    private func live() throws -> FlipperRPCClient {
        guard let client = lock.withLock({ current }) else {
            throw FlipperError.notConnected
        }
        return client
    }

    func deviceInfo() async throws -> [String: String] { try await live().deviceInfo() }
    func powerInfo() async throws -> [String: String] { try await live().powerInfo() }
    func storageInfo(path: String) async throws -> FlipperStorageInfo { try await live().storageInfo(path: path) }
    func list(path: String) async throws -> [FlipperDirEntry] { try await live().list(path: path) }
    func stat(path: String) async throws -> FlipperDirEntry { try await live().stat(path: path) }
    func read(path: String, maxBytes: Int) async throws -> Data { try await live().read(path: path, maxBytes: maxBytes) }
    func write(path: String, data: Data) async throws { try await live().write(path: path, data: data) }
    func makeDirectory(path: String) async throws { try await live().makeDirectory(path: path) }
    func delete(path: String, recursive: Bool) async throws { try await live().delete(path: path, recursive: recursive) }
    func rename(from: String, to: String) async throws { try await live().rename(from: from, to: to) }
    func startApp(name: String, args: String) async throws { try await live().startApp(name: name, args: args) }
    func transmitOnce(_ app: FlipperApp, path: String, button: String, hold: Duration) async throws {
        try await live().transmitOnce(app, path: path, button: button, hold: hold)
    }
    func emulate(_ app: FlipperApp, path: String) async throws { try await live().emulate(app, path: path) }
    func loadBadKeyboardScript(path: String) async throws { try await live().loadBadKeyboardScript(path: path) }
    func exitApp() async throws { try await live().exitApp() }
    func playAlert() async throws { try await live().playAlert() }
    func setDeviceName(_ name: String) async throws { try await live().setDeviceName(name) }
    func customDeviceName() async throws -> String? { try await live().customDeviceName() }
    func captureScreen(timeout: Duration) async throws -> FlipperScreenFrame { try await live().captureScreen(timeout: timeout) }
    func press(_ key: FlipperKey, long: Bool) async throws { try await live().press(key, long: long) }
#if !FLIPPERHERO_STORE
    func marauder(_ operation: MarauderOperation) async throws -> String { try await live().marauder(operation) }
    func gpioSetMode(pin: FlipperGPIOPin, output: Bool, pullUp: Bool?) async throws {
        try await live().gpioSetMode(pin: pin, output: output, pullUp: pullUp)
    }
    func gpioRead(pin: FlipperGPIOPin) async throws -> Bool { try await live().gpioRead(pin: pin) }
    func gpioWrite(pin: FlipperGPIOPin, level: Bool) async throws { try await live().gpioWrite(pin: pin, level: level) }
    func rawRPC(jsonRequest: String) async throws -> String { try await live().rawRPC(jsonRequest: jsonRequest) }
#endif
}

@MainActor @Observable
final class PM5Controller {
    enum Connection: Equatable {
        case idle, scanning, connecting(String), connected(String), failed(String)
    }

    enum TransportKind: Equatable {
        case ble, tcp
        #if !FLIPPERHERO_STORE
        case flipperBridge
        #endif
    }

    static let lastHostKey = "pm5LastTCPHost"
    var connection: Connection = .idle
    var devices: [DiscoveredPM5] = []
    var bluetooth: BLEStatus = .unknown
    var info: PM5Info?
    var lastTune: PM5AntennaTuning?
    var lastCard: PM5Iso14aCard?
    var lastCardNotice: String?
    var activeAction: String?
    var statusError: String?
    var hostDraft: String
    let box = LivePM5Box()

    private let defaults: UserDefaults
    private var ble: PM5BLE?
    private(set) var client: PM5Client?
    private(set) var transportKind: TransportKind?
    private var isConnecting = false
    private var devicesTask: Task<Void, Never>?
    private var statusTask: Task<Void, Never>?
    private var closedTask: Task<Void, Never>?

    init(defaults: UserDefaults) {
        self.defaults = defaults
        self.hostDraft = defaults.string(forKey: Self.lastHostKey) ?? ""
    }

    var isConnected: Bool {
        if case .connected = connection { true } else { false }
    }

    var isScanning: Bool {
        if case .scanning = connection { true } else { false }
    }

    var isBusy: Bool { activeAction != nil }
    #if !FLIPPERHERO_STORE
    var viaFlipper: Bool { transportKind == .flipperBridge }
    #else
    var viaFlipper: Bool { false }
    #endif

    func startScan() {
        let ble = self.ble ?? PM5BLE()
        if self.ble == nil {
            self.ble = ble
            devicesTask?.cancel()
            devicesTask = Task { [weak self] in
                for await list in ble.devices { self?.devices = list }
            }
            statusTask?.cancel()
            statusTask = Task { [weak self] in
                for await state in ble.status { self?.bluetooth = state }
            }
        }
        if !isConnected { connection = .scanning }
        ble.startScan()
    }

    func stopScan() {
        ble?.stopScan()
        if isScanning { connection = .idle }
    }

    func connect(_ device: DiscoveredPM5) async {
        guard let ble, !isConnecting else { return }
        isConnecting = true
        defer { isConnecting = false }
        statusError = nil
        connection = .connecting(device.name)
        do {
            let transport = try await ble.connect(to: device.id)
            try await attach(transport: transport, label: device.name, transportKind: .ble)
        } catch {
            AppLog.error("pm5 ble connect failed: \(error)")
            connection = .failed("\(error)")
        }
    }

    func connectTCP(host: String) async {
        guard !isConnecting else { return }
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isConnecting = true
        defer { isConnecting = false }
        statusError = nil
        hostDraft = trimmed
        defaults.set(trimmed, forKey: Self.lastHostKey)
        connection = .connecting(trimmed)
        do {
            let transport = try await PM5TCPTransport.connect(target: trimmed)
            try await attach(transport: transport, label: trimmed, transportKind: .tcp)
        } catch {
            AppLog.error("pm5 tcp connect failed: \(error)")
            connection = .failed("\(error)")
        }
    }

    #if !FLIPPERHERO_STORE
    func connectViaFlipper(rpc: FlipperRPCClient, flipperName: String) async {
        guard !isConnecting else { return }
        isConnecting = true
        defer { isConnecting = false }
        statusError = nil
        let label = "\(flipperName) (\(String(localized: "Flipper Bridge")))"
        connection = .connecting(label)
        do {
            let transport = try await PM5FlipperTransport.connect(flipper: rpc)
            try await attach(transport: transport, label: label, transportKind: .flipperBridge)
        } catch {
            AppLog.error("pm5 flipper bridge connect failed: \(error)")
            connection = .failed("\(error)")
        }
    }

    func disconnectIfViaFlipper() async {
        guard viaFlipper, isConnected else { return }
        await disconnect()
    }
    #endif

    private func attach(transport: FlipperTransport, label: String, transportKind: TransportKind) async throws {
        await client?.stop()
        let pm5Client = PM5Client(transport: transport, useCRC: true)
        await pm5Client.start()
        do {
            _ = try await pm5Client.ping(Data("HELO".utf8))
        } catch {
            await pm5Client.stop()
            throw error
        }
        self.client = pm5Client
        self.transportKind = transportKind
        lastTune = nil
        lastCard = nil
        lastCardNotice = nil
        box.set(pm5Client)
        closedTask?.cancel()
        closedTask = Task { [weak self] in
            for await _ in pm5Client.closed { self?.connectionLost() }
        }
        connection = .connected(label)
        await refreshStatus()
    }

    func disconnect() async {
        closedTask?.cancel()
        closedTask = nil
        await client?.stop()
        ble?.disconnect()
        client = nil
        transportKind = nil
        lastTune = nil
        lastCard = nil
        lastCardNotice = nil
        activeAction = nil
        box.set(nil)
        info = nil
        statusError = nil
        connection = .idle
    }

    private func connectionLost() {
        guard isConnected else { return }
        closedTask?.cancel()
        closedTask = nil
        client = nil
        transportKind = nil
        lastTune = nil
        lastCard = nil
        lastCardNotice = nil
        activeAction = nil
        box.set(nil)
        info = nil
        connection = .failed(String(localized: "Proxmark 5 connection was lost"))
    }

    func refreshStatus() async {
        guard let client else { return }
        statusError = nil
        do {
            info = try await client.info()
        } catch {
            statusError = "\(error)"
        }
    }

    func runTune() async {
        guard let client, !isBusy else { return }
        activeAction = String(localized: "Measuring antennas...")
        defer { activeAction = nil }
        statusError = nil
        do {
            lastTune = try await client.tune()
        } catch {
            statusError = "\(error)"
        }
    }

    func readHF14A() async {
        guard let client, !isBusy else { return }
        activeAction = String(localized: "Reading card...")
        defer { activeAction = nil }
        statusError = nil
        do {
            let card = try await client.hf14aRead()
            lastCard = card
            lastCardNotice = card == nil ? String(localized: "No ISO 14443-A tag found") : nil
        } catch {
            statusError = "\(error)"
        }
    }

    func alert() async {
        guard let client, !isBusy else { return }
        statusError = nil
        do {
            _ = try await client.run(.alert)
        } catch {
            statusError = "\(error)"
        }
    }

    #if DEBUG
    func loadDemoPM5() {
        connection = .connected("Proxmark 5")
        #if !FLIPPERHERO_STORE
        transportKind = .flipperBridge
        #else
        transportKind = .ble
        #endif
        info = .demoSample
        lastTune = .demoSample
        lastCard = nil
        lastCardNotice = nil
        activeAction = nil
        statusError = nil
    }
    #endif
}

@MainActor @Observable
final class AppModel {
    /// One model for the whole process, so Siri and Shortcuts drive the same connection as the UI.
    static let shared = AppModel()

    enum Connection: Equatable {
        case idle, scanning, connecting(String), connected(String), failed(String)
    }

    nonisolated static let autoApproveKey = "autoApproveMedium"
    nonisolated static let autoConnectKey = "autoConnect"
    nonisolated static let usageAnalyticsKey = "usageAnalytics"
    let defaults: UserDefaults
    private(set) var isDemo: Bool
    private(set) var usageAnalyticsEnabled: Bool
    private let usageAnalytics: RybbitUsageAnalytics
    private var analyticsLaunched = false

    func setUsageAnalytics(_ enabled: Bool) {
        usageAnalyticsEnabled = enabled
        defaults.set(enabled, forKey: Self.usageAnalyticsKey)
        Task {
            await usageAnalytics.setEnabled(enabled)
            if enabled {
                await trackUsageEvent(.app_open)
                await trackUsageScreen()
            }
        }
    }

    func trackAppOpen() {
        guard !analyticsLaunched else { return }
        analyticsLaunched = true
        Task { await trackUsageEvent(.app_open) }
    }

    func trackUsageScreen() async {
        #if !DEBUG
        guard RybbitUsageAnalytics.Screen.allCases.indices.contains(selectedTab) else { return }
        await usageAnalytics.screen(RybbitUsageAnalytics.Screen.allCases[selectedTab])
        #endif
    }

    private func trackUsageEvent(_ event: RybbitUsageAnalytics.Event) async {
        #if !DEBUG
        await usageAnalytics.event(event)
        #endif
    }
    nonisolated static let speakRepliesKey = "speakReplies"
    nonisolated static let knownDevicesKey = "knownFlipperIDs"
    nonisolated static let lastDeviceKey = "lastFlipperID"
    nonisolated static let lastDeviceNameKey = "lastFlipperName"
    nonisolated static let lastHardwareUIDKey = "lastFlipperUID"

    var connection: Connection = .idle
    var selectedTab = AppModel.initialTab
    var devices: [DiscoveredFlipper] = []
    var bluetooth: BLEStatus = .unknown
    var deviceInfo: [String: String] = [:]
    var power: [String: String] = [:]
    var storage: FlipperStorageInfo?
    var statusError: String?
    var firmware: FirmwareStatus?
    let firmwareUpdate = FirmwareUpdateController()
    var renameError: String?
    var chat: [ChatEntry] = []
    var isBusy = false
    var pendingApproval: PendingApproval?
    var auditRecords: [AuditRecord] = []

    let speaker = Speaker()
    private let liveActivities = LiveActivityController()
    let pm5: PM5Controller
    let liveFlipperBox = LiveFlipperBox()

    #if !FLIPPERHERO_STORE
    func connectPM5ViaFlipper() async {
        guard let rpc = client, isConnected else { return }
        let name = deviceInfo["hardware_name"] ?? lastDeviceName ?? "Flipper"
        await pm5.connectViaFlipper(rpc: rpc, flipperName: name)
    }
    #endif

    private nonisolated static var demoModeAtLaunch: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["FH_DEMO"] == "1"
        #else
        false
        #endif
    }

    private nonisolated static func makeDefaults(demo: Bool) -> UserDefaults {
        guard demo else { return .standard }
        let suite = "dev.2342.FlipperAgent.demo"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    init(demo: Bool = AppModel.demoModeAtLaunch) {
        let store = Self.makeDefaults(demo: demo)
        self.isDemo = demo
        self.defaults = store
        let analyticsEnabled = store.bool(forKey: Self.usageAnalyticsKey)
        self.usageAnalyticsEnabled = analyticsEnabled
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        #if FLIPPERHERO_STORE
        let edition = "store"
        #else
        let edition = "full"
        #endif
        self.usageAnalytics = RybbitUsageAnalytics(siteID: "60", version: version, edition: edition, enabled: analyticsEnabled)
        self.speakReplies = store.bool(forKey: Self.speakRepliesKey)
        self.autoApproveMedium = store.bool(forKey: Self.autoApproveKey)
        self.autoConnect = store.object(forKey: Self.autoConnectKey) as? Bool ?? true
        self.aiProvider = AIProvider(rawValue: store.string(forKey: AISettings.providerKey) ?? "") ?? .openrouter
        let auditURL: URL
        let profileDir: URL
        if demo {
            auditURL = FileManager.default.temporaryDirectory.appending(path: "fh-demo-audit.jsonl")
            try? FileManager.default.removeItem(at: auditURL)
            profileDir = FileManager.default.temporaryDirectory.appending(path: "fh-demo-profiles")
            try? FileManager.default.removeItem(at: profileDir)
        } else {
            auditURL = URL.applicationSupportDirectory.appending(path: "audit.jsonl")
            profileDir = URL.applicationSupportDirectory.appending(path: "profiles")
        }
        self.audit = FileAuditLog(url: auditURL)
        self.profileStore = DeviceProfileStore(directory: profileDir)
        self.pm5 = PM5Controller(defaults: store)
        syncPolicy()
        if !demo { liveActivities.endStale() }
        firmwareUpdate.onChange = { [weak self] state, text in
            guard let self else { return }
            liveActivities.firmwareUpdateChanged(state, text: text, device: deviceDisplayName)
        }
    }

    private static var initialTab: Int {
        #if DEBUG
        Int(ProcessInfo.processInfo.environment["FH_TAB"] ?? "") ?? 0
        #else
        0
        #endif
    }

    var deviceDisplayName: String {
        switch connection {
        case .connected(let name), .connecting(let name): name
        default: lastDeviceName ?? String(localized: "Your Flipper")
        }
    }
    private(set) var speakReplies: Bool
    private(set) var autoApproveMedium: Bool
    private(set) var autoConnect: Bool

    func setSpeakReplies(_ enabled: Bool) {
        speakReplies = enabled
        defaults.set(enabled, forKey: Self.speakRepliesKey)
        if !enabled { speaker.stop() }
    }

    func setAutoApproveMedium(_ enabled: Bool) {
        autoApproveMedium = enabled
        defaults.set(enabled, forKey: Self.autoApproveKey)
        syncPolicy()
    }

    func setAutoConnect(_ enabled: Bool) {
        autoConnect = enabled
        defaults.set(enabled, forKey: Self.autoConnectKey)
    }

    var aiProvider: AIProvider
    private var aiSettingsRevision = 0
    var aiSettings: AISettings {
        _ = aiSettingsRevision
        return AISettings.load(aiProvider, defaults: defaults)
    }
    var currentModel: String { aiSettings.model }
    func selectProvider(_ provider: AIProvider) {
        aiProvider = provider
        defaults.set(provider.rawValue, forKey: AISettings.providerKey)
        aiSettingsRevision += 1
        session = nil
        retiredSession = nil
        // An agent preference change finishes the current turn on the old session.
        if !isBusy { newChat() }
    }
    func applyAISettings(_ settings: AISettings) {
        settings.persist(defaults: defaults)
        aiProvider = settings.provider
        aiSettingsRevision += 1
        session = nil
        retiredSession = nil
        if !isBusy { newChat() }
    }

    var settingsSnapshot: AppSettingsSnapshot {
        AppSettingsSnapshot(
            yolo: yolo, yoloAsksAfterReading: yoloAsksAfterUntrusted,
            autoApproveMedium: autoApproveMedium,
            readAloud: speakReplies,
            autoConnect: autoConnect,
            model: currentModel, apiKeyStored: hasAPIKey && !isDemo,
            provider: aiProvider.rawValue, apiBaseURL: aiSettings.baseURL,
            engagementActive: engagement.active,
            engagementSummary: engagement.active ? engagement.profile.summary : "off",
            usageAnalytics: usageAnalyticsEnabled
        )
    }

    /// Session-only on purpose: never persisted, so a restart always returns to safe defaults.
    var yolo = false { didSet { syncPolicy() } }
    var yoloAsksAfterUntrusted = true { didSet { syncPolicy() } }
    var engagement = EngagementState.inactive { didSet { syncPolicy() } }
    private let policyBox = PolicyBox()
    private func syncPolicy() {
        policyBox.set(enabled: yolo, asksAfterUntrusted: yoloAsksAfterUntrusted,
                     autoApproveMedium: autoApproveMedium, engagement: engagement)
    }

    /// Applies arming from either the arm dialog (audited) or an approved agent request
    /// (already audited by the executor). Disarming is always free.
    /// The store edition keeps this inert: nothing in it can arm.
    func applyEngagement(_ state: EngagementState, audit: Bool) {
        guard state != engagement else { return }
        engagement = state
#if !FLIPPERHERO_STORE
        if audit {
            let invocation = ToolInvocation.setEngagementMode(enabled: state.active, profile: state.profile)
            let risk = RiskAssessor.assess(invocation)
            Task { await self.audit.record(.init(
                tool: invocation.toolName, summary: invocation.summary, risk: risk.level,
                decision: .approved, succeeded: true, detail: "from Settings")) }
        }
        if !isDemo || ProcessInfo.processInfo.environment["FH_DEMO_ACTIVITY"] == "1" {
            if state.active {
                liveActivities.engagementStarted(device: deviceDisplayName, note: state.profile.note)
            } else {
                liveActivities.engagementStopped()
            }
        }
        Task { await session?.updateEngagement(state) }
#endif
    }

    /// False after a manual disconnect, so the app does not fight the user within this session.
    private var autoConnectAllowed = true
    private var autoAttempts = 0
    private var connectingDeviceIsNew = false
    /// Set while the Flipper restarts on our request, so the drop is expected and we reconnect.
    private var rebootPending = false
    /// The previous session, kept so a reconnect continues the conversation instead of forgetting it.
    private var retiredSession: AgentSession?
    var nameChangePending = false
    private static let maxAutoAttempts = 3

    private var lastDeviceID: UUID? {
        defaults.string(forKey: Self.lastDeviceKey).flatMap(UUID.init(uuidString:))
    }
    var lastDeviceName: String? { defaults.string(forKey: Self.lastDeviceNameKey) }
    var autoConnectActive: Bool {
        autoConnectAllowed && lastDeviceID != nil && autoConnect
    }

    private(set) var client: FlipperRPCClient? {
        didSet {
            liveFlipperBox.set(client)
        }
    }
    private var ble: FlipperBLE?
    private var isConnecting = false
    private var session: AgentSession?
    private var sessionAISettings: AISettings?
    private var devicesTask: Task<Void, Never>?
    private var statusTask: Task<Void, Never>?
    private var closedTask: Task<Void, Never>?
    private var profileTask: Task<Void, Never>?
    private var sendTask: Task<Void, Never>?
    private let audit: FileAuditLog
    private let profileStore: DeviceProfileStore
    private(set) var profile: DeviceProfile?

    var isConnected: Bool { if case .connected = connection { true } else { false } }
    var canChat: Bool { isConnected || pm5.isConnected }

    /// Devices we have connected to before. Used to show the pairing hint only when it is useful.
    private var knownDevices: Set<String> {
        get { Set(defaults.stringArray(forKey: Self.knownDevicesKey) ?? []) }
        set { defaults.set(Array(newValue), forKey: Self.knownDevicesKey) }
    }

    func isKnown(_ device: DiscoveredFlipper) -> Bool { knownDevices.contains(device.id.uuidString) }

    /// True while connecting to a Flipper this phone has not paired with yet.
    var isPairingNewDevice: Bool {
        guard case .connecting = connection else { return false }
        return connectingDeviceIsNew
    }

    /// Battery as a single line, tolerating firmware that names the keys differently.
    var batterySummary: String? {
        // The firmware sends underscore keys over RPC; the dotted form appears in other paths.
        let level = power["charge_level"] ?? power["charge.level"]
        guard let level, !level.isEmpty else { return nil }
        let state = power["charge_state"] ?? power["charge.state"]
        if let state, !state.isEmpty, state != "discharging" {
            let label = switch state {
            case "charging": String(localized: "charging")
            case "charged": String(localized: "charged")
            default: state
            }
            return "\(level) % (\(label))"
        }
        return "\(level) %"
    }

    // MARK: Bluetooth

    /// Called once at app launch: look for the last Flipper if auto-connect applies.
    func start() {
        if autoConnectActive { startScan() }
    }

    private func autoConnectIfFound(in list: [DiscoveredFlipper]) {
        guard autoConnectActive || rebootPending, autoAttempts < Self.maxAutoAttempts, let id = lastDeviceID,
              let device = list.first(where: { $0.id == id }) else { return }
        switch connection {
        case .idle, .scanning, .failed: break
        case .connecting, .connected: return
        }
        autoAttempts += 1
        AppLog.info("auto-connecting to \(device.name) (attempt \(autoAttempts))")
        connection = .connecting(device.name)
        Task { await connect(device, manual: false) }
    }

    func startScan() {
        let ble = self.ble ?? FlipperBLE()
        if self.ble == nil {
            self.ble = ble
            devicesTask?.cancel()
            devicesTask = Task { [weak self] in
                for await list in ble.devices {
                    self?.devices = list
                    self?.autoConnectIfFound(in: list)
                }
            }
            statusTask?.cancel()
            statusTask = Task { [weak self] in
                for await status in ble.status { self?.bluetooth = status }
            }
        }
        if !isConnected { connection = .scanning }
        ble.startScan()
    }

    func stopScan() {
        ble?.stopScan()
        if connection == .scanning { connection = .idle }
    }

    func connect(_ device: DiscoveredFlipper, manual: Bool = true) async {
        guard let ble, !isConnecting else { return }
        isConnecting = true
        defer { isConnecting = false }
        if manual {
            autoConnectAllowed = true
            autoAttempts = 0
        }
        connectingDeviceIsNew = !isKnown(device)
        connection = .connecting(device.name)
        do {
            let transport = try await ble.connect(to: device.id)
            let client = FlipperRPCClient(transport: transport)
            await client.start()
            try await client.ping()
            self.client = client
            closedTask?.cancel()
            closedTask = Task { [weak self] in
                for await _ in client.closed { self?.connectionLost() }
            }
            connection = .connected(device.name)
            autoAttempts = 0
            defaults.set(device.id.uuidString, forKey: Self.lastDeviceKey)
            defaults.set(device.name, forKey: Self.lastDeviceNameKey)
            knownDevices.insert(device.id.uuidString)
            connectingDeviceIsNew = false
            if rebootPending { nameChangePending = false }
            rebootPending = false
            await refreshStatus()
        } catch {
            AppLog.error("connect failed: \(error)")
            connection = .failed("\(error)")
            startScan()
        }
    }

    func disconnect() async {
        autoConnectAllowed = false
        cancelChat()
        closedTask?.cancel()
        closedTask = nil
        profileTask?.cancel()
        profileTask = nil
        liveActivities.emulationStopped()
        applyEngagement(.inactive, audit: false)
        #if !FLIPPERHERO_STORE
        await pm5.disconnectIfViaFlipper()
        #endif
        await client?.stop()
        ble?.disconnect()
        client = nil
        retiredSession = session ?? retiredSession
        session = nil
        deviceInfo = [:]
        power = [:]
        storage = nil
        firmware = nil
        profile = nil
        statusError = nil
        renameError = nil
        connection = .idle
    }

    private func connectionLost() {
        guard isConnected else { return }
        cancelChat()
        closedTask?.cancel()
        closedTask = nil
        profileTask?.cancel()
        profileTask = nil
        liveActivities.emulationStopped()
        applyEngagement(.inactive, audit: false)
        client = nil
        retiredSession = session ?? retiredSession
        session = nil
        if rebootPending {
            connection = .failed(String(localized: "The Flipper is restarting, reconnecting..."))
            autoAttempts = 0
        } else {
            connection = .failed(String(localized: "Connection to the Flipper was lost"))
        }
        if autoConnectActive || rebootPending { startScan() }
    }

    func startFirmwareUpdate() throws -> String {
        guard let client else { throw FlipperError.notConnected }
        guard let distribution = firmware?.distribution
                ?? FirmwareCatalog.identify(fork: deviceInfo["firmware_origin_fork"], version: deviceInfo["firmware_version"]) else {
            throw FirmwareUpdateError.noPackage(String(localized: "this firmware (unknown distribution)"))
        }
        return try firmwareUpdate.start(client: client, distribution: distribution) { [weak self] in
            // The link drops when the Flipper enters the updater; treat it like any restart we asked for.
            self?.rebootPending = true
        }
    }

    /// Restarts the Flipper and reconnects once it is back, even if auto-connect is off.
    func restartFlipper() async throws {
        guard let client else { throw FlipperError.notConnected }
        rebootPending = true
        AppLog.info("restarting the Flipper")
        try await client.reboot()
    }

    func refreshStatus() async {
        guard let client else { return }
        statusError = nil
        do {
            deviceInfo = try await client.deviceInfo()
            power = try await client.powerInfo()
            AppLog.debug("power keys: \(power.keys.sorted())")
            storage = try await client.storageInfo(path: "/ext")
        } catch {
            // Keep whatever we had and say why it is stale instead of showing a silent dash.
            statusError = "\(error)"
            AppLog.error("refreshStatus failed: \(error)")
        }
        await loadProfile()
        await checkFirmware()
        firmwareUpdate.deviceReconnected(firmwareVersion: deviceInfo["firmware_version"])
    }

    private func checkFirmware() async {
        let fork = deviceInfo["firmware_origin_fork"]
        let version = deviceInfo["firmware_version"]
        firmware = await FirmwareUpdateChecker().status(fork: fork, version: version)
    }

    /// Writes the new name to the SD card. The Flipper picks it up on its next restart.
    func rename(to name: String) async {
        guard let client else { return }
        renameError = nil
        do {
            try await client.setDeviceName(name)
            nameChangePending = true
            await rescanDevice()
        } catch {
            renameError = "\(error)"
        }
    }

    /// Shows the cached inventory straight away, then refreshes it in the background.
    private func loadProfile() async {
        guard let client else { return }
        let uid = deviceInfo["hardware_uid"] ?? ""
        defaults.set(uid, forKey: Self.lastHardwareUIDKey)
        if profile == nil, let cached = await profileStore.cached(uid: uid) { profile = cached }
        profileTask?.cancel()
        profileTask = Task { [weak self, profileStore, client] in
            let fresh = await profileStore.build(from: client)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.client === client else { return }
                self.profile = fresh
                Task { await self.session?.updateProfile(fresh) }
            }
            // Lets Siri offer the saved cards and signals by name.
            FlipperHeroShortcuts.updateAppShortcutParameters()
        }
    }

    func rescanDevice() async {
        guard let client else { return }
        profile = await profileStore.build(from: client)
        if let profile { await session?.updateProfile(profile) }
    }

    // MARK: Approval

    func resolveApproval(_ approved: Bool) {
        guard let pending = pendingApproval else { return }
        pendingApproval = nil
        pending.continuation?.resume(returning: approved)
    }

    func denyPendingApproval() { resolveApproval(false) }

    // MARK: Agent

    var hasAPIKey: Bool {
        _ = aiSettingsRevision
        return isDemo || !(KeychainStore.read(aiProvider.rawValue) ?? "").isEmpty
    }

    func cancelChat() {
        sendTask?.cancel()
        sendTask = nil
        denyPendingApproval()
        isBusy = false
    }

    func newChat() {
        cancelChat()
        session = nil
        retiredSession = nil
        chat = []
    }

    private func ensureSession() async throws -> AgentSession {
        if let session, sessionAISettings == aiSettings { return session }
        let changedProvider = sessionAISettings?.provider != nil && sessionAISettings?.provider != aiProvider
        if changedProvider { retiredSession = nil }
        guard !isDemo else { throw ProviderError.missingKey }
        guard canChat else { throw FlipperError.notConnected }
        guard let key = KeychainStore.read(aiProvider.rawValue), !key.isEmpty else { throw ProviderError.missingKey }
        let model = currentModel
        let gate = UIApprovalGate { [weak self] request, continuation in
            Task { @MainActor in
                guard let self else { continuation.resume(returning: false); return }
                self.pendingApproval?.continuation?.resume(returning: false)
                self.pendingApproval = PendingApproval(request: request, continuation: continuation)
            }
        }
        guard !model.isEmpty else { throw ProviderError.missingModel }
        let llm = try aiSettings.api(key: key).client(model: model)
        let executor = makeExecutor(flipper: liveFlipperBox, gate: gate, forge: PayloadForge(llm: llm))
        let carried = await retiredSession?.messages ?? []
        retiredSession = nil
        let created = AgentSession(llm: llm, executor: executor, profile: profile, history: carried,
                                   engagement: engagement)
        Task { await executor.setProfileRefreshHandler { [weak self] fresh in
            Task { @MainActor in
                self?.profile = fresh
                await self?.session?.updateProfile(fresh)
            }
        } }
        session = created
        sessionAISettings = aiSettings
        return created
    }

    private func makeExecutor(flipper: FlipperControlling, gate: ApprovalGate, forge: PayloadForge?,
                              approvedAs: AuditRecord.Decision = .approved) -> ToolExecutor {
        ToolExecutor(
            flipper: flipper, pm5: pm5.box, gate: gate, audit: audit, forge: forge, profileStore: profileStore,
            fapHub: FapHubClient(), gitHub: GitHubClient(),
            appControls: AppControlsBridge(model: self), firmwareChecker: FirmwareUpdateChecker(),
            settings: { [policyBox] in
                let flags = policyBox.snapshot
                return ApprovalSettings(
                    autoApproveMedium: flags.autoApproveMedium,
                    yolo: flags.enabled, yoloAsksAfterUntrusted: flags.asksAfterUntrusted,
                    engagement: flags.engagement
                )
            },
            approvedAs: approvedAs
        )
    }

    func send(_ text: String, images: [Data] = []) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !images.isEmpty, !isBusy else { return }
        chat.append(ChatEntry(kind: .user, text: trimmed.isEmpty ? String(localized: "(photo)") : trimmed, image: images.first))
        isBusy = true
        let activeTask = Task {
            do {
                let session = try await ensureSession()
                let answer = try await session.send(trimmed, images: images) { [weak self] event in
                    Task { @MainActor in self?.apply(event) }
                }
                chat.append(ChatEntry(kind: .assistant, text: answer))
                await trackUsageEvent(.agent_completed)
                if speakReplies { speaker.speak(answer) }
            } catch is CancellationError {
                // User cancelled or disconnected intentionally.
            } catch {
                chat.append(ChatEntry(kind: .error, text: "\(error)"))
                await trackUsageEvent(.agent_failed)
            }
        }
        sendTask = activeTask
        await activeTask.value
        if sendTask == activeTask { sendTask = nil }
        isBusy = false
    }

    private func apply(_ event: AgentEvent) {
        switch event {
        case .toolStarted(let name, let summary):
            chat.append(ChatEntry(kind: .tool, text: summary, tool: name, status: .running))
        case .toolFinished(let name, _, let arguments, let result):
            noteToolOutcome(name: name, arguments: arguments, result: result)
            guard let i = chat.lastIndex(where: { $0.kind == .tool && $0.tool == name && $0.status == .running }) else { return }
            chat[i].status = switch result.kind {
            case .ok: .ok
            case .error: .error
            case .denied: .denied
            case .blocked: .blocked
            }
            chat[i].output = Self.preview(result.content)
        }
    }

    private static let emulationTools = [
        "emulate_nfc": String(localized: "NFC card"),
        "emulate_rfid": String(localized: "125 kHz tag"),
        "emulate_ibutton": String(localized: "iButton key"),
    ]

    /// Keeps the Live Activity in step with what runs on the Flipper, whoever started it.
    private func noteToolOutcome(name: String, arguments: String, result: ToolResult) {
        if let kind = Self.emulationTools[name], result.kind == .ok {
            let args = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any]
            let path = args?["path"] as? String ?? ""
            let file = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            liveActivities.emulationStarted(device: deviceDisplayName, title: String(localized: "Emulating \(file)"), kind: kind)
        } else if name == "stop_app" {
            liveActivities.emulationStopped()
        }
    }

    // MARK: Siri and Shortcuts

    /// Connects to the last Flipper if needed. Works from a background launch because a known
    /// Flipper is connected by identifier, without scanning.
    func ensureConnected(timeout: Duration = .seconds(20)) async throws {
        if isConnected { return }
        guard let id = lastDeviceID else { throw ShortcutError.noKnownFlipper }
        let deadline = ContinuousClock.now + timeout
        startScan()
        while bluetooth != .ready, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(200))
        }
        if case .connecting = connection {
            // Auto-connect is already on it.
        } else {
            autoConnectAllowed = true
            await connect(DiscoveredFlipper(id: id, name: lastDeviceName ?? "Flipper", rssi: 0), manual: false)
        }
        while !isConnected, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(250))
        }
        guard isConnected else { throw ShortcutError.unreachable(lastDeviceName ?? "Flipper") }
    }

    /// Runs one tool for Siri or Shortcuts through a fresh executor with the same policy as the chat.
    /// Approvals come from the system confirmation and are audited as `shortcut`.
    func runShortcut(tool: String, arguments: [String: String],
                     confirm: @escaping @Sendable (ApprovalRequest) async -> Bool) async -> ToolResult {
        guard let client else { return .error(String(localized: "Not connected to a Flipper.")) }
        let json = (try? JSONSerialization.data(withJSONObject: arguments))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let executor = makeExecutor(flipper: client, gate: ShortcutGate(confirm: confirm), forge: nil,
                                    approvedAs: .shortcut)
        let result = await executor.execute(ToolCall(id: UUID().uuidString, name: tool, arguments: json))
        noteToolOutcome(name: tool, arguments: json, result: result)
        return result
    }

    /// Sends a request to the agent as if typed in the chat and returns the answer.
    func ask(_ text: String) async throws -> String {
        selectedTab = 3
        guard !isBusy else { throw ShortcutError.busy }
        try await ensureConnected()
        let before = chat.count
        await send(text)
        guard chat.count > before, let last = chat.last else { throw ShortcutError.failed(String(localized: "The agent did not answer.")) }
        if last.kind == .error { throw ShortcutError.failed(last.text) }
        return last.text
    }

    func readBattery() async throws -> String {
        guard let client else { throw ShortcutError.noKnownFlipper }
        power = try await client.powerInfo()
        guard let summary = batterySummary else { throw ShortcutError.failed(String(localized: "The Flipper did not report its battery.")) }
        return summary
    }

    /// Files for Shortcut parameters: live from the Flipper when connected, otherwise from the
    /// last inventory, which only holds a sample of each folder.
    func savedFiles(in folders: [String]) async -> [String] {
        if let client {
            var paths: [String] = []
            for folder in folders {
                guard let entries = try? await client.list(path: folder) else { continue }
                paths += entries.filter { !$0.isDirectory }.map { FlipperPath.join(folder, $0.name) }
            }
            return paths
        }
        var known = profile
        if known == nil, let uid = defaults.string(forKey: Self.lastHardwareUIDKey) {
            known = await profileStore.cached(uid: uid)
        }
        return (known?.folders ?? []).filter { folders.contains($0.path) }.flatMap { folder in
            folder.samples.filter { !$0.hasSuffix("/") }.map { FlipperPath.join(folder.path, $0) }
        }
    }

    /// Strips the safety fences and shortens tool output for display.
    private static func preview(_ content: String) -> String {
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.hasPrefix("<<<") }
        let text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count > 700 ? String(text.prefix(700)) + "\n..." : text
    }

    #if DEBUG
    /// Seeds sample data so the UI can be reviewed in the simulator without a Flipper or API key.
    func loadDemo(withApproval: Bool) {
        isDemo = true
        connection = .connected("Laisear")
        deviceInfo = ["hardware_name": "Laisear", "firmware_origin_fork": "Momentum", "firmware_version": "mntm-012",
                      "firmware_commit": "d3f89dfe"]
        power = ["charge.level": "87"]
        firmware = FirmwareCatalog.identify(fork: "Momentum", version: "mntm-012").map {
            FirmwareStatus(distribution: $0, installedVersion: "mntm-012", latestRelease: "mntm-012", updateAvailable: false)
        }
        storage = FlipperStorageInfo(totalSpace: 31_000_000_000, freeSpace: 24_600_000_000)
        chat = [
            ChatEntry(kind: .user, text: "What is in the NFC folder on my SD card?"),
            ChatEntry(kind: .tool, text: "List /ext/nfc", tool: "list_directory", status: .ok,
                      output: "[dir] Transit\n[file] Hotel_Room_204.nfc (1204 bytes)\n[file] Office_Badge.nfc (1180 bytes)\n[file] Garage_Tag.nfc (996 bytes)"),
            ChatEntry(kind: .assistant, text: "**/ext/nfc** has 3 cards and a folder:\n\n- `Hotel_Room_204.nfc`\n- `Office_Badge.nfc`\n- `Garage_Tag.nfc`\n- folder `Transit`\n\nShould I look at one of them more closely?"),
            ChatEntry(kind: .user, text: "Create a backup folder, then delete Garage_Tag"),
            ChatEntry(kind: .tool, text: "Create folder /ext/backup", tool: "create_directory", status: .ok, output: "Created folder /ext/backup"),
            ChatEntry(kind: .tool, text: "Delete /ext/nfc/Garage_Tag.nfc", tool: "delete", status: .denied,
                      output: "The user denied this action."),
            ChatEntry(kind: .tool, text: "Write 40 bytes to /int/boot.cfg", tool: "write_file", status: .blocked,
                      output: "Blocked by safety policy: protected path (internal storage)."),
            ChatEntry(kind: .assistant, text: "`/ext/backup` is created. You declined the delete, so `Garage_Tag.nfc` is untouched."),
        ]
        if ProcessInfo.processInfo.environment["FH_DEMO_ACTIVITY"] == "1" {
            noteToolOutcome(name: "emulate_nfc", arguments: #"{"path":"/ext/nfc/Office_Badge.nfc"}"#,
                            result: .ok("Emulating"))
        }
        if ProcessInfo.processInfo.environment["FH_DEMO_PM5"] == "1" {
            pm5.loadDemoPM5()
            chat = [
                ChatEntry(kind: .user, text: "Check the Proxmark 5 antennas, read the card on the reader, and save it as Office_Badge.nfc on my Flipper"),
                ChatEntry(
                    kind: .tool,
                    text: "Measure PM5 antennas",
                    tool: "proxmark5",
                    status: .ok,
                    output: "LF 125 kHz: 22.62 V\nLF 134 kHz: 18.42 V\nLF peak: 22.62 V @ 125.00 kHz (ok)\nHF 13.56 MHz: 40.82 V (ok)",
                    expandedByDefault: true
                ),
                ChatEntry(
                    kind: .tool,
                    text: "Read ISO 14443-A tag on Proxmark 5",
                    tool: "proxmark5",
                    status: .ok,
                    output: "UID: 04 A3 2B 81 9C 5E 80\nATQA: 00 44\nSAK: 00"
                ),
                ChatEntry(
                    kind: .tool,
                    text: "Write 146 bytes to /ext/nfc/Office_Badge.nfc",
                    tool: "write_file",
                    status: .ok,
                    output: "Wrote 146 bytes to /ext/nfc/Office_Badge.nfc"
                ),
                ChatEntry(
                    kind: .assistant,
                    text: "Both antennas look healthy on **Proxmark 5** (LF 22.6 V at 125 kHz, HF 40.8 V).\n\nRead ISO 14443-A card (`04 A3 2B 81 9C 5E 80`, ATQA `00 44`, SAK `00`) and saved it to `/ext/nfc/Office_Badge.nfc` on **Laisear**. Want me to emulate it on the Flipper?"
                ),
            ]
        }
#if !FLIPPERHERO_STORE
        if ProcessInfo.processInfo.environment["FH_DEMO_ENGAGED"] == "1" {
            engagement = EngagementState(active: true,
                                         profile: EngagementProfile(note: "demo, authorized"),
                                         startedAt: .now)
        }
#endif
        if withApproval {
            let invocation = ToolInvocation.setYoloMode(true)
            let risk = RiskAssessor.assess(invocation)
            pendingApproval = PendingApproval(
                request: ApprovalRequest(tool: invocation.toolName, summary: invocation.summary, risk: risk.level,
                                         reasons: risk.reasons, isPermissionChange: invocation.requiresExplicitConsent),
                continuation: nil)
        }
    }
    #endif

    func loadAudit() async {
        auditRecords = await audit.load().reversed()
    }
}
