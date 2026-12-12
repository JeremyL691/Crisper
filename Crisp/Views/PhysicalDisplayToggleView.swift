import SwiftUI
import CoreGraphics

/// Per-display "Disconnect Display" control (Apple Silicon only), hidden when
/// disconnecting would leave no active screen. Removes the display from the
/// layout via SkyLight; it then reappears in ReconnectDisplaysSection.
struct DisconnectDisplayRow: View {
    @ObservedObject var display: DisplayInfo
    @EnvironmentObject var displayManager: DisplayManager
    @ObservedObject private var service = PhysicalDisplayToggleService.shared
    @State private var isHovered = false
    @State private var busy = false
    @State private var errorMessage: String?

    var body: some View {
        if service.isSupported, !service.wouldLeaveNoActiveDisplay(display.displayID) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    MenuItemIcon(systemName: "rectangle.slash", color: .orange, active: false)
                    Text("Disconnect Display")
                        .font(.body)
                    Spacer()
                    if busy {
                        ProgressView().scaleEffect(0.6).frame(width: 16, height: 16)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 3)
                .menuRowHover(isHovered)
                .onHover { isHovered = $0 }
                .contentShape(Rectangle())
                .onTapGesture {
                    guard PanelOpenGuard.allowsActivation, !busy else { return }
                    busy = true
                    errorMessage = nil
                    Task { @MainActor in
                        let result = await service.disconnect(display)
                        displayManager.refreshDisplays()
                        if case .failure(let err) = result {
                            errorMessage = err.description
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 3_000_000_000)
                                errorMessage = nil
                            }
                        }
                        busy = false
                    }
                }

                // Outlives a replug and reboot (PhysicalDisplayToggleService.reconcile);
                // nothing outside this menu shows the display's state, so it's said here.
                Text("Stays disconnected until you reconnect it here.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 4)

                if let msg = errorMessage {
                    Text(msg)
                        .font(.caption)
                        .foregroundColor(.red)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 4)
                }
            }
        }
    }
}

/// Inline "Disconnected" section for the main display list: lists displays the
/// user disconnected that are still plugged in, and offers a Reconnect action for each.
struct ReconnectDisplaysSection: View {
    @EnvironmentObject var displayManager: DisplayManager
    @ObservedObject private var service = PhysicalDisplayToggleService.shared
    @ObservedObject private var settings = SettingsService.shared
    @State private var busyUUIDs: Set<String> = []

    var body: some View {
        let pendingRestores = service.pendingInputRestores.filter { pending in
            !service.isDisconnected(uuid: pending.uuid)
                && displayManager.displays.contains { $0.displayUUID == pending.uuid }
        }
        VStack(alignment: .leading, spacing: 0) {
            if settings.showConnectionSwitches {
                ForEach(service.reconnectable) { DisconnectedSwitchRow(record: $0) }
            } else if !service.reconnectable.isEmpty {
                Text("Disconnected")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.top, 4)
                    .padding(.bottom, 2)

                ForEach(service.reconnectable) { record in
                    DisconnectedDisplayRow(
                        record: record,
                        busy: busyUUIDs.contains(record.uuid),
                        onReconnect: { reconnect(uuid: record.uuid) }
                    )
                }
            }

            if !pendingRestores.isEmpty {
                ForEach(pendingRestores) { pending in
                    PendingInputRestoreRow(
                        record: pending,
                        busy: busyUUIDs.contains(pending.uuid),
                        onRetry: { reconnect(uuid: pending.uuid) },
                        onDismiss: { service.clearPendingInputRestore(uuid: pending.uuid) }
                    )
                }
            }
        }
    }

    private func reconnect(uuid: String) {
        guard !busyUUIDs.contains(uuid) else { return }
        busyUUIDs.insert(uuid)
        Task { @MainActor in
            ConnectionErrors.shared.clear(uuid)
            let result = await InputSwitchService.shared.reconnect(uuid: uuid)
            displayManager.refreshDisplays()
            if case .failure(let error) = result {
                ConnectionErrors.shared.show(error.description, for: uuid)
            }
            busyUUIDs.remove(uuid)
        }
    }
}

