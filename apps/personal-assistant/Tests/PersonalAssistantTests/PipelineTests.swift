import Foundation
import Testing
import AVFoundation
@testable import PersonalAssistant

@Suite struct SummaryParsingTests {
    @Test func testParsesJSONInsideFenceAndDefaultsMissingLists() {
        let reply = """
        Here you go:
        ```json
        {"title": "  Budget sync ", "summary": "We agreed the Q1 budget.", "decisions": ["Q1 budget is 10k"],
         "action_items": [{"owner": "You", "task": "Send the sheet"}, {"owner": null, "task": "Book a room"}]}
        ```
        """
        let s = Summarizer.parse(reply)
        #expect(s?.title == "Budget sync")
        #expect(s?.decisions == ["Q1 budget is 10k"])
        #expect(s?.actionItems.count == 2)
        #expect(s?.actionItems[1].owner == nil)
        #expect(s?.openQuestions == [])
        #expect(s?.participants == [])
    }

    @Test func testRejectsReplyWithoutJSON() {
        #expect(Summarizer.parse("I could not summarize this.") == nil)
    }

    @Test func testEmptyTitleFallsBack() {
        #expect(Summarizer.parse(#"{"title": "", "summary": "x"}"#)?.title == "Meeting")
    }
}

@Suite struct CalendarParsingTests {
    @Test func testSkipsDeclinedCancelledAndAllDayAndListsOthers() throws {
        let json = """
        notice: using keyring
        {"items": [
          {"summary": "Design review", "start": {"dateTime": "2026-12-04T15:00:00Z"}, "end": {"dateTime": "2026-12-04T15:30:00Z"},
           "attendees": [{"email": "me@x.com", "self": true, "responseStatus": "accepted"},
                         {"email": "ana@x.com", "displayName": "Ana", "responseStatus": "accepted"},
                         {"email": "room@x.com", "resource": true},
                         {"email": "bo@x.com", "responseStatus": "declined"}]},
          {"summary": "Declined one", "start": {"dateTime": "2026-12-04T15:00:00Z"}, "end": {"dateTime": "2026-12-04T16:00:00Z"},
           "attendees": [{"email": "me@x.com", "self": true, "responseStatus": "declined"}]},
          {"summary": "Cancelled", "status": "cancelled", "start": {"dateTime": "2026-12-04T15:00:00Z"}, "end": {"dateTime": "2026-12-04T16:00:00Z"}},
          {"summary": "Holiday", "start": {"date": "2026-12-04"}, "end": {"date": "2026-12-05"}}
        ]}
        """
        let events = try CalendarLookup.parse(Data(json.utf8), calendarID: "primary")
        #expect(events.map(\.title) == ["Design review"])
        #expect(events.first?.attendees == ["Ana"])
    }
}

@Suite struct MeetingDetectorTests {
    @Test func testMeetNeedsWindowAndMic() {
        let window = MeetingDetector.Window(bundleID: "com.google.Chrome", title: "Meet – abc-defg-hij")
        #expect(MeetingDetector.liveMeeting(in: .init(micBundleIDs: [], windows: [window])) == nil)
        #expect(MeetingDetector.liveMeeting(in: .init(micBundleIDs: ["com.google.Chrome.helper"], windows: [window]))?.platform == .googleMeet)
    }

    @Test func testTeamsCallWhenTeamsHoldsMic() {
        let window = MeetingDetector.Window(bundleID: "com.microsoft.teams2", title: "Chat | Microsoft Teams")
        #expect(MeetingDetector.liveMeeting(in: .init(micBundleIDs: ["com.microsoft.teams2"], windows: [window]))?.platform == .teams)
        #expect(MeetingDetector.liveMeeting(in: .init(micBundleIDs: ["com.google.Chrome"], windows: [window])) == nil)
    }

    @Test func testCalendarTitledBrowserWindow() {
        let window = MeetingDetector.Window(bundleID: "company.thebrowser.Browser", title: "Weekly sync with Ana")
        let signals = MeetingDetector.Signals(micBundleIDs: ["company.thebrowser.browser.helper"], windows: [window])
        #expect(MeetingDetector.liveMeeting(in: signals, calendarTitle: "Weekly sync with Ana") != nil)
        #expect(MeetingDetector.liveMeeting(in: signals, calendarTitle: nil) == nil)
    }

    @Test func testPolicyStartsAfterDelayAndStopsAfterGrace() {
        var policy = MeetingDetector.Policy()
        let t0 = Date()
        #expect(policy.step(live: true, now: t0, recorderBusy: false, ownRecordingActive: false) == .none)
        #expect(policy.step(live: true, now: t0.addingTimeInterval(11), recorderBusy: false, ownRecordingActive: false) == .start)
        #expect(policy.step(live: false, now: t0.addingTimeInterval(60), recorderBusy: true, ownRecordingActive: true) == .none)
        #expect(policy.step(live: false, now: t0.addingTimeInterval(400), recorderBusy: true, ownRecordingActive: true) == .stop)
    }
}

