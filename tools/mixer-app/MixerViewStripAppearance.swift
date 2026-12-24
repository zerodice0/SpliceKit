// Defines mixer channel palettes and status indicators.

import SwiftUI

struct MixerStatusTile: View {
    let title: String
    let isOn: Bool
    let accent: Color
    let isDimmed: Bool

    var body: some View {
        Text(title)
            .font(.system(size: title.count > 2 ? 8.5 : 10, weight: .semibold, design: .rounded))
            .frame(width: 34, height: 28)
            .foregroundStyle(isOn ? accent.opacity(0.98) : .white.opacity(isDimmed ? 0.24 : 0.58))
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(isOn ? 0.22 : 0.14),
                                Color.black.opacity(isOn ? 0.34 : 0.25)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isOn ? accent.opacity(0.9) : .white.opacity(0.12), lineWidth: 1)
            )
            .overlay(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(accent.opacity(isOn ? 0.16 : 0))
                    .frame(height: 10)
                    .blur(radius: 6)
                    .padding(.horizontal, 4)
            }
            .shadow(color: .black.opacity(0.35), radius: 5, y: 3)
    }
}

struct MixerStatusButton: View {
    let title: String
    let isOn: Bool
    let accent: Color
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: title.count > 3 ? 7.8 : 8.5, weight: .semibold, design: .rounded))
                .frame(width: 34, height: 28)
                .foregroundStyle(isOn ? accent.opacity(0.98) : .white.opacity(isEnabled ? 0.58 : 0.24))
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(isOn ? 0.22 : 0.14),
                                    Color.black.opacity(isOn ? 0.34 : 0.25)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(isOn ? accent.opacity(0.9) : .white.opacity(0.12), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
    }
}

struct MixerStripPalette {
    let accent: Color
    let glow: Color
    let edgeColor: Color
    let stripBackground: [Color]
    let displayBackground: [Color]
    let displayText: Color
    let secondaryText: Color
    let symbol: String

    static func make(for fader: FaderState) -> MixerStripPalette {
        guard fader.isActive else {
            return MixerStripPalette(
                accent: .white.opacity(0.3),
                glow: .white,
                edgeColor: .white,
                stripBackground: [
                    Color(red: 0.22, green: 0.22, blue: 0.24),
                    Color(red: 0.18, green: 0.18, blue: 0.20),
                    Color(red: 0.15, green: 0.15, blue: 0.17)
                ],
                displayBackground: [Color.white.opacity(0.08), Color.white.opacity(0.02)],
                displayText: .white.opacity(0.28),
                secondaryText: .white.opacity(0.18),
                symbol: "slider.horizontal.3"
            )
        }

        let accent = Color(hex: fader.roleColorHex) ?? defaultAccent(for: fader.role)
        switch category(for: fader.role) {
        case .dialogue:
            return MixerStripPalette(
                accent: accent,
                glow: accent,
                edgeColor: accent,
                stripBackground: [
                    Color(red: 0.34, green: 0.31, blue: 0.18),
                    Color(red: 0.22, green: 0.20, blue: 0.13),
                    Color(red: 0.14, green: 0.14, blue: 0.15)
                ],
                displayBackground: [Color(red: 0.35, green: 0.29, blue: 0.12), Color(red: 0.17, green: 0.15, blue: 0.10)],
                displayText: accent,
                secondaryText: accent.opacity(0.88),
                symbol: "speaker.wave.2.fill"
            )
        case .music:
            return MixerStripPalette(
                accent: accent,
                glow: accent,
                edgeColor: accent,
                stripBackground: [
                    Color(red: 0.10, green: 0.24, blue: 0.18),
                    Color(red: 0.11, green: 0.16, blue: 0.16),
                    Color(red: 0.12, green: 0.14, blue: 0.15)
                ],
                displayBackground: [Color(red: 0.11, green: 0.38, blue: 0.24), Color(red: 0.07, green: 0.18, blue: 0.15)],
                displayText: accent,
                secondaryText: accent.opacity(0.88),
                symbol: "music.note"
            )
        case .effects:
            return MixerStripPalette(
                accent: accent,
                glow: accent,
                edgeColor: accent,
                stripBackground: [
                    Color(red: 0.23, green: 0.16, blue: 0.28),
                    Color(red: 0.16, green: 0.14, blue: 0.20),
                    Color(red: 0.12, green: 0.12, blue: 0.15)
                ],
                displayBackground: [Color(red: 0.31, green: 0.18, blue: 0.39), Color(red: 0.16, green: 0.12, blue: 0.25)],
                displayText: accent,
                secondaryText: accent.opacity(0.88),
                symbol: "waveform"
            )
        case .generic:
            return MixerStripPalette(
                accent: accent,
                glow: accent,
                edgeColor: accent,
                stripBackground: [
                    Color(red: 0.18, green: 0.20, blue: 0.27),
                    Color(red: 0.14, green: 0.15, blue: 0.20),
                    Color(red: 0.12, green: 0.12, blue: 0.16)
                ],
                displayBackground: [accent.opacity(0.34), accent.opacity(0.16)],
                displayText: accent,
                secondaryText: accent.opacity(0.88),
                symbol: "slider.horizontal.3"
            )
        }
    }

    private enum RoleCategory {
        case dialogue
        case music
        case effects
        case generic
    }

    private static func category(for role: String?) -> RoleCategory {
        let lowercased = role?.lowercased() ?? ""
        if lowercased.contains("dialogue") { return .dialogue }
        if lowercased.contains("music") { return .music }
        if lowercased.contains("effect") { return .effects }
        return .generic
    }

    private static func defaultAccent(for role: String?) -> Color {
        switch category(for: role) {
        case .dialogue:
            return Color(red: 0.94, green: 0.78, blue: 0.38)
        case .music:
            return Color(red: 0.34, green: 0.86, blue: 0.56)
        case .effects:
            return Color(red: 0.77, green: 0.46, blue: 0.96)
        case .generic:
            return Color(red: 0.42, green: 0.76, blue: 0.98)
        }
    }
}

private extension Color {
    init?(hex: String?) {
        guard var raw = hex?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }

        raw = raw.replacingOccurrences(of: "#", with: "")
        guard raw.count == 6, let value = Int(raw, radix: 16) else {
            return nil
        }

        let red = Double((value >> 16) & 0xFF) / 255.0
        let green = Double((value >> 8) & 0xFF) / 255.0
        let blue = Double(value & 0xFF) / 255.0
        self = Color(red: red, green: green, blue: blue)
    }
}
