import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @State private var model = PlayerModel()
    @State private var showImporter = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(spacing: 8) {
            PanelView(
                model: model,
                openFile: { showImporter = true }
            )
            .aspectRatio(PanelView.canvas.width / PanelView.canvas.height, contentMode: .fit)
            .layoutPriority(1)
            transcript
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear { model.restoreSession() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { model.persist() }
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.audio, .data],
            allowsMultipleSelection: true
        ) { result in
            guard case .success(let urls) = result else { return }
            open(urls)
        }
        .sheet(isPresented: Binding(get: { model.showAzureSettings }, set: { model.showAzureSettings = $0 })) {
            AzureSettingsView(onSaved: { model.generateSubtitles() })
        }
        .alert(
            "Subtitles",
            isPresented: Binding(
                get: { model.infoMessage != nil },
                set: { if !$0 { model.infoMessage = nil } }
            )
        ) {
            Button("OK") { model.infoMessage = nil }
        } message: {
            Text(model.infoMessage ?? "")
        }
        .alert(
            "Error",
            isPresented: Binding(
                get: { model.errorMessage != nil },
                set: { if !$0 { model.errorMessage = nil } }
            )
        ) {
            Button("OK") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    // MARK: Opening files

    private static let subtitleExtensions: Set<String> = ["srt", "lrc"]

    private func open(_ urls: [URL]) {
        func isSubtitle(_ u: URL) -> Bool { Self.subtitleExtensions.contains(u.pathExtension.lowercased()) }
        let audio = urls.filter { !isSubtitle($0) }
        let subtitles = urls.filter { isSubtitle($0) }
        for url in audio { model.loadAudio(from: url) }
        if subtitles.isEmpty, let last = audio.last { model.loadMatchingSubtitle(for: last) }
        for url in subtitles { model.loadSubtitle(from: url) }
    }

    // MARK: Subviews

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if model.cues.isEmpty {
                    VStack(spacing: 14) {
                        if model.isTranscribing {
                            ProgressView().tint(.white)
                            Text("Transcribing with Azure…")
                        } else if model.hasOriginal {
                            Text("Long-press here to generate subtitles with Azure")
                            Text("or open a .srt / .lrc file with the grey button")
                                .font(.footnote)
                            Button("Azure settings") { model.showAzureSettings = true }
                                .font(.footnote)
                                .buttonStyle(.bordered)
                                .tint(.gray)
                        } else {
                            Text("Open an audio file with the grey button")
                        }
                    }
                    .foregroundStyle(Color.white.opacity(0.4))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 40)
                }
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(model.cues) { cue in
                        let active = cue.id == model.currentCueID
                        let looping = cue.id == model.loopCueID
                        Text(cue.text)
                            .font(.body)
                            .foregroundStyle(active ? Color.white : Color.white.opacity(0.35))
                            .padding(.vertical, 2)
                            .padding(.leading, 12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .overlay(alignment: .leading) {
                                if looping { Capsule().fill(Color.orange).frame(width: 3) }
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if model.source == .original && !model.isRecording { model.seek(to: cue.start) }
                            }
                            .onLongPressGesture(minimumDuration: 0.4) { model.toggleCueLoop(cue) }
                            .id(cue.id)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 40)
            }
            .contentShape(Rectangle())
            .onLongPressGesture(minimumDuration: 0.6) {
                if model.cues.isEmpty { model.generateSubtitles() }
            }
            .onChange(of: model.currentCueID) { _, id in
                guard let id else { return }
                withAnimation(.easeInOut(duration: 0.25)) {
                    proxy.scrollTo(id, anchor: .center)
                }
            }
        }
    }
}
