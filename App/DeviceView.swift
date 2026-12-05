import SwiftUI
import FlipperKit

struct DeviceView: View {
    @Environment(AppModel.self) private var model
    @State private var showRename = false
    @State private var renaming = ""
    @State private var confirmRestart = false
    @State private var confirmUpdate = false

    var body: some View {
        NavigationStack {
            List {
                statusSection
                if model.pm5.isConnected { pm5Section }
                if model.isConnected { infoSection } else { scanSection }
                if !model.pm5.isConnected { pm5Section }
            }
            .themedList()
            .brandedNavigation("Flipper")
            .confirmationDialog("Restart the Flipper?", isPresented: $confirmRestart, titleVisibility: .visible) {
                Button("Restart") {
                    Task {
                        do { try await model.restartFlipper() }
                        catch { model.statusError = "\(error)" }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Whatever runs on the Flipper stops. The app reconnects on its own.")
            }
            .confirmationDialog(model.firmware?.updateAvailable == false ? String(localized: "Reinstall firmware?") : String(localized: "Install firmware update?"),
                                isPresented: $confirmUpdate, titleVisibility: .visible) {
                Button(model.firmware?.updateAvailable == false ? String(localized: "Download and reinstall") : String(localized: "Download and install")) {
                    do { _ = try model.startFirmwareUpdate() }
                    catch { model.statusError = "\(error)" }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(updateIntro + String(localized: "About 12 MB go over Bluetooth, which takes 15 to 25 minutes. Keep the phone close and the app open; the battery needs 30% or a charger. The Flipper restarts and finishes on its own."))
            }
            .alert("Rename Flipper", isPresented: $showRename) {
                TextField("Name", text: $renaming).autocorrectionDisabled().textInputAutocapitalization(.never)
                Button("Cancel", role: .cancel) {}
                Button("Save") { Task { await model.rename(to: renaming) } }.disabled(renaming.isEmpty)
            } message: {
                Text("At most \(FlipperName.maxLength) characters: letters, digits, hyphen, underscore. It takes effect after the Flipper restarts.")
            }
            // The Flipper keeps at most 8 ASCII characters; trim as you type instead of failing on save.
            .onChange(of: renaming) { _, value in
                let asciiOnly = value.unicodeScalars.filter { scalar in
                    switch scalar.value {
                    case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x5F: true
                    default: false
                    }
                }
                let cleaned = String(String.UnicodeScalarView(asciiOnly).prefix(FlipperName.maxLength))
                if cleaned != value { renaming = cleaned }
            }
            .task { if !model.isConnected { model.startScan() } }
            .onDisappear {
                model.stopScan()
                model.pm5.stopScan()
            }
        }
    }

    @ViewBuilder private var statusSection: some View {
        Section {
            switch model.connection {
            case .idle, .scanning:
                Label(bluetoothText, systemImage: "dot.radiowaves.left.and.right")
            case .connecting(let name):
                VStack(alignment: .leading, spacing: 4) {
                    HStack { ProgressView(); Text("Connecting to \(name)...") }
                    if model.isPairingNewDevice {
                        Text("First time with this Flipper: confirm the same PIN on the phone and on the device.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            case .connected(let name):
                DeviceCard(name: model.deviceInfo["hardware_name"] ?? name)
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        }
    }

    private var bluetoothText: String {
        switch model.bluetooth {
        case .ready:
            model.autoConnectActive
                ? String(localized: "Looking for \(model.lastDeviceName ?? "Flipper")...")
                : String(localized: "Searching for Flippers...")
        case .poweredOff: String(localized: "Bluetooth is off")
        case .unauthorized: String(localized: "Bluetooth permission denied. Enable it in iOS Settings.")
        case .unsupported: String(localized: "Bluetooth is not supported")
        case .unknown: String(localized: "Starting Bluetooth...")
        }
    }

    private var scanSection: some View {
        Section("Nearby") {
            if model.devices.isEmpty {
                Text("No Flipper found yet. Turn Bluetooth on at the Flipper (Settings > Bluetooth) and keep it unlocked and close.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(model.devices) { device in
                Button {
                    Task { await model.connect(device) }
                } label: {
                    HStack {
                        Text(device.name)
                        if !model.isKnown(device) {
                            Text("new").font(.caption2).padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Theme.orange.opacity(0.25), in: .capsule)
                        }
                        Spacer()
                        Text("\(device.rssi) dBm").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    @ViewBuilder private var infoSection: some View {
        if let error = model.renameError {
            Section {
                Label("Rename failed: \(error)", systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(.orange)
            }
        }
        if let error = model.statusError {
            Section {
                Label("Could not read the status: \(error)", systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(.orange)
            }
        }
        Section("Device") {
            Button { renaming = model.deviceInfo["hardware_name"] ?? ""; showRename = true } label: {
                HStack {
                    Text("Name").foregroundStyle(.primary)
                    Spacer()
                    Text(model.deviceInfo["hardware_name"] ?? "-").foregroundStyle(.secondary)
                    Image(systemName: "pencil").font(.caption).foregroundStyle(.tertiary)
                }
            }
            .accessibilityIdentifier("renameButton")
            if let firmware = model.firmware {
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent("Firmware", value: firmware.summary)
                    Text(firmware.distribution.notes).font(.caption2).foregroundStyle(.secondary)
                    if let latest = firmware.latestRelease, !model.firmwareUpdate.isBusy {
                        if firmware.updateAvailable == false {
                            HStack {
                                Label("Up to date", systemImage: "checkmark.seal.fill")
                                    .font(.footnote.weight(.semibold)).foregroundStyle(Theme.ok)
                                Spacer()
                                Button("Reinstall") { confirmUpdate = true }
                                    .font(.footnote).foregroundStyle(.secondary)
                                    .buttonStyle(.borderless)
                            }
                            .padding(.top, 2)
                        } else {
                            Button(firmware.updateAvailable == nil ? String(localized: "Install release \(latest)") : String(localized: "Install \(latest)")) {
                                confirmUpdate = true
                            }
                            .font(.footnote.weight(.semibold))
                            .buttonStyle(.borderless)
                            .padding(.top, 2)
                        }
                    }
                }
            } else {
                row("Firmware", [model.deviceInfo["firmware_origin_fork"], model.deviceInfo["firmware_version"]].compactMap { $0 }.joined(separator: " "))
            }
            row("Commit", model.deviceInfo["firmware_commit"])
        }
        if let profile = model.profile, !profile.isEmpty {
            Section("Known to the agent") {
                LabeledContent("Installed apps", value: "\(profile.apps.count)")
                ForEach(profile.folders.filter { $0.fileCount > 0 }, id: \.path) { folder in
                    LabeledContent(FlipperPath.lastComponent(folder.path), value: "\(folder.fileCount)")
                }
                LabeledContent("Updated", value: profile.updated.formatted(date: .omitted, time: .shortened))
            }
        }
        if model.firmwareUpdate.state != .idle {
            Section("Firmware update") {
                UpdateProgressRow(controller: model.firmwareUpdate)
            }
        }
        if model.nameChangePending {
            Section {
                HStack {
                    Label("The new name appears after a restart.", systemImage: "arrow.clockwise.circle")
                        .font(.footnote)
                    Spacer()
                    Button("Restart now") { confirmRestart = true }.font(.footnote.weight(.semibold))
                }
            }
        }
        Section {
            HStack(spacing: 10) {
                ActionTile(title: "Refresh", symbol: "arrow.clockwise") { Task { await model.refreshStatus() } }
                ActionTile(title: "Rescan", symbol: "doc.viewfinder") { Task { await model.rescanDevice() } }
                ActionTile(title: "Restart", symbol: "power") { confirmRestart = true }
                ActionTile(title: "Disconnect", symbol: "xmark.circle", tint: Theme.danger) {
                    Task { await model.disconnect() }
                }
            }
            .listRowInsets(EdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10))
        }
    }

    private var updateIntro: String {
        switch model.firmware?.updateAvailable {
        case false?: String(localized: "Your Flipper already runs \(model.firmware?.installedVersion ?? "this release"). This flashes the same release again, which can repair a broken install.") + " "
        case nil: String(localized: "Your Flipper runs a development build. This installs the newest published release instead.") + " "
        default: ""
        }
    }

    private func row(_ title: LocalizedStringKey, _ value: String?) -> some View {
        LabeledContent(title, value: (value?.isEmpty ?? true) ? "-" : value!)
    }

    @ViewBuilder private var pm5Section: some View {
        Section("Proxmark 5") {
            if let error = model.pm5.statusError {
                Label("Could not read PM5 status: \(error)", systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(.orange)
            }
            switch model.pm5.connection {
            case .connected:
                PM5Card(pm5: model.pm5)

                HStack(spacing: 10) {
                    ActionTile(title: "Tune", symbol: "waveform.path.ecg") { Task { await model.pm5.runTune() } }
                        .disabled(model.pm5.isBusy)
                    ActionTile(title: "Read 14A", symbol: "wave.3.right") { Task { await model.pm5.readHF14A() } }
                        .disabled(model.pm5.isBusy)
                    ActionTile(title: "Alert", symbol: "bell") { Task { await model.pm5.alert() } }
                        .disabled(model.pm5.isBusy)
                    ActionTile(title: "Disconnect", symbol: "xmark.circle", tint: Theme.danger) {
                        Task { await model.pm5.disconnect() }
                    }
                }
                .listRowInsets(EdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10))

            case .connecting(let name):
                HStack {
                    ProgressView()
                    Text("Connecting to \(name)...")
                }

            case .idle, .scanning, .failed:
                if case .failed(let message) = model.pm5.connection {
                    Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
#if !FLIPPERHERO_STORE
                if model.isConnected {
                    Button {
                        Task { await model.connectPM5ViaFlipper() }
                    } label: {
                        Label("Connect via Flipper Bridge", systemImage: "cable.connector.horizontal")
                    }
                }
#endif
                Button {
                    if model.pm5.isScanning { model.pm5.stopScan() } else { model.pm5.startScan() }
                } label: {
                    HStack {
                        Label(
                            model.pm5.isScanning ? String(localized: "Stop PM5 scan") : String(localized: "Scan Proxmark 5 (Bluetooth)"),
                            systemImage: "dot.radiowaves.left.and.right"
                        )
                        Spacer()
                        if model.pm5.isScanning { ProgressView() }
                    }
                }
                ForEach(model.pm5.devices) { device in
                    Button {
                        Task { await model.pm5.connect(device) }
                    } label: {
                        HStack {
                            Text(device.name)
                            Spacer()
                            Text("\(device.rssi) dBm").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                @Bindable var pm5 = model.pm5
                HStack {
                    TextField("PM5 Wi-Fi host[:port]", text: $pm5.hostDraft)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                    Button("Connect") {
                        Task { await model.pm5.connectTCP(host: model.pm5.hostDraft) }
                    }
                    .disabled(model.pm5.hostDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

/// Name, firmware, battery and SD card at a glance.
private struct DeviceCard: View {
    @Environment(AppModel.self) private var model
    let name: String

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text(name).font(.system(.title, design: .rounded, weight: .bold))
                Spacer()
                Label("Connected", systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.semibold)).foregroundStyle(Theme.ok)
            }
            Text(firmwareLine).font(.system(.footnote, design: .monospaced)).foregroundStyle(.secondary)
                .padding(.top, -10)
            HStack(spacing: 16) {
                Meter(symbol: charging ? "battery.100.bolt" : "battery.75", title: "Battery",
                      value: batteryLevel.map { Double($0) / 100 },
                      caption: model.batterySummary ?? "-")
                Meter(symbol: "sdcard", title: "SD card", value: storageUsed, caption: storageCaption)
            }
        }
        .padding(.vertical, 6)
    }

    private var firmwareLine: String {
        [model.deviceInfo["firmware_origin_fork"], model.deviceInfo["firmware_version"]]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
    }
    private var batteryLevel: Int? {
        (model.power["charge_level"] ?? model.power["charge.level"]).flatMap(Int.init)
    }
    private var charging: Bool {
        (model.power["charge_state"] ?? model.power["charge.state"]) == "charging"
    }
    private var storageUsed: Double? {
        guard let s = model.storage, s.totalSpace > 0 else { return nil }
        return Double(s.totalSpace - s.freeSpace) / Double(s.totalSpace)
    }
    private var storageCaption: String {
        guard let s = model.storage else { return "-" }
        return String(localized: "\(ByteCountFormatter.string(fromByteCount: Int64(s.freeSpace), countStyle: .file)) free")
    }
}

private struct Meter: View {
    let symbol: String
    let title: LocalizedStringKey
    let value: Double?
    let caption: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: symbol).font(.caption.weight(.semibold)).foregroundStyle(Theme.orange)
            ProgressView(value: value ?? 0).tint(Theme.orange)
            Text(caption).font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ActionTile: View {
    let title: LocalizedStringKey
    let symbol: String
    var tint: Color = Theme.orange
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol).font(.title3)
                Text(title).font(.caption2.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity, minHeight: 58)
            .background(Color.white.opacity(0.05), in: .rect(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.borderless)
    }
}

private struct UpdateProgressRow: View {
    let controller: FirmwareUpdateController

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(controller.statusText).font(.footnote)
            switch controller.state {
            case .running(_, _, let progress):
                ProgressView(value: progress).tint(Theme.orange)
                Button("Cancel update", role: .destructive) { controller.cancel() }.font(.footnote)
            case .waitingForRestart:
                ProgressView().tint(Theme.orange)
            default:
                EmptyView()
            }
        }
        .padding(.vertical, 4)
    }
}

private extension PM5Controller.TransportKind {
    var title: LocalizedStringKey {
        switch self {
        case .ble: "Bluetooth"
        case .tcp: "Wi-Fi"
        #if !FLIPPERHERO_STORE
        case .flipperBridge: "Flipper Bridge"
        #endif
        }
    }

    var symbol: String {
        switch self {
        case .ble: "dot.radiowaves.left.and.right"
        case .tcp: "wifi"
        #if !FLIPPERHERO_STORE
        case .flipperBridge: "cable.connector.horizontal"
        #endif
        }
    }
}

private struct PM5Card: View {
    let pm5: PM5Controller

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Proxmark 5").font(.system(.title2, design: .rounded, weight: .bold))
                Spacer(minLength: 8)
                Button {
                    Task { await pm5.refreshStatus() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .tint(.secondary)
                .padding(.trailing, 2)
                .disabled(pm5.isBusy)
                .accessibilityLabel("Refresh")

                Label("Connected", systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.ok)
            }

            if shortOS != nil || pm5.transportKind != nil {
                HStack(spacing: 8) {
                    if let os = shortOS {
                        Text(os)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 4)
                    if let kind = pm5.transportKind {
                        Label(kind.title, systemImage: kind.symbol)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.orange)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Theme.orange.opacity(0.14), in: .capsule)
                    }
                }
                .padding(.top, -6)
            }

            HStack(alignment: .top, spacing: 16) {
                Meter(
                    symbol: batterySymbol,
                    title: "Battery",
                    value: pm5.info?.battery.map { Double($0.socPct) / 100.0 },
                    caption: batteryCaption
                )
                rightTelemetryColumn
            }

            if let card = pm5.lastCard {
                Text(verbatim: "UID \(card.uidHex) · ATQA \(card.atqaHex) · SAK \(card.sakHex)")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.white.opacity(0.05), in: .rect(cornerRadius: 9, style: .continuous))
            } else if let notice = pm5.lastCardNotice {
                Text(notice).font(.footnote).foregroundStyle(.secondary)
            }

            if let action = pm5.activeAction {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).tint(Theme.orange)
                    Text(action).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var rightTelemetryColumn: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let tune = pm5.lastTune {
                Label("Antennas", systemImage: "waveform.path.ecg")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.orange)
                Text(verbatim: "LF \(String(format: "%.1f", Float(tune.lf125Mv) / 1000)) V · HF \(String(format: "%.1f", Float(tune.hfMv) / 1000)) V")
                    .font(.caption.weight(.medium).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Text(verbatim: "\(Int(tune.peakKhz.rounded())) kHz · \(tune.lfOk && tune.hfOk ? "OK" : "Low")")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(tune.lfOk && tune.hfOk ? Theme.ok : .orange)
                    .lineLimit(1)
            } else {
                Label("Wireless", systemImage: "antenna.radiowaves.left.and.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.orange)
                Text(verbatim: wirelessPrimary)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                if let sub = wirelessSecondary {
                    Text(verbatim: sub)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var shortOS: String? {
        guard let raw = pm5.info?.version.os?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        if raw.count > 28, let head = raw.split(separator: " ", maxSplits: 1).first {
            return String(head)
        }
        return raw
    }

    private var batterySymbol: String {
        guard let bat = pm5.info?.battery else { return "battery.75" }
        return bat.chargeStatus == "charging" ? "battery.100.bolt" : "battery.75"
    }

    private var batteryCaption: String {
        guard let bat = pm5.info?.battery else { return "-" }
        return "\(bat.socPct)% · \(String(format: "%.2f", Double(bat.voltageMv) / 1000.0)) V"
    }

    private var wirelessPrimary: String {
        if let ip = pm5.info?.wifi?.ip, !ip.isEmpty { return ip }
        if let ble = pm5.info?.ble { return "\(ble.name) (\(ble.state))" }
        if let wifi = pm5.info?.wifi { return wifi.stateName }
        return "-"
    }

    private var wirelessSecondary: String? {
        if pm5.info?.cep?.cepActive == true {
            return "CEP · \(pm5.info?.ble?.state ?? "ble")"
        }
        return pm5.info?.ble?.address
    }
}
