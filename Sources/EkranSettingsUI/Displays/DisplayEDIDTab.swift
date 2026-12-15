import SwiftUI
import UniformTypeIdentifiers
import EkranCore

/// Displays › EDID: parsed identification data and a hex dump of the raw EDID.
struct DisplayEDIDTab: View {
    let info: DisplayInfo
    let refreshTick: Int

    @State private var parsed: EDIDInfo?
    @State private var raw: Data?
    @State private var loaded = false

    var body: some View {
        Group {
            if let data = raw, !data.isEmpty {
                Form {
                    if let parsed {
                        Section {
                            InfoGrid(rows: rows(for: parsed))
                        } header: {
                            Text("Identification")
                        } footer: {
                            SectionFooter("Decoded from the EDID base block. Click a value to copy it.")
                        }
                    }
                    hexSection(data)
                }
                .formStyle(.grouped)
            } else if loaded {
                ContentUnavailableView {
                    Label("No EDID Available", systemImage: "doc.questionmark")
                } description: {
                    Text(info.kind == .virtual || info.kind == .airPlay
                         ? "Virtual and AirPlay displays do not provide EDID data."
                         : "macOS did not expose EDID data for this display. Some adapters and docks do not pass it through.")
                }
            } else {
                ProgressView()
            }
        }
        .task(id: "\(info.id)-\(refreshTick)") {
            let service = Services.display
            parsed = service?.parsedEDID(for: info.id)
            raw = service?.edid(for: info.id) ?? parsed?.raw
            loaded = true
        }
    }

    private func hexSection(_ data: Data) -> some View {
        Section {
            MonospacedTextBox(text: Self.hexDump(data), height: hexBoxHeight(for: data))
            HStack {
                CopyButton("Copy Hex") {
                    data.map { String(format: "%02X", $0) }.joined(separator: " ")
                }
                Button {
                    save(data)
                } label: {
                    Label("Save EDID…", systemImage: "square.and.arrow.down")
                }
                Spacer()
                Text(sizeDescription(data))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Raw EDID")
        } footer: {
            SectionFooter("Offset, hexadecimal bytes and printable ASCII. Saved files (.bin) can be inspected with EDID editors or used to build display overrides.")
        }
    }

    private func rows(for edid: EDIDInfo) -> [InfoRow] {
        var rows: [InfoRow] = []
        rows.append(InfoRow("Manufacturer", edid.manufacturerID))
        rows.append(InfoRow("Product code", String(format: "0x%04X (%d)", edid.productCode, edid.productCode)))
        if edid.serialNumber != 0 { rows.append(InfoRow("Serial number", String(edid.serialNumber))) }
        if let name = edid.monitorName, !name.isEmpty { rows.append(InfoRow("Monitor name", name)) }
        if let serial = edid.monitorSerial, !serial.isEmpty { rows.append(InfoRow("Serial string", serial)) }
        rows.append(InfoRow(edid.week == 255 ? "Model year" : "Manufactured", manufactureDescription(edid)))
        rows.append(InfoRow("EDID version", edid.version))
        rows.append(InfoRow("Video input", edid.isDigital ? "Digital" : "Analog"))
        if edid.maxHorizontalSizeCM > 0 && edid.maxVerticalSizeCM > 0 {
            let diagonal = (Double(edid.maxHorizontalSizeCM * edid.maxHorizontalSizeCM + edid.maxVerticalSizeCM * edid.maxVerticalSizeCM)).squareRoot() / 2.54
            rows.append(InfoRow("Image size", String(format: "%d × %d cm (%.1f″)", edid.maxHorizontalSizeCM, edid.maxVerticalSizeCM, diagonal)))
        }
        if let gamma = edid.gamma { rows.append(InfoRow("Gamma", String(format: "%.2f", gamma))) }
        if let timing = edid.preferredTiming, !timing.isEmpty { rows.append(InfoRow("Preferred timing", timing)) }
        rows.append(InfoRow("Extension blocks", String(edid.extensionCount)))
        return rows
    }

    private func manufactureDescription(_ edid: EDIDInfo) -> String {
        if edid.week == 255 || edid.week == 0 { return String(edid.year) }
        return "Week \(edid.week), \(edid.year)"
    }

    private func sizeDescription(_ data: Data) -> String {
        let blocks = data.count / 128
        return "\(data.count) bytes · \(blocks) block\(blocks == 1 ? "" : "s")"
    }

    private func hexBoxHeight(for data: Data) -> CGFloat {
        let lines = (data.count + 15) / 16 + max(0, data.count / 128 - 1)
        return min(380, CGFloat(lines) * 14.5 + 20)
    }

    private func save(_ data: Data) {
        let base = (parsed?.monitorName ?? info.name).replacingOccurrences(of: "/", with: "-")
        FilePanels.save(title: "Save EDID", suggestedName: "\(base) EDID.bin", types: [.data]) { url in
            UIAction.run("Save EDID") {
                try data.write(to: url, options: .atomic)
                SettingsLog.info("Saved EDID of \(info.name) to \(url.path)")
                AppState.shared.notify("EDID saved to \(url.lastPathComponent)")
            }
        }
    }

    /// "0000  00 FF FF FF …  ........" lines with a blank line between 128-byte blocks.
    static func hexDump(_ data: Data) -> String {
        let bytes = [UInt8](data)
        var lines: [String] = []
        for offset in stride(from: 0, to: bytes.count, by: 16) {
            if offset > 0 && offset % 128 == 0 { lines.append("") }
            let chunk = bytes[offset..<min(offset + 16, bytes.count)]
            let hex = chunk.map { String(format: "%02X", $0) }.joined(separator: " ")
            let padded = hex.padding(toLength: 47, withPad: " ", startingAt: 0)
            let ascii = String(chunk.map { (0x20...0x7E).contains($0) ? Character(UnicodeScalar($0)) : "." })
            lines.append(String(format: "%04X  ", offset) + padded + "  " + ascii)
        }
        return lines.joined(separator: "\n")
    }
}
