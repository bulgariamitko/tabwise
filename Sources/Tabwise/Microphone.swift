import AppKit
import AVFoundation
import SwiftUI

/// Microphone access for voice mode in Claude Code (hold Space to talk). Claude records inside Tabwise's
/// terminals, so macOS asks on Tabwise's behalf, but only once Tabwise itself has asked: until then a recording
/// just hangs with no popup, and Tabwise isn't listed in Privacy & Security → Microphone.
@MainActor
final class Microphone: ObservableObject {
    static let shared = Microphone()

    @Published private(set) var status = AVCaptureDevice.authorizationStatus(for: .audio)

    var label: String {
        switch status {
        case .authorized: "Allowed"
        case .denied: "Not allowed"
        case .restricted: "Blocked by a profile on this Mac"
        case .notDetermined: "Not asked yet"
        @unknown default: "Unknown"
        }
    }

    func refresh() { status = AVCaptureDevice.authorizationStatus(for: .audio) }

    /// Asks macOS (its popup) the first time; once you've answered, opens the Microphone page of Privacy &
    /// Security, the only place to change that answer.
    func allow() {
        refresh()
        switch status {
        case .notDetermined:
            NSApp.activate(ignoringOtherApps: true)
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                Task { @MainActor in Microphone.shared.refresh() }
            }
        case .authorized:
            break
        default:
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                NSWorkspace.shared.open(url)
            }
        }
    }
}

/// Settings row: whether voice mode can hear you, and the button that fixes it.
struct MicrophoneRow: View {
    @ObservedObject private var mic = Microphone.shared

    var body: some View {
        HStack {
            Text("Microphone for voice mode")
            Spacer()
            Text(mic.label).foregroundStyle(mic.status == .authorized ? Color.green : Color.secondary)
            if mic.status != .authorized {
                Button(mic.status == .notDetermined ? "Allow…" : "Open Privacy Settings…") { mic.allow() }
            }
        }
        .onAppear { mic.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in mic.refresh() }
        Text("Claude Code's voice mode (hold Space to talk) records through Tabwise. If recording hangs or hears nothing, allow the microphone here.")
            .font(.caption).foregroundStyle(.secondary)
    }
}
