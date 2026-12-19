import AppKit
import SwiftUI

// MARK: menu bar

struct MenuBarContent: View {
    @ObservedObject var recorder: RecorderModel
    @ObservedObject var auto: AutoRecorder
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        switch recorder.mode {
        case .recording:
            Text("● Recording · \(compactDuration(recorder.elapsed))")
            if let title = recorder.activeTitle { Text(title) }
            Button("Stop recording") { recorder.stop() }.keyboardShortcut("s")
        case .finishing(let title):
            Text("Finishing \(title)…")
        case .failed(let message):
            Text(message.split(separator: "\n").first.map(String.init) ?? message)
            Button("Dismiss") { recorder.clearError() }
            Button("Start recording") { recorder.start() }
        case .idle:
            Button("Start recording") { recorder.start() }.keyboardShortcut("r")
        }
        if !recorder.pipelineStatus.isEmpty { Text(recorder.pipelineStatus) }
        Divider()
        Toggle("Record meetings automatically", isOn: $auto.enabled)
        if auto.needsPermission {
            Button("Auto-record needs Screen Recording permission…") { NSWorkspace.shared.open(Permissions.screenSettingsURL) }
        }
        Divider()
        Button("Open Personal Assistant") {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "library")
        }.keyboardShortcut("o")
        SettingsLink { Text("Settings…") }.keyboardShortcut(",")
        Divider()
        Button("Quit") {
            if recorder.isRecording { recorder.stop() }
            DispatchQueue.main.asyncAfter(deadline: .now() + (recorder.isRecording ? 3 : 0)) { NSApp.terminate(nil) }
        }.keyboardShortcut("q")
    }
}

struct MenuBarLabel: View {
    @ObservedObject var recorder: RecorderModel
    var body: some View {
        if recorder.isRecording {
            HStack(spacing: 3) {
                Image(systemName: "record.circle.fill")
                Text(compactDuration(recorder.elapsed)).monospacedDigit()
            }
        } else if recorder.isFinishing || !recorder.pipelineStatus.isEmpty {
            Image(systemName: "waveform.badge.magnifyingglass")
        } else {
            Image(systemName: "waveform")
        }
    }
}

// MARK: main window

struct LibraryWindow: View {
    @ObservedObject var recorder: RecorderModel
    @ObservedObject var library: Library
    @State private var selection: Set<String> = []
    @State private var pendingDelete: [Recording] = []
    private var single: String? { selection.count == 1 ? selection.first : nil }
    private static let liveID = "__live__"

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                if recorder.isRecording {
                    Section("Now") {
                        HStack {
                            Image(systemName: "record.circle.fill").foregroundStyle(.red)
                            VStack(alignment: .leading) {
                                Text(recorder.activeTitle ?? "Recording").lineLimit(1)
                                Text(compactDuration(recorder.elapsed)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                            }
                        }.tag(Self.liveID)
                    }
                }
                ForEach(library.grouped, id: \.0) { group in
                    Section(group.0) {
                        ForEach(group.1) { r in
                            RecordingRow(recording: r).tag(r.id)
                                .contextMenu {
                                    let targets = selection.contains(r.id) ? library.recordings.filter { selection.contains($0.id) } : [r]
                                    if let note = r.notePath, targets.count == 1 {
                                        Button("Open note") { NSWorkspace.shared.open(URL(fileURLWithPath: note)) }
                                    }
                                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(targets.map(\.dir)) }
                                    Divider()
                                    Button(targets.count == 1 ? "Delete…" : "Delete \(targets.count) meetings…", role: .destructive) {
                                        pendingDelete = targets
                                    }
                                }
                        }
                    }
                }
            }
            .searchable(text: $library.search, placement: .sidebar, prompt: "Search meetings")
            .navigationSplitViewColumnWidth(min: 240, ideal: 290)
            .safeAreaInset(edge: .bottom) { RecordBar(recorder: recorder) }
        } detail: {
            if single == Self.liveID, recorder.isRecording {
                LiveView(recorder: recorder)
            } else if let id = single, let r = library.recordings.first(where: { $0.id == id }) {
                RecordingDetail(recording: r, recorder: recorder) { pendingDelete = [r] }
            } else if selection.count > 1 {
                ContentUnavailableView {
                    Label("\(selection.count) meetings selected", systemImage: "square.stack")
                } actions: {
                    Button("Delete \(selection.count) meetings…", role: .destructive) {
                        pendingDelete = library.recordings.filter { selection.contains($0.id) }
                    }
                }
            } else if recorder.isRecording {
                LiveView(recorder: recorder)
            } else {
                ContentUnavailableView("No meeting selected", systemImage: "waveform",
                                       description: Text("Start a recording, or pick a meeting from the list."))
            }
        }
        .frame(minWidth: 820, minHeight: 520)
        .onAppear { library.reload() }
        .onReceive(Timer.publish(every: 20, on: .main, in: .common).autoconnect()) { _ in library.reload() }
        .onChange(of: recorder.isRecording) { _, now in if now { selection = [Self.liveID] } }
        .onDeleteCommand {
            let targets = library.recordings.filter { selection.contains($0.id) }
            if !targets.isEmpty { pendingDelete = targets }
        }
        .confirmationDialog(deleteTitle, isPresented: Binding(get: { !pendingDelete.isEmpty }, set: { if !$0 { pendingDelete = [] } })) {
            Button("Move to Trash", role: .destructive) {
                library.delete(pendingDelete)
                selection.subtract(pendingDelete.map(\.id))
                pendingDelete = []
            }
            Button("Cancel", role: .cancel) { pendingDelete = [] }
        } message: {
            Text("The audio, transcript and note go to the Trash, so you can still put them back from there.")
        }
    }
}

