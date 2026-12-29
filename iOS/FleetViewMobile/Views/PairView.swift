import FleetViewClient
import SwiftUI

/// Pairing: scan the code the Mac shows (FleetView → web dashboard → Pair iPhone, or
/// `project-manager pair` on a Mac without a screen), or type its address and code.
struct PairView: View {
    @Environment(Fleet.self) private var fleet
    @Environment(\.dismiss) private var dismiss
    var link: PairingLink?
    var onDone: () -> Void

    @State private var scanning = false
    @State private var host = ""
    @State private var port = "8080"
    @State private var code = ""
    @State private var busy = false
    @State private var error: String?
    @State private var started = false

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Image(systemName: "desktopcomputer.and.iphone")
                        .font(.system(size: 40)).foregroundStyle(.tint)
                    Text("Pair with a Mac").font(.title2.bold())
                    Text("On the Mac, open FleetView's web dashboard dialog and choose Pair iPhone. On a Mac without a screen, run `project-manager pair`.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
                Button {
                    scanning = true
                } label: {
                    Label("Scan the pairing code", systemImage: "qrcode.viewfinder")
                }
                .disabled(busy)
            }

            Section("Or type it") {
                TextField("Address (e.g. 192.168.1.9 or studio.local)", text: $host)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .keyboardType(.URL)
                TextField("Port", text: $port).keyboardType(.numberPad)
                TextField("Code (ABCD-EFGH)", text: $code)
                    .textInputAutocapitalization(.characters).autocorrectionDisabled()
                Button("Pair") { Task { await pairTyped() } }
                    .disabled(busy || host.isEmpty || PairingCode.normalise(code).count != PairingCode.length)
            }

            if busy {
                Section { HStack { ProgressView(); Text("Pairing…").padding(.leading, 8) } }
            }
            if let error {
                Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
            }
        }
        .navigationTitle("FleetView")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !fleet.macs.macs.isEmpty {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { onDone(); dismiss() }
                }
            }
        }
        .fullScreenCover(isPresented: $scanning) {
            ScannerScreen { scanned in
                scanning = false
                if let l = PairingLink(url: scanned) { Task { await pair(l) } }
                else { error = "That isn't a FleetView pairing code." }
            } cancel: { scanning = false }
        }
        .task {
            guard !started, let link else { return }
            started = true
            await pair(link)
        }
    }

    private func pair(_ link: PairingLink) async {
        busy = true; error = nil
        defer { busy = false }
        do {
            try await fleet.pair(link)
            onDone(); dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func pairTyped() async {
        busy = true; error = nil
        defer { busy = false }
        do {
            try await fleet.pair(host: host, port: Int(port) ?? 8080, code: code)
            onDone(); dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Full-screen camera with a frame and a cancel button.
struct ScannerScreen: View {
    var found: (URL) -> Void
    var cancel: () -> Void
    @State private var denied = false

    var body: some View {
        ZStack {
            QRScanner(found: found, denied: { denied = true })
                .ignoresSafeArea()
            RoundedRectangle(cornerRadius: 24).strokeBorder(.white.opacity(0.8), lineWidth: 3)
                .frame(width: 240, height: 240)
            VStack {
                HStack {
                    Spacer()
                    Button(action: cancel) {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 32))
                            .symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.5))
                    }
                    .padding()
                }
                Spacer()
                Text(denied ? "Camera access is off. Allow it in Settings, or type the code instead."
                            : "Point at the code on the Mac")
                    .font(.callout).foregroundStyle(.white)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.black.opacity(0.55), in: Capsule())
                    .padding(.bottom, 40)
            }
        }
        .background(.black)
    }
}
