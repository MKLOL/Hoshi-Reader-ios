//
//  HttpSyncSettingsView.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
import SwiftUI

struct HttpSyncSettingsView: View {
    @State private var store = HttpSyncSettingsStore.shared
    @State private var manager = HttpSyncManager.shared
    @State private var tokenField = ""
    @State private var connectionTask: Task<Void, Never>?
    @State private var accessError: String?
    @State private var showErrorDetails = false
    @State private var interrupted = HttpSyncDownloadCache.Summary()
    @State private var cleaning = false
    @State private var starting = false

    var body: some View {
        Form {
            if store.isConfigured {
                Section {
                    LabeledContent("Server", value: "dragos.games")
                    Button("Disconnect this device", role: .destructive) {
                        do {
                            try store.disconnect()
                            manager.cancelSync()
                            accessError = nil
                        } catch { accessError = error.localizedDescription }
                    }
                }
            } else {
                Section {
                    SecureField("Library token", text: $tokenField)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(connectionTask != nil)
                    Button {
                        connect()
                    } label: {
                        HStack {
                            Text("Connect")
                            if connectionTask != nil { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(tokenField.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || connectionTask != nil)
                } footer: {
                    Text("Connect to the private library on dragos.games. Books, reading activity, preferences and translation history, including saved image crops, can sync with other devices using this token.")
                }
            }
            if let accessError { Text(accessError).foregroundStyle(.red) }
            if store.isConfigured {
                Section {
                    Label("Reading progress syncs automatically", systemImage: "arrow.triangle.2.circlepath")
                } footer: {
                    Text("Page turns, reading statistics and translation replies sync while this device is connected.")
                }

                Section {
                    Button {
                        starting = true
                        Task { await manager.syncNow(); starting = false }
                    } label: {
                        HStack {
                            Text("Sync now")
                            Spacer()
                            if manager.isSyncing || starting { ProgressView() }
                        }
                    }
                    .disabled(manager.isSyncing || starting || !store.isConfigured)

                    if manager.isSyncing, let progress = manager.progress {
                        HttpSyncProgressView(progress: progress, transfer: manager.transferProgress)
                    }
                    if manager.isSyncing || starting {
                        Button("Cancel sync", role: .cancel) { manager.cancelSync() }
                    }
                } footer: {
                    statusFooter
                }

                Section {
                    LabeledContent("Unused transfers", value: "\(interrupted.count)")
                    LabeledContent("Storage", value: ByteCountFormatter.string(fromByteCount: interrupted.bytes, countStyle: .file))
                    Button("Remove unused transfers", role: .destructive) {
                        cleaning = true
                        Task {
                            _ = await manager.cleanInterruptedDownloads()
                            interrupted = await manager.interruptedDownloadSummary()
                            cleaning = false
                        }
                    }
                    .disabled(cleaning || interrupted.count == 0)
                } header: { Text("Interrupted downloads") }
                  footer: { Text("Interrupted books resume on the next sync. Active transfers are kept; unused transfers older than a week are removed automatically.") }

                if !manager.lastErrors.isEmpty {
                    Section {
                        DisclosureGroup("Sync errors (\(manager.lastErrors.count))", isExpanded: $showErrorDetails) {
                            ForEach(Array(manager.lastErrors.enumerated()), id: \.offset) { _, error in
                                Text(error)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Private library")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            connectionTask?.cancel()
            guard store.isConfigured else { return }
            manager.syncInBackground()
            HttpStatisticsLane.shared.schedule(flush: true)
        }
        .task(id: store.isConfigured) {
            if store.isConfigured { interrupted = await manager.interruptedDownloadSummary() }
        }
        .onChange(of: manager.isSyncing) { _, _ in
            Task { interrupted = await manager.interruptedDownloadSummary() }
        }
    }

    private func connect() {
        accessError = nil
        connectionTask = Task {
            defer { connectionTask = nil }
            do {
                try await store.connect(tokenField)
                tokenField = ""
                await manager.syncNow()
            } catch is CancellationError {
            } catch let error as PodcastHTTPError where [401, 403].contains(error.status) {
                accessError = "The server did not accept this token."
            } catch {
                accessError = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private var statusFooter: some View {
        if let error = manager.lastError {
            Text(error).foregroundStyle(.red)
        } else if let status = manager.lastStatus {
            Text("Last sync: \(status)")
        }
    }

}

struct HttpSyncProgressView: View {
    let progress: HttpSyncProgress
    var transfer: HttpSyncTransferProgress? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let fraction = progress.fraction {
                ProgressView(value: fraction)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            if let transfer {
                if let fraction = transfer.fraction { ProgressView(value: fraction) }
                Text(transfer.label).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Text(progress.message)
                .font(.subheadline)
                .foregroundStyle(.primary)
            if let detail = progress.detail, !detail.isEmpty {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}