extension LibraryWindow {
    var deleteTitle: String {
        pendingDelete.count == 1 ? "Delete “\(pendingDelete[0].title)”?" : "Delete \(pendingDelete.count) meetings?"
    }
}

struct RecordingRow: View {
    let recording: Recording
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(recording.title).lineLimit(1)
            HStack(spacing: 6) {
                Text(recording.startedAt, style: .time)
                if let d = recording.durationSec { Text("· \(compactDuration(d))") }
                StageBadge(stage: recording.stage)
            }.font(.caption).foregroundStyle(.secondary)
        }.padding(.vertical, 2)
    }
}

struct StageBadge: View {
    let stage: Pipeline.Stage
    var body: some View {
        switch stage {
        case .done: EmptyView()
        case .recording: Text("· recording").foregroundStyle(.red)
        case .transcribing: Text("· transcribing…")
        case .summarizing: Text("· summarizing…")
        case .writingNote: Text("· saving…")
        case .failed: Text("· needs retry").foregroundStyle(.orange)
        }
    }
}

struct RecordBar: View {
    @ObservedObject var recorder: RecorderModel
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if case .failed(let message) = recorder.mode {
                Text(message).font(.caption).foregroundStyle(.red).lineLimit(4)
                HStack {
                    if let url = recorder.failedSettingsURL { Button("Open Settings") { NSWorkspace.shared.open(url) } }
                    Button("Dismiss") { recorder.clearError() }
                }.controlSize(.small)
            }
            if !recorder.pipelineStatus.isEmpty {
                Text(recorder.pipelineStatus).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Group {
                if recorder.isRecording {
                    Button { recorder.stop() } label: {
                        Label("Stop · \(compactDuration(recorder.elapsed))", systemImage: "stop.fill").frame(maxWidth: .infinity)
                    }.tint(.red)
                } else {
                    Button { recorder.start() } label: {
                        Label(recorder.isFinishing ? "Finishing…" : "Record", systemImage: "record.circle").frame(maxWidth: .infinity)
                    }.disabled(recorder.isFinishing)
                }
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
        }
        .padding(12)
        .background(.bar)
    }
}

// MARK: live

struct LiveView: View {
    @ObservedObject var recorder: RecorderModel
    @State private var draft = ""
    @State private var editing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Recording", systemImage: "record.circle.fill").foregroundStyle(.red).font(.callout.weight(.semibold))
                    Text(compactDuration(recorder.elapsed)).monospacedDigit().foregroundStyle(.secondary)
                    Spacer()
                    Button("Stop") { recorder.stop() }.buttonStyle(.borderedProminent).tint(.red)
                }
                if editing {
                    HStack {
                        TextField("Meeting name", text: $draft).textFieldStyle(.roundedBorder)
                            .onSubmit { recorder.rename(to: draft); editing = false }
                        Button("Save") { recorder.rename(to: draft); editing = false }
                        Button("Cancel") { editing = false }
                    }
                } else {
                    Button { draft = recorder.activeTitle ?? ""; editing = true } label: {
                        HStack(alignment: .firstTextBaseline) {
                            Text(recorder.activeTitle ?? "Meeting in progress").font(.title.weight(.semibold))
                            Image(systemName: "pencil").foregroundStyle(.secondary)
                        }
                    }.buttonStyle(.plain).help("Rename this meeting")
                }
                HStack(spacing: 16) {
                    level("Meeting audio", recorder.systemFrames)
                    level("Microphone", recorder.micFrames)
                    if let event = recorder.calendarEvent, !event.attendees.isEmpty {
                        Label(event.attendees.joined(separator: ", "), systemImage: "person.2").lineLimit(1)
                    }
                }.font(.caption).foregroundStyle(.secondary)
            }.padding(20)
            Divider()
            LiveTranscriptPane(store: recorder.liveStore)
        }
    }

    private func level(_ label: String, _ frames: Int64) -> some View {
        Label(frames > 0 ? label : "Waiting for \(label.lowercased())", systemImage: frames > 0 ? "waveform" : "clock")
    }
}

