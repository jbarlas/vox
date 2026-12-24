import Combine
import Foundation
import SwiftUI
import VoxKit

/// Folded transcripts for search, one per meeting, rebuilt only when the
/// transcript or title changes. Safe to use from any thread: searches run
/// off the main actor.
final class MeetingFoldCache: @unchecked Sendable {
    private struct Entry {
        var transcript: SpeakerTranscript
        var title: String
        var folded: FoldedTranscript
    }

    private let lock = NSLock()
    private var entries: [UUID: Entry] = [:]

    func folded(_ id: UUID, transcript: SpeakerTranscript, title: String) -> FoldedTranscript {
        lock.lock()
        // Equal transcripts that share storage compare at once (the usual
        // case: the same record again).
        if let entry = entries[id], entry.title == title, entry.transcript == transcript {
            lock.unlock()
            return entry.folded
        }
        lock.unlock()
        let folded = FoldedTranscript(transcript, title: title)
        lock.lock()
        entries[id] = Entry(transcript: transcript, title: title, folded: folded)
        lock.unlock()
        return folded
    }

    func forget(_ id: UUID) {
        lock.lock()
        entries[id] = nil
        lock.unlock()
    }
}

/// Find in the open meeting (⌘F): the query, its matches, which one is
/// current, and each transcript row's marks. Apart from `MeetingsModel`, so
/// typing redraws the find bar and the rows whose marks change, never the
/// whole detail: matching runs off the main actor once typing pauses, and
/// each row observes only its own `RowMarks`.
@MainActor
final class MeetingFind: ObservableObject {
    /// One row's highlights: every match in its text, and the current one.
    @MainActor
    final class RowMarks: ObservableObject {
        @Published fileprivate(set) var marks: [TextMark] = []
        @Published fileprivate(set) var current: TextMark?
    }

    @Published var isOpen = false
    @Published var query = "" {
        didSet { if query != oldValue { schedule(debounce: true) } }
    }
    /// Hide the lines without a match (off by default: context matters).
    @Published var onlyMatching = false
    /// The speakers whose lines are searched; `nil` is everyone.
    @Published var speakers: Set<String>? {
        didSet { if speakers != oldValue { schedule(debounce: false) } }
    }
    @Published private(set) var matches: [TranscriptMatch] = []
    @Published private(set) var current: Int?
    /// Bumped to put the cursor in the find field.
    @Published private(set) var focusRequest = 0
    struct ScrollRequest: Equatable {
        let meeting: UUID
        let segment: Int
    }

    /// The line to scroll to (the current match's). Kept until the detail
    /// showing that meeting takes it (sends `nil`): a meeting opened from a
    /// search result subscribes only after this is set.
    let scrollRequests = CurrentValueSubject<ScrollRequest?, Never>(nil)

    static let debounce: Duration = .milliseconds(150)

    private let cache: MeetingFoldCache
    private var meetingID: UUID?
    private var transcript: SpeakerTranscript?
    private var title = ""
    private var generation = 0
    private var pending: Task<Void, Never>?
    /// The line to start from on the next result (opening at a snippet).
    private var startSegment: Int?
    private var rows: [Key: RowMarks] = [:]
    private var shown: [Int: [TextMark]] = [:]
    private var shownCurrent: (segment: Int, mark: TextMark)?

    private struct Key: Hashable {
        var meeting: UUID
        var segment: Int
    }

    init(cache: MeetingFoldCache) {
        self.cache = cache
    }

    /// "3 of 12", "No matches", or nothing before a query.
    var countText: String {
        guard !MeetingSearch.needle(query).isEmpty else { return "" }
        guard let current, !matches.isEmpty else { return "No matches" }
        return "\(current + 1) of \(matches.count)"
    }

    /// The lines shown when Only Matching Lines is on, in order.
    var matchingSegments: [Int]? {
        guard isOpen, onlyMatching, !MeetingSearch.needle(query).isEmpty else { return nil }
        var seen = Set<Int>()
        return matches.compactMap { seen.insert($0.segment).inserted ? $0.segment : nil }
    }

    var currentSegment: Int? { current.map { matches[$0].segment } }

    /// The meeting on screen (or its transcript changed): search it.
    func show(meeting id: UUID, transcript: SpeakerTranscript, title: String) {
        let changed = id != meetingID
        guard changed || transcript != self.transcript || title != self.title else { return }
        if changed {
            // The old meeting's matches are line numbers in its transcript:
            // gone now, before anything draws the new one with them.
            generation += 1
            pending?.cancel()
            matches = []
            current = nil
            shown = [:]
            shownCurrent = nil
            rows = rows.filter { $0.key.meeting == id }
            startSegment = nil
            speakers = nil
        }
        meetingID = id
        self.transcript = transcript
        self.title = title
        schedule(debounce: false)
    }

    /// ⌘F: show the bar (searching its query again) and focus the field.
    func open() {
        if !isOpen {
            isOpen = true
            schedule(debounce: false)
        }
        focusRequest += 1
    }

    /// From a search result: this query, starting at that line. Not
    /// debounced: the user picked a result; they aren't typing.
    /// Speakers turned off earlier are turned back on: the line asked for
    /// must be among the matches (and not folded away).
    func open(query: String, at segment: Int) {
        isOpen = true
        // Each of these may search at once (with whatever query is there):
        // set the start line only after them, so none of those results
        // uses it up.
        speakers = nil
        self.query = query
        startSegment = segment
        schedule(debounce: false)
    }

    func close() {
        isOpen = false
        onlyMatching = false
        query = ""
    }

    func step(_ by: Int) {
        guard let next = MeetingSearch.step(current, by: by, count: matches.count) else { return }
        current = next
        applyMarks()
        requestScroll(to: matches[next].segment)
    }