@Suite final class NoteAndPipelineTests {
    private let dir: URL

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("pa-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: dir) }

    @Test func testRenderedNoteHasFrontmatterSectionsAndTranscript() {
        let meta = SessionMeta(slug: "meeting-1400", startedAt: Date(timeIntervalSince1970: 1_796_400_000), person: nil, sessionDir: dir.path)
        let summary = MeetingSummary(title: "Budget \"sync\"", summary: "Agreed the budget.", decisions: ["10k"],
                                     actionItems: [.init(owner: "You", task: "Send sheet")], topics: ["budget"], participants: ["Ana"])
        let md = NoteWriter.render(meta: meta, title: "Budget \"sync\"", summary: summary, transcript: "[00:00] [you] hi\n",
                                   durationSec: 125, calendar: nil, dir: dir)
        #expect(md.hasPrefix("---\ntype: meeting\ntitle: \"Budget \\\"sync\\\"\"\n"))
        #expect(md.contains("duration_min: 2\n"))
        #expect(md.contains("participants: [\"Ana\"]"))
        #expect(md.contains("## Decisions\n\n- 10k"))
        #expect(md.contains("- [ ] **You**: Send sheet"))
        #expect(md.contains("## Transcript\n\n[00:00] [you] hi\n"))
        #expect(!(md.contains("## Open questions")))
    }

    @Test func testStagesFollowFilesAndTypedTitleWins() throws {
        let meta = SessionMeta(slug: "meeting-0930", startedAt: Date(), person: nil, sessionDir: dir.path)
        try Session.saveMeta(meta)
        #expect(Pipeline.stage(dir) == .recording)
        try Pipeline.markStopped(dir)
        #expect(Pipeline.stage(dir) == .transcribing)
        try "[00:00] [you] hi".write(to: dir.appendingPathComponent("transcript.txt"), atomically: true, encoding: .utf8)
        #expect(Pipeline.stage(dir) == .summarizing)
        try MeetingSummary(title: "From summary", summary: "s").save(dir)
        #expect(Pipeline.stage(dir) == .writingNote)
        #expect(Pipeline.displayTitle(meta: meta, calendar: nil, summary: MeetingSummary.load(dir), dir: dir) == "From summary")
        try MeetingTitleOverride.save("Typed name", in: dir)
        #expect(Pipeline.displayTitle(meta: meta, calendar: nil, summary: MeetingSummary.load(dir), dir: dir) == "Typed name")
        Pipeline.redo(dir, from: .summarizing)
        #expect(Pipeline.stage(dir) == .summarizing)
    }

    @Test func testCrashedRecordingIsRecoveredAtEndOfAudio() throws {
        let started = Date(timeIntervalSince1970: 1_796_400_000)
        // 3 s of 16 kHz mono silence.
        let wav = dir.appendingPathComponent("audio_mic.wav")
        let writer = try PCM16WAVWriter(url: wav, sampleRate: 16_000)
        try writer.append([Float](repeating: 0, count: 48_000))
        try writer.finish()
        try Session.saveRecordingIntent(SessionState(pid: 0, slug: "x", startedAt: started, sessionDir: dir.path))
        #expect(Pipeline.recoverIfNeeded(dir))
        let stopped = try #require(Pipeline.load(Pipeline.Stopped.self, dir, "stopped.json"))
        #expect(stopped.recovered)
        #expect(abs(stopped.stoppedAt.timeIntervalSince(started) - 3) < 0.01)
    }
}

@Suite @MainActor struct LiveEchoTests {
    @Test func hidesYourPartialThatRepeatsThem() {
        let store = LiveTranscriptStore()
        store.append(absMs: 0, endMs: 9_000, speaker: .them,
                     text: "Мы собирали фуд-траки, у нас был R&D-центр в красивом месте в Монтерее")
        store.setPartial("у нас был R&D-центр в красивом месте в Монтерее", speaker: .you)
        #expect(store.visiblePartial(.you) == nil)
        store.setPartial("а сколько стоил один такой фуд-трак в итоге", speaker: .you)
        #expect(store.visiblePartial(.you) != nil)
        store.setPartial("ok sure", speaker: .you)
        #expect(store.visiblePartial(.you) == "ok sure")
    }

    @Test func firstChannelOfInterleavedBuffer() throws {
        let layout = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 3))
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, interleaved: false, channelLayout: layout)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4))
        buffer.frameLength = 4
        for i in 0..<4 { buffer.floatChannelData![0][i] = Float(i); buffer.floatChannelData![1][i] = 9 }
        let mono = try #require(EchoCancelledMic.firstChannel(buffer))
        #expect(mono.format.channelCount == 1)
        #expect((0..<4).map { mono.floatChannelData![0][$0] } == [0, 1, 2, 3])
    }
}
