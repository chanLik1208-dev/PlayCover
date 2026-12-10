//
//  RemotePlaySettings.swift
//  PlayCover
//

import SwiftUI

struct RemotePlaySettings: View {
    public static var shared = RemotePlaySettings()

    @ObservedObject private var daemon = RemoteDaemonService.shared
    @AppStorage(RemotePlayService.pathKey) private var path = RemotePlayService.defaultPath
    @AppStorage(RemoteDaemonService.enabledKey) private var daemonEnabled = true

    @State private var pairing: PairingRequest?
    @State private var confirmRotate = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("preferences.remoteplay.path")
            TextField("", text: $path)
                .textFieldStyle(.roundedBorder)
            Text("preferences.remoteplay.pathHint")
                .font(.caption)
                .foregroundColor(.secondary)

            Divider()

            Toggle("preferences.remoteplay.daemon.enable", isOn: $daemonEnabled)
                .onChange(of: daemonEnabled) { daemon.setEnabled($0) }
            Text("preferences.remoteplay.daemon.hint")
                .font(.caption)
                .foregroundColor(.secondary)

            HStack(spacing: 6) {
                Circle().fill(statusColor).frame(width: 9, height: 9)
                Text(statusText)
                Spacer()
                if case .error = daemon.state {
                    Button("remoteplay.daemon.retry") { daemon.retry() }
                }
            }
            if !daemon.logLines.isEmpty {
                ScrollView {
                    Text(daemon.lastLog)
                        .font(.caption.monospaced())
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(height: 70)
                .padding(4)
                .background(Color.secondary.opacity(0.08))
                .cornerRadius(4)
            }

            HStack {
                Button("remoteplay.daemon.pair") { pairing = PairingRequest(rotate: false) }
                Button("remoteplay.daemon.rotate", role: .destructive) { confirmRotate = true }
            }
            Text("remoteplay.daemon.pair.note")
                .font(.caption)
                .foregroundColor(.secondary)
            Spacer()
        }
        .padding(30)
        .frame(width: 600, height: 440, alignment: .center)
        .sheet(item: $pairing) { request in
            PairingSheet(rotate: request.rotate)
        }
        .alert("remoteplay.daemon.rotate.title", isPresented: $confirmRotate) {
            Button("remoteplay.daemon.rotate.confirm", role: .destructive) {
                pairing = PairingRequest(rotate: true)
            }
            Button("button.Cancel", role: .cancel) {}
        } message: {
            Text("remoteplay.daemon.rotate.message")
        }
    }

    private var statusText: String {
        switch daemon.state {
        case .stopped: return NSLocalizedString("remoteplay.daemon.state.stopped", comment: "")
        case .starting: return NSLocalizedString("remoteplay.daemon.state.starting", comment: "")
        case .running: return NSLocalizedString("remoteplay.daemon.state.running", comment: "")
        case .external: return NSLocalizedString("remoteplay.daemon.state.external", comment: "")
        case .error: return NSLocalizedString("remoteplay.daemon.state.error", comment: "")
        }
    }

    private var statusColor: Color {
        switch daemon.state {
        case .running, .external: return .green
        case .error: return .red
        case .starting: return .orange
        case .stopped: return .secondary
        }
    }
}

private struct PairingRequest: Identifiable {
    let id = UUID()
    let rotate: Bool
}

/// Runs `daemon.py --pair` and draws the pairing QR code.
/// The pairing URL stays in memory only and is dropped when the sheet closes.
private struct PairingSheet: View {
    let rotate: Bool
    @Environment(\.presentationMode) private var presentation

    @State private var image: NSImage?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("remoteplay.daemon.pair.title").font(.title2).bold()
            if let image = image {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 220, height: 220)
                    .frame(maxWidth: .infinity)
                Text("remoteplay.daemon.pair.hint")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if rotate {
                    Text("remoteplay.daemon.pair.rotated")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            } else if let failure = failure {
                Text(failure)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ProgressView("remoteplay.daemon.pair.working")
                    .frame(maxWidth: .infinity)
            }
            HStack {
                Spacer()
                Button("button.Close") { presentation.wrappedValue.dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 340)
        .task {
            do {
                let url = try await RemoteDaemonService.shared.pairingURL(rotate: rotate)
                image = RemotePlayView.qrImage(url)
                if image == nil { failure = NSLocalizedString("remoteplay.daemon.error.badResponse", comment: "") }
            } catch {
                failure = error.localizedDescription
            }
        }
        .onDisappear { image = nil }
    }
}