    func toggle(speaker: String, among all: [String]) {
        var chosen = speakers ?? Set(all)
        if chosen.contains(speaker) { chosen.remove(speaker) } else { chosen.insert(speaker) }
        speakers = chosen.count == all.count ? nil : chosen
    }

    /// Row `segment`'s marks (made on first use, already filled in).
    func marks(meeting: UUID, segment: Int) -> RowMarks {
        let key = Key(meeting: meeting, segment: segment)
        if let row = rows[key] { return row }
        let row = RowMarks()
        if meeting == meetingID {
            row.marks = shown[segment] ?? []
            row.current = shownCurrent?.segment == segment ? shownCurrent?.mark : nil
        }
        rows[key] = row
        return row
    }

    // MARK: Matching

    private func schedule(debounce: Bool) {
        generation += 1
        let generation = generation
        pending?.cancel()
        guard let meetingID, let transcript, isOpen, !MeetingSearch.needle(query).isEmpty else {
            apply([], generation: generation)
            return
        }
        let query = query, speakers = speakers, title = title, cache = cache
        pending = Task { [weak self] in
            if debounce {
                try? await Task.sleep(for: Self.debounce)
                guard !Task.isCancelled else { return }
            }
            let found = await Task.detached(priority: .userInitiated) {
                let folded = cache.folded(meetingID, transcript: transcript, title: title)
                return MeetingSearch.matches(of: query, in: transcript, folded: folded, speakers: speakers)
            }.value
            guard !Task.isCancelled else { return }
            self?.apply(found, generation: generation)
        }
    }

    private func apply(_ found: [TranscriptMatch], generation: Int) {
        guard generation == self.generation else { return }
        let previous = current.map { matches[$0] }
        if found != matches { matches = found }
        let start = startSegment
        startSegment = nil
        let next: Int?
        if let start {
            next = MeetingSearch.matchIndex(atOrAfter: start, in: found)
        } else if let previous, let same = found.firstIndex(of: previous) {
            // Searched again (a rename, a speaker turned off): stay put.
            next = same
        } else {
            next = previous.flatMap { MeetingSearch.matchIndex(atOrAfter: $0.segment, in: found) } ?? (found.isEmpty ? nil : 0)
        }
        let moved = next.map { found[$0] } != previous
        if next != current { current = next }
        applyMarks()
        // A line asked for is always scrolled to, even when its match was
        // already current (the user may have scrolled away since).
        if let next, moved || start != nil { requestScroll(to: found[next].segment) }
    }

    /// Scrolls the open meeting to a line, without searching.
    func reveal(segment: Int) {
        requestScroll(to: segment)
    }

    private func requestScroll(to segment: Int) {
        guard let meetingID else { return }
        scrollRequests.send(ScrollRequest(meeting: meetingID, segment: segment))
    }

    /// Updates only the rows whose marks or current match changed.
    private func applyMarks() {
        var bySegment: [Int: [TextMark]] = [:]
        for match in matches { bySegment[match.segment, default: []].append(match.mark) }
        let newCurrent = current.map { (segment: matches[$0].segment, mark: matches[$0].mark) }
        guard let meetingID else { return }
        var touched = Set(shown.keys).union(bySegment.keys)
        if let segment = shownCurrent?.segment { touched.insert(segment) }
        if let segment = newCurrent?.segment { touched.insert(segment) }
        for segment in touched {
            guard let row = rows[Key(meeting: meetingID, segment: segment)] else { continue }
            let marks = bySegment[segment] ?? []
            let current = newCurrent?.segment == segment ? newCurrent?.mark : nil
            if row.marks != marks { row.marks = marks }
            if row.current != current { row.current = current }
        }
        shown = bySegment
        shownCurrent = newCurrent
    }
}

/// The list's search field: meetings whose title, transcript or speaker
/// names match, with snippets. Debounced and run off the main actor.
@MainActor
final class MeetingListSearch: ObservableObject {
    @Published var query = "" {
        didSet { if query != oldValue { schedule() } }
    }
    /// `nil` while the field is empty (the list shows every meeting).
    @Published private(set) var hits: [MeetingSearch.MeetingHit]?

    private let cache: MeetingFoldCache
    private var meetings: [MeetingRecord] = []
    private var generation = 0
    private var pending: Task<Void, Never>?

    init(cache: MeetingFoldCache) {
        self.cache = cache
    }

    /// The meetings changed (import, delete, rename): search again.
    func update(_ meetings: [MeetingRecord]) {
        guard meetings != self.meetings else { return }
        self.meetings = meetings
        schedule(debounce: false)
    }

    private func schedule(debounce: Bool = true) {
        generation += 1
        let generation = generation
        pending?.cancel()
        guard !MeetingSearch.needle(query).isEmpty else {
            hits = nil
            return
        }
        let query = query, meetings = meetings, cache = cache
        pending = Task { [weak self] in
            if debounce {
                try? await Task.sleep(for: MeetingFind.debounce)
                guard !Task.isCancelled else { return }
            }
            let found = await Task.detached(priority: .userInitiated) {
                let searchable = meetings.map { record in
                    let title = record.transcript.title ?? "Meeting"
                    return MeetingSearch.Searchable(
                        id: record.id, title: title, transcript: record.transcript,
                        folded: cache.folded(record.id, transcript: record.transcript, title: title)
                    )
                }
                return MeetingSearch.search(query, in: searchable)
            }.value
            guard !Task.isCancelled, let self, generation == self.generation else { return }
            self.hits = found
        }
    }

    /// For renders and checks: search now, without the debounce, and wait.
    func searchNow() async {
        schedule(debounce: false)
        await pending?.value
    }
}

extension MeetingFind {
    /// For renders and checks: wait for the pending search to apply.
    func settle() async {
        await pending?.value
    }
}
