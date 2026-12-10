//
//  RemotePlaySettings.swift
//  PlayCover
//

import SwiftUI

struct RemotePlaySettings: View {
    public static var shared = RemotePlaySettings()

    @AppStorage(RemotePlayService.pathKey) private var path = RemotePlayService.defaultPath

    var body: some View {
        VStack(alignment: .leading) {
            Text("preferences.remoteplay.path")
            TextField("", text: $path)
                .textFieldStyle(.roundedBorder)
            Text("preferences.remoteplay.pathHint")
                .font(.caption)
                .foregroundColor(.secondary)
            Spacer()
        }
        .padding(30)
        .frame(width: 600, height: 160, alignment: .center)
    }
}
