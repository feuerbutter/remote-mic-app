import AppKit
import ApplicationServices
import Combine
import CoreImage.CIFilterBuiltins
import OSLog
import SwiftUI

#if !SWIFT_PACKAGE
@main
struct ControlHostApp: App {
    @StateObject private var host = ControlHost()

    init() {
        let trusted = AXIsProcessTrusted()
        Logger(subsystem: "com.sayall.companion-control", category: "host")
            .notice("host launched accessibility=\(trusted, privacy: .public)")
    }

    var body: some Scene {
        MenuBarExtra("SayAll Control", systemImage: "dot.radiowaves.left.and.right") {
            CompanionRemoteView(host: host)
        }
        .menuBarExtraStyle(.window)
    }
}
#endif

@MainActor
public final class CompanionRemoteWindow {
    private let host: ControlHost
    private var window: NSWindow?

    public var status: CompanionStatus { host.status }
    public var statusPublisher: AnyPublisher<CompanionStatus, Never> {
        host.$status.eraseToAnyPublisher()
    }

    public init(syntheticEventMarker: Int64, setPowerInput: @escaping (Bool) -> Bool,
                canStartDictation: @escaping () -> Bool = { true },
                onDictationActivityChanged: @escaping (Bool) -> Void) {
        host = ControlHost(
            syntheticEventMarker: syntheticEventMarker,
            setPowerInput: setPowerInput,
            canStartDictation: canStartDictation,
            onDictationActivityChanged: onDictationActivityChanged
        )
        host.onNeedsAttention = { [weak self] in self?.show() }
    }

    public func setPower(_ enabled: Bool) {
        if enabled {
            host.powerOn()
        } else {
            host.stop()
            if host.inputProblem { show() } else { window?.orderOut(nil) }
        }
    }

    public func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let controller = NSHostingController(rootView: CompanionRemoteView(host: host))
        let window = NSWindow(contentViewController: controller)
        window.title = NSLocalizedString("Phone & Watch Remote", comment: "Companion remote window title")
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.center()
        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func stop() { host.stop() }
}

private struct CompanionRemoteView: View {
    @ObservedObject var host: ControlHost
    @State private var showingCode = false
    @State private var confirmReset = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Picker("Dictation", selection: $host.dictationMode) {
                ForEach(DictationMode.allCases) { Text($0.title).tag($0) }
            }
            if host.dictationMode == .system || host.dictationMode == .automatic {
                Text("For macOS Dictation, set the Fn key to Start Dictation in Keyboard settings.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            switch host.state {
            case .stopped:
                Text("Remote off. Starting again keeps your pairing.")
                Button("Start remote", action: host.start).buttonStyle(.borderedProminent)
            case .starting:
                ProgressView("Starting remote…")
                Button("Cancel", action: host.stop)
            case .unavailable:
                if host.pairingUnavailable {
                    Text("Can’t access the pairing in Keychain. Unlock it and try again.")
                    Button("Reset pairing") { confirmReset = true }
                } else {
                    Text("The local remote could not start.")
                }
                Button("Try again", action: host.start).buttonStyle(.borderedProminent)
            case .ready:
                if host.status != .waiting {
                    Label("Paired device reached this Mac", systemImage: "checkmark.circle")
                } else {
                    Label("Ready for iPhone and Watch", systemImage: "dot.radiowaves.left.and.right")
                }
                if let invitation = host.invitation, host.needsPairing || showingCode {
                    Text("Scan with SayAll Control on your iPhone. Both devices must be on the same network.")
                    pairingImage(invitation)
                    HStack {
                        Button("Copy code") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(invitation.code, forType: .string)
                        }
                        if !host.needsPairing {
                            Button("Hide code") { showingCode = false }
                        }
                    }
                } else {
                    Button("Show pairing code") { showingCode = true }
                }
                HStack {
                    Button("Stop remote", action: host.stop)
                    Button("Reset pairing") { confirmReset = true }
                }
                Text("Stopping keeps your pairing. Resetting disconnects all devices and requires a new scan.")
                    .foregroundStyle(.secondary)
            }
            if host.inputProblem {
                if host.state == .ready {
                    Text("Couldn’t select SayAll. Check Sound → Input and press Power again.")
                } else {
                    Text("Couldn’t restore the microphone. Choose a device in Sound → Input.")
                }
            }
            Divider()
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                if AXIsProcessTrusted() {
                    Label("Accessibility allowed", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Accessibility access needed", systemImage: "exclamationmark.circle")
                        Text("Allow Accessibility for this copy of SayAll in System Settings.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Button("Enable Accessibility") {
                            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                            _ = AXIsProcessTrustedWithOptions(options)
                        }
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 340)
        .onChange(of: host.invitation?.id) { showingCode = false }
        .onDisappear { showingCode = false }
        .confirmationDialog("Reset pairing?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Reset pairing", role: .destructive, action: host.resetPairing)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Resetting disconnects all devices and requires a new scan.")
        }
    }

    private func pairingImage(_ invitation: ControlInvitation) -> some View {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(invitation.code.utf8)
        return Group {
            if let result = filter.outputImage,
               let image = CIContext().createCGImage(result, from: result.extent) {
                Image(decorative: image, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 172, height: 172)
                    .padding(10)
                    .background(.white)
                    .accessibilityLabel("Pairing QR code")
                    .frame(maxWidth: .infinity)
            }
        }
    }
}
