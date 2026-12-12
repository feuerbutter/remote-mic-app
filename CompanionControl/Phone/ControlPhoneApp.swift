import SwiftUI
import VisionKit

@main
struct ControlPhoneApp: App {
    init() { PhoneRelay.shared.activateWatch() }

    var body: some Scene {
        WindowGroup { PhoneRemoteView() }
    }
}

private struct PhoneRemoteView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = PhoneRemoteModel()
    @StateObject private var scrolling = ScrollDelivery()
    @StateObject private var voice = LiveDictation()
    @State private var pairingCode = ""
    @State private var showScanner = false
    @State private var confirmForget = false

    var body: some View {
        NavigationStack {
            GeometryReader { display in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if model.paired {
                            dictation
                            remotePad(width: display.size.width - 24, rowHeight: rowHeight(for: display.size.height))
                        } else {
                            pairing
                        }
                        if let message = voice.message ?? model.message {
                            Label { Text(message) } icon: { Image(systemName: "info.circle") }
                                .font(.footnote)
                                .accessibilityAddTraits(.updatesFrequently)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("SayAll Control")
            .navigationBarTitleDisplayMode(model.paired ? .inline : .large)
            .toolbar {
                if model.paired {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button("Check connection") { model.checkConnection() }
                            if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                                Button("Scan QR code") { showScanner = true }
                            }
                            Button("Forget Mac", role: .destructive) { confirmForget = true }
                        } label: {
                            Label("Mac connection", systemImage: model.macResponded ? "checkmark.circle.fill" : "desktopcomputer")
                                .accessibilityValue(model.macResponded ? Text("Mac responded") : Text("Not verified"))
                        }
                        .disabled(model.busy || model.recording || voice.isActive)
                    }
                }
            }
            .confirmationDialog("Forget this Mac?", isPresented: $confirmForget, titleVisibility: .visible) {
                Button("Forget Mac", role: .destructive) { model.forget() }
            }
            .sheet(isPresented: $showScanner) {
                NavigationStack {
                    PairingScanner { code in
                        showScanner = false
                        model.pair(code)
                    }
                    .navigationTitle("Scan Mac pairing code")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { showScanner = false }
                        }
                    }
                }
            }
            .sheet(isPresented: Binding(
                get: { !model.appChoices.isEmpty },
                set: { if !$0 { model.closeAppPicker() } }
            )) {
                RemoteAppPicker(choices: model.appChoices, choose: model.switchTo)
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                model.setActive(phase == .active)
                if phase == .background {
                    scrolling.clear()
                    voice.cancel(.background)
                    model.cancelSpeech()
                    model.closeAppPicker()
                }
            }
        }
    }

    private var pairing: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Pair with your Mac", systemImage: "laptopcomputer").font(.headline)
            Text("Press Power on the remote or start Phone & Watch Remote in SayAll on your Mac. Use the same Wi-Fi network.")
                .foregroundStyle(.secondary)
            if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                Button("Scan QR code", systemImage: "qrcode.viewfinder") { showScanner = true }
                    .buttonStyle(.borderedProminent)
            }
            TextField("Paste pairing code", text: $pairingCode)
                .textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .privacySensitive()
            Button("Pair") {
                model.pair(pairingCode)
                pairingCode = ""
            }
            .buttonStyle(.bordered)
            .disabled(pairingCode.isEmpty)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(.background, in: .rect(cornerRadius: 20))
        .disabled(model.busy)
    }

    private var dictation: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                if model.recording {
                    model.toggleDictation()
                } else {
                    voice.toggle(using: model.sendScroll)
                }
            } label: {
                Label(model.recording ? "Stop and insert" : (voice.listening ? "Stop dictation" : "Start Mac dictation"),
                      systemImage: model.recording || voice.listening ? "stop.fill" : "mic.fill")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 34)
            }
            .buttonStyle(.borderedProminent)
            .tint(model.recording || voice.listening ? .red : .accentColor)
            .disabled(model.busy || scrolling.inFlight || (voice.isActive && !voice.listening))
            .contextMenu {
                if !voice.isActive && !model.recording && !model.busy {
                    Button("On-device dictation", systemImage: "mic") { model.toggleDictation() }
                }
            }
            if model.recording {
                Button("Cancel dictation", role: .cancel) { model.cancelSpeech() }
                    .font(.footnote)
            } else if voice.listening {
                Button("Cancel dictation", role: .cancel) { voice.cancel() }
                    .font(.footnote)
            } else if model.busy || voice.isActive {
                ProgressView().frame(maxWidth: .infinity)
            }

            if let transcription = model.unsentText {
                Text(transcription).textSelection(.enabled).privacySensitive()
                Button("Copy transcription") { UIPasteboard.general.string = transcription }
                    .font(.footnote)
            }
        }
    }

    private func rowHeight(for displayHeight: CGFloat) -> CGFloat {
        let statusHeight: CGFloat = (voice.message ?? model.message) == nil ? 0 : 42
        let dictationExtra: CGFloat = model.recording || model.busy || voice.isActive ? 32 : 0
        let spaceForRows = displayHeight - 112 - statusHeight - dictationExtra
        return max(52, spaceForRows / 4)
    }

    private func remotePad(width: CGFloat, rowHeight: CGFloat) -> some View {
        let innerWidth = width - 16
        let stripWidth = min(144, max(67, width * 0.23))
        return VStack(spacing: 8) {
            HStack(spacing: 10) {
                LazyVGrid(columns: [.init(.flexible()), .init(.flexible())], spacing: 8) {
                    key(.up, height: rowHeight)
                    key(.down, height: rowHeight)
                    key(.previousPage, height: rowHeight)
                    key(.nextPage, height: rowHeight)
                    RemoteKey(title: "Switch app", symbol: MacAction.lastApp.icon, height: rowHeight) {
                        model.listApps()
                    }
                    key(.newLine, height: rowHeight)
                    RemoteKey(
                        title: "Enter",
                        symbol: "checkmark", height: rowHeight, prominent: true
                    ) { model.send(.enter) }
                    key(.backspace, height: rowHeight)
                }
                .frame(width: max(0, innerWidth - stripWidth - 10))
                .disabled(scrolling.inFlight)
                ScrollStrip(compact: false, width: stripWidth) { lines in
                    guard !model.busy, !model.recording, !voice.isActive else { return }
                    scrolling.send(lines, using: model.sendScroll, onFailure: model.scrollFailed)
                } turnPage: { action in
                    guard !scrolling.inFlight else { return }
                    model.send(action)
                }
            }
            .frame(width: max(0, innerWidth), height: rowHeight * 4 + 24)
        }
        .padding(8)
        .frame(maxWidth: .infinity)
        .background(.background, in: .rect(cornerRadius: 18))
        .disabled(model.recording || model.busy || voice.isActive)
    }

    private func key(_ action: MacAction, height: CGFloat) -> some View {
        RemoteKey(title: action.label, symbol: action.icon, height: height) { model.send(action) }
    }
}