/// Retry row for a display that is back online in macOS whose DDC input switch back to the Mac
/// failed during reconnect (P1-6).
private struct PendingInputRestoreRow: View {
    let record: PhysicalDisplayReconnectPolicy.PendingInputRestore
    let busy: Bool
    let onRetry: () -> Void
    let onDismiss: () -> Void
    @State private var isHovered = false
    @ObservedObject private var errors = ConnectionErrors.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                MenuItemIcon(systemName: "arrow.uturn.backward.circle", color: .orange, active: false)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: record.name).font(.body).lineLimit(1)
                    Text("Input switch back to Mac pending")
                        .font(.caption2).foregroundColor(.secondary)
                }
                Spacer()
                if busy {
                    ProgressView().scaleEffect(0.6).frame(width: 16, height: 16)
                } else {
                    Text("Retry Input")
                        .font(.caption).fontWeight(.medium)
                        .foregroundColor(.accentColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            Capsule().fill(Color.accentColor.opacity(isHovered ? 0.22 : 0.12))
                        )
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss")
                }
            }

            if let message = errors.messages[record.uuid] {
                Text(verbatim: message)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
        .menuRowHover(isHovered)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture {
            guard PanelOpenGuard.allowsActivation, !busy else { return }
            onRetry()
        }
    }
}

/// One disconnected-display row: the whole row is tappable to reconnect (like
/// a network in the native Wi-Fi menu), with a "Reconnect" hint always visible.
private struct DisconnectedDisplayRow: View {
    let record: PhysicalDisplayToggleService.DisconnectedDisplay
    let busy: Bool
    let onReconnect: () -> Void
    @State private var isHovered = false
    @ObservedObject private var errors = ConnectionErrors.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                // Dim while inactive; brightens on hover to cue that a click reconnects it.
                HStack(spacing: 8) {
                    MenuItemIcon(systemName: "rectangle.slash", color: .secondary, active: false)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(record.name).font(.body).lineLimit(1)
                        Text(verbatim: "\(record.width)×\(record.height)")
                            .font(.caption2).foregroundColor(.secondary)
                    }
                }
                .opacity(isHovered ? 1 : 0.6)

                Spacer()

                if busy {
                    ProgressView().scaleEffect(0.6).frame(width: 16, height: 16)
                } else {
                    // Liquid-Glass accent capsule; reads as the affordance since the
                    // whole row is the tap target.
                    Text("Reconnect")
                        .font(.caption).fontWeight(.medium)
                        .foregroundColor(.accentColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            Capsule().fill(Color.accentColor.opacity(isHovered ? 0.22 : 0.12))
                        )
                }
            }

            if let message = errors.messages[record.uuid] {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
        .menuRowHover(isHovered)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture {
            guard PanelOpenGuard.allowsActivation, !busy else { return }
            onReconnect()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(record.name), disconnected")
        .accessibilityValue(Text(verbatim: errors.messages[record.uuid] ?? ""))
        .accessibilityHint("Reconnect this display")
        .accessibilityAddTraits(.isButton)
    }
}

/// The last failed switch change per display UUID, shown under its row for 3 s. Kept out of
/// the rows' own state: the display change that a disconnect makes rebuilds the rows, and the
/// message of a change refused in the same moment would be lost with them.
@MainActor
final class ConnectionErrors: ObservableObject {
    static let shared = ConnectionErrors()
    @Published private(set) var messages: [String: String] = [:]

    func show(_ message: String, for uuid: String) {
        messages[uuid] = message
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if messages[uuid] == message { messages[uuid] = nil }
        }
    }

    func clear(_ uuid: String) { messages[uuid] = nil }
}

/// With Show Connection Switches on, a disconnected display gets a dimmed display row
/// with its switch off, in place of the Reconnect row (#103). It sits after the live
/// displays: a disconnected display has no position in the arrangement.
struct DisconnectedSwitchRow: View {
    let record: PhysicalDisplayToggleService.DisconnectedDisplay
    @EnvironmentObject var displayManager: DisplayManager
    @ObservedObject private var errors = ConnectionErrors.shared
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(record.name)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text("Disconnected")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .opacity(0.5)
                Spacer()
                Toggle(isOn: Binding(get: { busy }, set: { if $0 { reconnect() } })) {
                    Text(verbatim: record.name)
                }
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.regular)
                .disabled(busy)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)

            if let msg = errors.messages[record.uuid] {
                Text(msg)
                    .font(.caption)
                    .foregroundColor(.red)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 4)
            }
        }
        .padding(.top, 8)
    }

    private func reconnect() {
        guard PanelOpenGuard.allowsActivation, !busy else { return }
        busy = true
        errors.clear(record.uuid)
        Task { @MainActor in
            let result = await InputSwitchService.shared.reconnect(uuid: record.uuid)
            displayManager.refreshDisplays()
            if case .failure(let err) = result { errors.show(err.description, for: record.uuid) }
            busy = false
        }
    }
}