struct LiveTranscriptPane: View {
    @ObservedObject var store: LiveTranscriptStore

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if store.visibleLines.isEmpty && LiveStreamKind.allCases.allSatisfy({ store.visiblePartial($0) == nil }) {
                        Text(store.status.isEmpty ? "Listening…" : store.status).foregroundStyle(.secondary)
                    }
                    ForEach(store.visibleLines) { line in
                        TranscriptLine(time: LiveTranscriber.mmss(line.absMs), speaker: store.label(for: line), text: line.text)
                    }
                    ForEach(LiveStreamKind.allCases, id: \.self) { kind in
                        if let partial = store.visiblePartial(kind) {
                            TranscriptLine(time: "", speaker: kind == .you ? "You" : "Them", text: partial).opacity(0.5)
                        }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }.padding(20).textSelection(.enabled)
            }
            .onChange(of: store.lines.count) { _, _ in withAnimation { proxy.scrollTo("bottom") } }
            .safeAreaInset(edge: .bottom) {
                if !store.status.isEmpty {
                    Text(store.status).font(.caption2).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.vertical, 6).background(.bar)
                }
            }
        }
    }
}

struct TranscriptLine: View {
    let time: String
    let speaker: String
    let text: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(time).font(.caption.monospacedDigit()).foregroundStyle(.tertiary).frame(width: 52, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(speaker).font(.caption.weight(.semibold)).foregroundStyle(speaker == "You" || speaker == "you" ? Color.accentColor : .secondary)
                Text(text)
            }
        }
    }
}

// MARK: detail

struct RecordingDetail: View {
    let recording: Recording
    @ObservedObject var recorder: RecorderModel
    var onDelete: () -> Void = {}
    @State private var showTranscript = false

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(recording.title).font(.largeTitle.weight(.semibold)).textSelection(.enabled)
                        Text(subtitle).foregroundStyle(.secondary)
                    }
                    status
                    if let s = recording.summary {
                        section("Summary") { Text(s.summary) }
                        if !s.decisions.isEmpty { section("Decisions") { bullets(s.decisions) } }
                        if !s.actionItems.isEmpty {
                            section("Action items") {
                                VStack(alignment: .leading, spacing: 6) {
                                    ForEach(Array(s.actionItems.enumerated()), id: \.offset) { _, item in
                                        HStack(alignment: .firstTextBaseline) {
                                            Image(systemName: "square").foregroundStyle(.secondary)
                                            (Text(item.owner.map { "\($0): " } ?? "").bold() + Text(item.task))
                                        }
                                    }
                                }
                            }
                        }
                        if !s.openQuestions.isEmpty { section("Open questions") { bullets(s.openQuestions) } }
                    }
                    if let transcript = recording.transcript ?? recording.liveTranscript {
                        DisclosureGroup(isExpanded: $showTranscript) {
                            Text(transcript).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                        } label: {
                            Text(recording.transcript == nil ? "Live transcript (final one pending)" : "Transcript").font(.headline)
                        }
                    }
                }
                .padding(28).frame(maxWidth: 760, alignment: .leading)
            }
            Divider()
            sidebar.frame(width: 230)
        }
    }

    private var subtitle: String {
        let f = DateFormatter(); f.dateStyle = .full; f.timeStyle = .short
        return f.string(from: recording.startedAt) + (recording.durationSec.map { " · \(compactDuration($0))" } ?? "")
    }

    @ViewBuilder private var status: some View {
        switch recording.stage {
        case .done: EmptyView()
        case .recording: Label("Still recording", systemImage: "record.circle").foregroundStyle(.red)
        case .transcribing: ProgressView("Transcribing…").controlSize(.small)
        case .summarizing: ProgressView("Summarizing…").controlSize(.small)
        case .writingNote: ProgressView("Saving the note…").controlSize(.small)
        case .failed:
            VStack(alignment: .leading, spacing: 6) {
                Label("Processing failed; it retries automatically.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                if let error = recording.error { Text(error).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(6) }
                Button("Retry now") { retry(nil) }
            }
            .padding(12).background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                detail("When", recording.startedAt.formatted(date: .abbreviated, time: .shortened))
                if let d = recording.durationSec { detail("Length", compactDuration(d)) }
                if let event = recording.calendar { detail("Calendar", event.title) }
                let people = Array(NSOrderedSet(array: (recording.summary?.participants ?? []) + (recording.calendar?.attendees ?? []))) as? [String] ?? []
                if !people.isEmpty { detail("People", people.joined(separator: "\n")) }
                if let topics = recording.summary?.topics, !topics.isEmpty { detail("Topics", topics.joined(separator: ", ")) }
                Divider()
                if let note = recording.notePath {
                    Button("Open note") { NSWorkspace.shared.open(URL(fileURLWithPath: note)) }
                }
                Button("Show recording in Finder") { NSWorkspace.shared.activateFileViewerSelecting([recording.dir]) }
                Button("Delete…", role: .destructive, action: onDelete)
                if recording.stage == .done || recording.stage == .failed {
                    Menu("Redo…") {
                        Button("Summarize again") { retry(.summarizing) }
                        Button("Transcribe and summarize again") { retry(.transcribing) }
                    }
                }
            }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.4))
    }

    private func retry(_ stage: Pipeline.Stage?) {
        if let stage { Pipeline.redo(recording.dir, from: stage) } else {
            try? FileManager.default.removeItem(at: recording.dir.appendingPathComponent("pipeline.json"))
        }
        recorder.runPipeline(force: recording.dir)
        recorder.onLibraryChanged()
    }

    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            content().textSelection(.enabled)
        }
    }

    private func bullets(_ items: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 8) { Text("•").foregroundStyle(.secondary); Text(item) }
            }
        }
    }

    private func detail(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }
}

