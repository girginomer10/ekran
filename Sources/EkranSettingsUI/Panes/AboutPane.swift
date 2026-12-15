import SwiftUI
import AppKit
import EkranCore

/// About: app identity, version and a compact feature overview.
struct AboutPane: View {
    @ObservedObject private var state = AppState.shared

    private static let features: [String] = [
        "Virtual screens",
        "HiDPI on any display",
        "Hardware brightness (DDC/CI)",
        "Contrast, volume and input",
        "Software dimming",
        "Combined brightness",
        "XDR / HDR brightness boost",
        "Resolutions and hidden modes",
        "Refresh rate switching",
        "Rotation and mirroring",
        "Arrangement and main display",
        "Soft disconnect and reconnect",
        "HDR and reference presets",
        "Color adjustments and profiles",
        "Picture in Picture and streaming",
        "Media keys and on-screen display",
        "Global keyboard shortcuts",
        "Presets and protection",
        "Automation rules",
        "Command line and URL scheme",
        "Display overrides",
        "Sidecar and EDID details",
    ]

    var body: some View {
        Form {
            Section {
                VStack(spacing: 10) {
                    Image(systemName: "display.2")
                        .font(.system(size: 68, weight: .light))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(Color.accentColor)
                        .padding(.top, 8)
                    Text(EkranApp.name)
                        .font(.system(size: 30, weight: .semibold))
                    Text(versionText)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Text("Ekran is a menu bar display manager for macOS. It creates virtual screens, unlocks HiDPI and hidden resolutions on any display, controls brightness, contrast, volume and input of external monitors over DDC/CI, dims and boosts beyond the usual limits, arranges, mirrors and disconnects displays, mirrors screens into Picture in Picture windows, and automates all of it with presets, rules, shortcuts, the command line and URLs.")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 540)
                    HStack(spacing: 18) {
                        Link("Source Code", destination: EkranApp.sourceURL)
                        Link("MIT License", destination: EkranApp.licenseURL)
                    }
                    .padding(.bottom, 6)
                }
                .frame(maxWidth: .infinity)
            }
            Section("Features") {
                LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)],
                          alignment: .leading, spacing: 8) {
                    ForEach(Self.features, id: \.self) { feature in
                        Label {
                            Text(feature)
                        } icon: {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.vertical, 4)
            }
            Section {
                LabeledContent("Version", value: EkranApp.version)
                LabeledContent("Build", value: EkranApp.build)
                LabeledContent("macOS", value: ProcessInfo.processInfo.operatingSystemVersionString)
                LabeledContent("Displays", value: displaySummary)
                HStack {
                    Spacer()
                    CopyButton("Copy System Information") { diagnostics }
                }
            } header: {
                Text("System")
            } footer: {
                SectionFooter("Include the copied system information when you report a problem.")
            }
        }
        .formStyle(.grouped)
    }

    private var versionText: String {
        "Version \(EkranApp.version) (\(EkranApp.build))"
    }

    private var displaySummary: String {
        let count = state.visibleDisplays.count
        let virtualCount = state.visibleDisplays.filter(\.isVirtual).count
        var text = count == 1 ? "1 display" : "\(count) displays"
        if virtualCount > 0 { text += " (\(virtualCount) virtual)" }
        return text
    }

    private var diagnostics: String {
        var lines = [
            "\(EkranApp.name) \(versionText)",
            "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
        ]
        #if arch(arm64)
        lines.append("Architecture: Apple silicon")
        #else
        lines.append("Architecture: Intel")
        #endif
        for info in state.displays {
            var parts = ["\(info.name) [\(info.kind.label)]", "ID \(info.id)"]
            if let mode = info.currentMode {
                parts.append("\(mode.width)x\(mode.height)\(mode.isHiDPI ? " HiDPI" : "") @ \(mode.refreshLabel)")
                parts.append("pixels \(mode.pixelWidth)x\(mode.pixelHeight)")
            }
            if let transport = info.transport { parts.append(transport) }
            if info.isMain { parts.append("main") }
            if info.isMirror { parts.append("mirror") }
            if info.supportsHDR { parts.append(info.isHDREnabled ? "HDR on" : "HDR off") }
            if state.hiDPIMirrors[info.id] != nil { parts.append("HiDPI mirroring") }
            lines.append("- " + parts.joined(separator: ", "))
        }
        for disconnected in state.disconnectedDisplays {
            lines.append("- \(disconnected.name): disconnected by Ekran")
        }
        return lines.joined(separator: "\n")
    }
}
