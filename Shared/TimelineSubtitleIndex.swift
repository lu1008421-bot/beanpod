import Foundation

/// Indexes nonempty subtitles by local speaker. The prefix maximum accounts for
/// a long subtitle that starts before the search window but still overlaps it.
nonisolated struct TimelineSubtitleIndex {
    private struct Entry {
        let offset: Int
        let segment: Segment
        let start: Double
        let end: Double
    }

    private struct SpeakerIndex {
        let entries: [Entry]
        let prefixEnd: [Double]

        init(_ entries: [Entry]) {
            self.entries = entries.sorted { $0.start < $1.start }
            var furthest = -Double.infinity
            prefixEnd = self.entries.map {
                furthest = max(furthest, $0.end)
                return furthest
            }
        }
    }

    private let speakers: [Int: SpeakerIndex]

    init(_ segments: [Segment]) {
        var groups: [Int: [Entry]] = [:]
        for (offset, segment) in segments.enumerated() {
            guard let speaker = segment.speaker,
                  !segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let start = segment.start * 1000
            let end = (segment.end ?? segment.start + 0.3) * 1000
            groups[speaker, default: []].append(Entry(offset: offset, segment: segment, start: start, end: end))
        }
        speakers = groups.mapValues(SpeakerIndex.init)
    }

    func overlapping(speaker: Int, startMs: Int, endMs: Int) -> [Segment] {
        guard let index = speakers[speaker] else { return [] }
        let start = Double(startMs) - 50
        let end = Double(endMs)
        var low = 0
        var high = index.prefixEnd.count
        while low < high {
            let mid = low + (high - low) / 2
            if index.prefixEnd[mid] <= start {
                low = mid + 1
            } else {
                high = mid
            }
        }

        // Preserve the stored subtitle order even for older, unsorted imports.
        return index.entries[low...].prefix { $0.start < end }
            .filter { $0.end > start }
            .sorted { $0.offset < $1.offset }
            .map(\.segment)
    }
}
