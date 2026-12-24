import SwiftUI

struct MixerView: View {
    @ObservedObject var model: MixerModel

    var body: some View {
        ZStack {
            MixerBackdrop()

            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    ForEach(model.faders) { fader in
                        MixerChannelStrip(
                            fader: fader,
                            isConnected: model.isConnected,
                            onDragStart: {
                                Task {
                                    await model.beginVolumeChange(faderIndex: fader.id)
                                }
                            },
                            onDragChange: { db in
                                Task {
                                    await model.setVolume(faderIndex: fader.id, db: db)
                                }
                            },
                            onDragEnd: {
                                Task {
                                    await model.endVolumeChange(faderIndex: fader.id)
                                }
                            },
                            onToggleSolo: {
                                Task {
                                    await model.toggleSolo(faderIndex: fader.id)
                                }
                            },
                            onToggleMute: {
                                Task {
                                    await model.toggleMute(faderIndex: fader.id)
                                }
                            }
                        )

                        if fader.id != model.faders.count - 1 {
                            Rectangle()
                                .fill(.white.opacity(0.08))
                                .frame(width: 1)
                                .padding(.vertical, 18)
                        }
                    }
                }
                .padding(8)

                HStack(spacing: 12) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(model.isConnected ? .green : .red)
                            .frame(width: 8, height: 8)

                        Text(model.isConnected ? "Connected to SpliceKit bridge" : "Disconnected from SpliceKit bridge")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.32))
                            .lineLimit(1)
                    }

                    if let error = model.lastError {
                        Text(error)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.red.opacity(0.8))
                            .lineLimit(1)
                    }

                    Spacer()

                    Label(model.isTransportPlaying ? "Playing" : "Stopped",
                          systemImage: model.isTransportPlaying ? "play.fill" : "pause.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.32))

                    Text(timecodeString(seconds: model.playheadSeconds, frameRate: model.frameRate))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.34))

                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 18, weight: .light))
                        .foregroundStyle(.white.opacity(0.18))
                }
                .padding(.horizontal, 22)
                .padding(.bottom, 16)
            }
            .frame(minWidth: 1008, minHeight: 688)
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.22, green: 0.22, blue: 0.24),
                                Color(red: 0.16, green: 0.16, blue: 0.18)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .strokeBorder(.white.opacity(0.09), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.35), radius: 30, y: 20)
            )
        }
        .frame(minWidth: 1036, minHeight: 742)
    }

    private func timecodeString(seconds: Double, frameRate: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "--:--:--:--" }
        let wholeSeconds = Int(seconds)
        let hours = wholeSeconds / 3600
        let minutes = (wholeSeconds / 60) % 60
        let secs = wholeSeconds % 60
        let frames = frameRate > 0
            ? max(0, Int(((seconds - floor(seconds)) * frameRate).rounded(.down)))
            : 0
        return String(format: "%02d:%02d:%02d:%02d", hours, minutes, secs, frames)
    }
}

private struct MixerBackdrop: View {
    var body: some View {
        LinearGradient(
            colors: [
                Color(red: 0.09, green: 0.09, blue: 0.11),
                Color(red: 0.13, green: 0.12, blue: 0.16)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        .overlay {
            Circle()
                .fill(.white.opacity(0.03))
                .frame(width: 520, height: 520)
                .blur(radius: 100)
                .offset(x: -160, y: -180)
        }
        .ignoresSafeArea()
    }
}
