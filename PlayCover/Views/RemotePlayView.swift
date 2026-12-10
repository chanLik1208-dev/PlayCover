//
//  RemotePlayView.swift
//  PlayCover
//

import CoreImage.CIFilterBuiltins
import SwiftUI

struct RemotePlayView: View {
    @ObservedObject var service = RemotePlayService.shared
    @Binding var isPresented: Bool

    @AppStorage(RemotePlayService.injectKey) private var inject = "minimal"
    @AppStorage(RemotePlayService.headlessKey) private var headless = true
    @AppStorage(RemotePlayService.codecKey) private var codec = "h264"

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(service.appName).font(.title2).bold()
                Spacer()
                Text(stateText).foregroundColor(stateColor)
            }
            if let url = service.url {
                HStack(alignment: .top, spacing: 16) {
                    if let image = Self.qrImage(url.absoluteString) {
                        Image(nsImage: image)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 180, height: 180)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text(url.absoluteString)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .lineLimit(4)
                        Button("remoteplay.copyURL") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(url.absoluteString, forType: .string)
                        }
                        if let fps = service.fps {
                            Text(String(format: NSLocalizedString("remoteplay.fps", comment: ""), fps))
                        }
                    }
                }
            }
            if case .error = service.state {
                ScrollView {
                    Text(service.lastLog)
                        .font(.caption.monospaced())
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(height: 100)
            }
            GroupBox {
                VStack(alignment: .leading) {
                    Picker("remoteplay.inject", selection: $inject) {
                        Text("remoteplay.inject.minimal").tag("minimal")
                        Text("remoteplay.inject.full").tag("full")
                    }
                    .pickerStyle(.segmented)
                    Toggle("remoteplay.headless", isOn: $headless)
                    if inject == "full" && RemoteDaemonService.shared.isEnabled {
                        Picker("remoteplay.codec", selection: $codec) {
                            Text("H.264").tag("h264")
                            Text("HEVC").tag("hevc")
                        }
                        .pickerStyle(.segmented)
                    }
                    Text("remoteplay.applyNext")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(4)
            }
            HStack {
                Button("remoteplay.start") {
                    service.start(bundleId: service.bundleId, name: service.appName)
                }
                .disabled(service.isActive)
                Button("remoteplay.stop") { service.stop() }
                    .disabled(!service.isActive)
                Button("remoteplay.quitGame", role: .destructive) { service.quitGame() }
                Spacer()
                Button("button.Close") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private var stateText: String {
        switch service.state {
        case .stopped: return NSLocalizedString("remoteplay.state.stopped", comment: "")
        case .starting: return NSLocalizedString("remoteplay.state.starting", comment: "")
        case .running: return NSLocalizedString("remoteplay.state.running", comment: "")
        case .error: return NSLocalizedString("remoteplay.state.error", comment: "")
        }
    }

    private var stateColor: Color {
        switch service.state {
        case .running: return .green
        case .error: return .red
        default: return .secondary
        }
    }

    static func qrImage(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: output)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}