private struct PairingScanner: UIViewControllerRepresentable {
    let received: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(received: received) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        do { try scanner.startScanning() } catch {
            scanner.view.backgroundColor = .systemBackground
            let label = UILabel()
            label.text = String(localized: "Camera unavailable. Paste the pairing code instead.")
            label.numberOfLines = 0
            label.textAlignment = .center
            label.translatesAutoresizingMaskIntoConstraints = false
            scanner.view.addSubview(label)
            NSLayoutConstraint.activate([
                label.centerYAnchor.constraint(equalTo: scanner.view.centerYAnchor),
                label.leadingAnchor.constraint(equalTo: scanner.view.leadingAnchor, constant: 20),
                label.trailingAnchor.constraint(equalTo: scanner.view.trailingAnchor, constant: -20)
            ])
        }
        return scanner
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let received: (String) -> Void
        var handled = false

        init(received: @escaping (String) -> Void) { self.received = received }

        func dataScanner(
            _ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
            allItems: [RecognizedItem]
        ) {
            guard !handled else { return }
            for item in addedItems {
                guard case let .barcode(barcode) = item, let code = barcode.payloadStringValue,
                      ControlInvitation(code: code) != nil else { continue }
                handled = true
                dataScanner.stopScanning()
                received(code)
                return
            }
        }
    }
}