// MARK: settings

struct SettingsView: View {
    @ObservedObject var auto: AutoRecorder
    @AppStorage("liveTranscript") private var liveTranscript = true
    @AppStorage("echoCancellation") private var echoCancellation = true
    @AppStorage("useCalendar") private var useCalendar = true
    @AppStorage(CalendarLookup.calendarsKey) private var calendars = ""
    @AppStorage(NoteWriter.folderKey) private var notesFolder = ""
    @AppStorage(Summarizer.modelKey) private var model = "sonnet"
    @State private var key = ""
    @State private var keyMessage = ""
    @State private var hasKey = ElevenLabsConfig.hasOwnKey()
    @State private var calendarMessage = ""
    @State private var loginItem = LoginItem.isEnabled

    var body: some View {
        Form {
            Section("Recording") {
                Toggle("Record Meet, Zoom and Teams calls automatically", isOn: $auto.enabled)
                Toggle("Show the live transcript while recording", isOn: $liveTranscript)
                Toggle("Echo cancellation (when the call plays through speakers)", isOn: $echoCancellation)
                Toggle("Open at login", isOn: $loginItem).onChange(of: loginItem) { _, on in LoginItem.set(on) }
                HStack {
                    Button("Screen & System Audio permission") { NSWorkspace.shared.open(Permissions.screenSettingsURL) }
                    Button("Microphone permission") { NSWorkspace.shared.open(Permissions.micSettingsURL) }
                }
            }
            Section("Transcription (ElevenLabs)") {
                LabeledContent("API key", value: hasKey ? "Saved in Keychain" : "Not set")
                HStack {
                    SecureField("Paste a new key", text: $key)
                    Button("Save") {
                        do { try ElevenLabsConfig.saveAPIKey(key); key = ""; hasKey = true; keyMessage = "Saved." }
                        catch { keyMessage = String(describing: error) }
                    }.disabled(key.isEmpty)
                }
                if !keyMessage.isEmpty { Text(keyMessage).font(.caption).foregroundStyle(.secondary) }
            }
            Section("Calendar (Google, via gws)") {
                Toggle("Name recordings after the current calendar event", isOn: $useCalendar)
                TextField("Calendar IDs (blank: primary)", text: $calendars)
                HStack {
                    Button("Check now") {
                        calendarMessage = "Checking…"
                        Task {
                            let message = await Task.detached { () -> String in
                                do { return try CalendarLookup.current().map { "Now: \($0.title)" } ?? "Connected. Nothing on the calendar right now." }
                                catch { return String(describing: error) }
                            }.value
                            calendarMessage = message
                        }
                    }
                    Text(calendarMessage).font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Notes and summaries") {
                TextField("Notes folder", text: $notesFolder, prompt: Text("~/Documents/claude-notes/meetings"))
                Picker("Summary model (claude CLI)", selection: $model) {
                    Text("Sonnet").tag("sonnet"); Text("Opus").tag("opus"); Text("Haiku").tag("haiku")
                }
                LabeledContent("Recordings", value: Session.sessionsRoot.path)
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 600)
    }
}
