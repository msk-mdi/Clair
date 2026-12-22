import SwiftUI
import UniformTypeIdentifiers

struct SyncSettingsSection: View {
    @Environment(SyncManager.self) private var sync
    @State private var showFolderPicker = false
    @State private var confirmTurnOff = false

    var body: some View {
        Section {
            if let folderName = sync.folderName {
                LabeledContent("Folder", value: folderName)
                LabeledContent("Last Synced") {
                    if sync.isSyncing {
                        ProgressView()
                    } else if let date = sync.lastSyncedAt {
                        Text(date, format: .relative(presentation: .named))
                    } else {
                        Text("Never")
                    }
                }
                if !sync.otherDevices.isEmpty {
                    LabeledContent("Other Devices", value: sync.otherDevices.joined(separator: ", "))
                }
                if let message = sync.statusMessage {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
                Button("Sync Now") { sync.sync() }
                    .disabled(sync.isSyncing)
                Button("Change Folder") { showFolderPicker = true }
                Button("Turn Off Sync", role: .destructive) { confirmTurnOff = true }
                    .confirmationDialog("Turn off sync on this device?", isPresented: $confirmTurnOff, titleVisibility: .visible) {
                        Button("Turn Off Sync", role: .destructive) { sync.turnOff() }
                    } message: {
                        Text("Your library stays on this device, and the files in the folder are kept.")
                    }
            } else {
                Button {
                    showFolderPicker = true
                } label: {
                    Label("Choose Sync Folder", systemImage: "folder.badge.gearshape")
                }
                if let message = sync.statusMessage {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }
        } header: {
            Text("Sync")
                .fileImporter(isPresented: $showFolderPicker, allowedContentTypes: [.folder]) { result in
                    if case .success(let url) = result { sync.chooseFolder(url) }
                }
        } footer: {
            Text("Pick the same iCloud Drive folder on each device to share history, playlists and subscriptions. Clair syncs when you open or leave the app. Downloads and settings aren't synced.")
        }
    }
}
