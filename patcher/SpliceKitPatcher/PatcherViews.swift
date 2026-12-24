// Presents patcher status, progress, logs, and update controls.

import SwiftUI
import AppKit
import Sparkle

// MARK: - SwiftUI Views

struct ContentView: View {
    @StateObject private var model = PatcherModel()
    private let updaterController = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)

    var body: some View {
        VStack(spacing: 0) {
            // Header
            headerView

            Divider()

            // Main content
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    statusCard
                    if model.isPatching {
                        progressView
                    }
                    if !model.log.isEmpty {
                        logView
                    }
                }
                .padding(20)
            }

            Divider()

            // Action buttons
            actionBar
        }
        .frame(width: 580, height: 620)
        .clipped()
    }

    // MARK: - Header

    var headerView: some View {
        HStack(spacing: 12) {
            Image(systemName: "film.stack")
                .font(.system(size: 32))
                .foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text("SpliceKit Patcher")
                    .font(.title2.bold())
                Text("Direct programmatic control of Final Cut Pro")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                updaterController.updater.checkForUpdates()
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .help("Check for Updates")
            Text("v\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?")")
                .font(.caption)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.blue.opacity(0.1))
                .cornerRadius(4)
        }
        .padding(16)
        .background(.bar)
    }

    // MARK: - Status Card

    var statusCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                statusIcon
                VStack(alignment: .leading, spacing: 2) {
                    Text(statusTitle).font(.headline)
                    Text(statusSubtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if model.status != .notInstalled && model.status != .unknown {
                    Circle()
                        .fill(model.bridgeConnected ? .green : .orange)
                        .frame(width: 10, height: 10)
                    Text(model.bridgeConnected ? "Connected" : "Not Running")
                        .font(.caption)
                        .foregroundStyle(model.bridgeConnected ? .green : .orange)
                }
            }

            if model.hasBothEditions {
                HStack(spacing: 6) {
                    Text("Edition:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("", selection: Binding(
                        get: { model.sourceApp },
                        set: { model.switchEdition(to: $0) }
                    )) {
                        ForEach(model.availableEditions, id: \.path) { edition in
                            Text(edition.label).tag(edition.path)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                }
            }

            if model.status == .fcpUpdateAvailable && !model.stockFcpVersion.isEmpty {
                Label("Modded copy v\(model.fcpVersion) \u{2192} Stock v\(model.stockFcpVersion)", systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if !model.fcpVersion.isEmpty {
                Label("\((model.sourceApp as NSString).lastPathComponent.replacingOccurrences(of: ".app", with: "")) v\(model.fcpVersion)", systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let err = model.errorMessage {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(8)
                    .background(.red.opacity(0.1))
                    .cornerRadius(6)
            }
        }
        .padding(16)
        .background(.background)
        .cornerRadius(10)
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.separator))
    }

    var statusIcon: some View {
        Group {
            switch model.status {
            case .current:
                Image(systemName: "checkmark.seal.fill")
                    .foregroundStyle(.green)
                    .font(.title)
            case .updateAvailable:
                Image(systemName: "arrow.up.circle.fill")
                    .foregroundStyle(.blue)
                    .font(.title)
            case .fcpUpdateAvailable:
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.title)
            case .notInstalled:
                Image(systemName: "wrench.and.screwdriver")
                    .foregroundStyle(.orange)
                    .font(.title)
            case .unknown:
                Image(systemName: "questionmark.circle")
                    .foregroundStyle(.secondary)
                    .font(.title)
            }
        }
    }

    var statusTitle: String {
        switch model.status {
        case .current: return "SpliceKit Installed"
        case .updateAvailable: return "SpliceKit Update Available"
        case .fcpUpdateAvailable: return "Final Cut Pro Updated"
        case .notInstalled: return "Not Patched"
        case .unknown: return "Checking..."
        }
    }

    var statusSubtitle: String {
        switch model.status {
        case .current: return model.moddedApp
        case .updateAvailable: return "A newer version of SpliceKit is ready to install."
        case .fcpUpdateAvailable: return "Final Cut Pro has been updated. Rebuild the modded copy."
        case .notInstalled: return "Ready to patch Final Cut Pro"
        case .unknown: return ""
        }
    }

    // MARK: - Progress

    var progressView: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(PatchStep.allCases, id: \.self) { step in
                if step == .done { EmptyView() }
                else {
                    HStack(spacing: 8) {
                        if model.completedSteps.contains(step) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        } else if model.currentStep == step {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "circle")
                                .foregroundStyle(.secondary)
                        }
                        Text(step.rawValue)
                            .font(.callout)
                            .foregroundStyle(model.currentStep == step ? .primary : .secondary)
                    }
                }
            }
        }
        .padding(16)
        .background(.background)
        .cornerRadius(10)
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.separator))
    }

    // MARK: - Log

    var logView: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Log")
                .font(.caption.bold())
                .foregroundStyle(.secondary)
            ScrollView {
                Text(model.log)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 150)
        }
        .padding(12)
        .background(Color(nsColor: .textBackgroundColor))
        .cornerRadius(8)
    }

    // MARK: - Action Bar

    var actionBar: some View {
        HStack(spacing: 12) {
            if model.status != .notInstalled && model.status != .unknown {
                Button(role: .destructive) {
                    model.uninstall()
                } label: {
                    Label("Uninstall", systemImage: "trash")
                }
                .disabled(model.isPatching)

                Spacer()

                Button {
                    model.checkStatus()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(model.isPatching)

                if model.status == .updateAvailable {
                    Button {
                        model.launch()
                    } label: {
                        Label("Launch FCP", systemImage: "play.fill")
                    }
                    .disabled(model.isPatching)

                    Button {
                        model.updateSpliceKit()
                    } label: {
                        Label("Update SpliceKit", systemImage: "arrow.up.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isPatching)
                } else if model.status == .fcpUpdateAvailable {
                    Button {
                        model.launch()
                    } label: {
                        Label("Launch FCP", systemImage: "play.fill")
                    }
                    .disabled(model.isPatching)

                    Button {
                        model.rebuildModdedApp()
                    } label: {
                        Label("Rebuild", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isPatching)
                } else {
                    Button {
                        model.launch()
                    } label: {
                        Label("Launch FCP", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isPatching)
                }
            } else {
                Spacer()

                Button {
                    model.patch()
                } label: {
                    Label(model.isPatching ? "Patching..." : "Patch Final Cut Pro",
                          systemImage: "hammer.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(model.isPatching)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }
}

// MARK: - Sparkle Auto-Update (via appcast feed)

final class CheckForUpdatesViewModel: ObservableObject {
    @Published var canCheckForUpdates = false

    init(updater: SPUUpdater) {
        updater.publisher(for: \.canCheckForUpdates)
            .assign(to: &$canCheckForUpdates)
    }
}

struct CheckForUpdatesView: View {
    @ObservedObject var viewModel: CheckForUpdatesViewModel
    let updater: SPUUpdater

    var body: some View {
        Button("Check for Updates…", action: updater.checkForUpdates)
            .disabled(!viewModel.canCheckForUpdates)
    }
}
