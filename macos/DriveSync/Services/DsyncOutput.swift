import Foundation

/// Parsers for the text dsync prints. Each function recognises one line shape and returns nil
/// for anything else, so callers can try them in order. The formats come from dsync's
/// `sync::line`, `sync::confirm` and the executor's `progress::println` calls.
enum DsyncOutput {
    /// `+ photos/2026/a.jpg  1,234,567 B`, `M docs/report.txt  12,340 B, local newer`,
    /// `D old/  trash on Drive`, `- notes.txt  remote only, 12 B` (diff). Path and note are
    /// separated by two spaces.
    static func planLine(_ line: String) -> PlanEntry? {
        guard line.count >= 3 else { return nil }
        let first = line.startIndex
        let second = line.index(after: first)
        guard let kind = PlanKind(rawValue: String(line[first])), line[second] == " " else { return nil }
        let rest = String(line[line.index(after: second)...])
        guard !rest.isEmpty, !rest.hasPrefix(" ") else { return nil }
        // "! skip     <reason>" is a notice from the local walk (a path that could not be mapped
        // into the workspace), not a plan line with a path.
        if kind == .skip, rest.hasPrefix("skip ") {
            let note = rest.dropFirst(5).trimmingCharacters(in: .whitespaces)
            return PlanEntry(kind: .skip, path: "", note: note)
        }
        if let gap = rest.range(of: "  ") {
            let path = String(rest[..<gap.lowerBound])
            let note = String(rest[gap.upperBound...]).trimmingCharacters(in: .whitespaces)
            return PlanEntry(kind: kind, path: path, note: note)
        }
        return PlanEntry(kind: kind, path: rest, note: "")
    }

    static func summaryLine(_ line: String) -> SummaryLine? {
        if let m = line.wholeMatch(of: #/Addition count (\d+) src: (.+)/#) {
            return .additions(Int(m.1) ?? 0, String(m.2))
        }
        if let m = line.wholeMatch(of: #/Modification count (\d+) src: (.+)/#) {
            return .modifications(Int(m.1) ?? 0, String(m.2))
        }
        if let m = line.wholeMatch(of: #/Deletion count (\d+) dst: (.+)/#) {
            return .deletions(Int(m.1) ?? 0, String(m.2))
        }
        if let m = line.wholeMatch(of: #/Skip count (\d+)/#) { return .skips(Int(m.1) ?? 0) }
        if let m = line.wholeMatch(of: #/Error count (\d+)/#) { return .errors(Int(m.1) ?? 0) }
        if let m = line.wholeMatch(of: #/Conflict count (\d+)/#) { return .conflicts(Int(m.1) ?? 0) }
        if line == "Everything is up to date." { return .upToDate }
        if line == "Nothing to transfer." { return .nothingToTransfer }
        if line == "local and remote are in sync" { return .inSync }
        if let m = line.wholeMatch(of: #/(\d+) file\(s\) differ: (.*)/#) {
            return .differ(Int(m.1) ?? 0, String(m.2))
        }
        if line.hasPrefix("Deletions ") || line.hasPrefix("Conflicts are never overwritten")
            || line.hasPrefix("Resolve them manually") {
            return .note(line)
        }
        return nil
    }

    /// The confirmation question arrives without a trailing newline, so it is matched against
    /// the unterminated tail of stdout.
    static func prompt(_ partial: String) -> Prompt? {
        let text = partial.trimmingCharacters(in: .whitespaces)
        guard let m = text.wholeMatch(of: #/Proceed with (.+)\? \[(Y\/n|y\/N)\]:/#) else { return nil }
        let subject = String(m.1)
        let deletions = subject.firstMatch(of: #/including (\d+) deletion/#).flatMap { Int($0.1) } ?? 0
        return Prompt(
            question: text,
            defaultYes: m.2 == "Y/n",
            deletions: deletions,
            conflictsOnly: subject.hasPrefix("the non-conflicting changes only")
        )
    }

    /// `^ uploaded docs/a.txt`, `v downloaded a.txt`, `+ mkdir    photos/`, `- trashed  old.txt`,
    /// `x failed   a.txt: reason`, `! skipped  a.txt  why`, `- gone     a.txt  already removed`.
    static func execLine(_ line: String) -> ExecEvent? {
        guard let m = line.wholeMatch(of: #/[\^v+\-!x] (uploaded|updated|downloaded|mkdir|trashed|deleted|gone|skipped|failed) +(.*)/#) else {
            return nil
        }
        return ExecEvent(verb: String(m.1), rest: String(m.2))
    }

    /// `push complete: 3 change(s)`
    static func completion(_ line: String) -> (verb: String, count: Int)? {
        guard let m = line.wholeMatch(of: #/(push|pull) complete: (\d+) change\(s\)/#) else { return nil }
        return (String(m.1), Int(m.2) ?? 0)
    }

    /// Bytes in dsync's own style: grouped digits followed by "B", e.g. "1,234,567 B".
    static func formatBytes(_ bytes: Int64) -> String {
        let digits = String(bytes)
        var out = ""
        for (i, ch) in digits.enumerated() {
            if i > 0 && (digits.count - i) % 3 == 0 { out.append(",") }
            out.append(ch)
        }
        return out + " B"
    }

    /// The "Details" text for a JSON diff row: what differs, and the size of the side that has
    /// the file. `diff.change` and `plan.reason` share a vocabulary, so the two views word the
    /// same situation the same way.
    static func diffNote(for item: DsyncEvent.DiffItem) -> String {
        let size = item.localSize ?? item.remoteSize
        let sizeText = size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        let change: String
        switch item.change {
        case "local_only": change = String(localized: "only in the local folder", comment: "Comparison detail")
        case "remote_only": change = String(localized: "only on Google Drive", comment: "Comparison detail")
        case "modified": change = PlanReason.modifiedSameMtime.text
        default: change = PlanReason(rawValue: item.change)?.text ?? item.change
        }
        guard let sizeText else { return change }
        return "\(sizeText) · \(change)"
    }

    /// A line of `dsync status`, e.g. `Remote folder   : My Drive/backups (id 1AbC)`.
    static func statusLine(_ line: String) -> (key: String, value: String)? {
        guard let separator = line.range(of: ":") else { return nil }
        let key = line[..<separator.lowerBound].trimmingCharacters(in: .whitespaces)
        let value = line[separator.upperBound...].trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty, !value.isEmpty, !key.contains("   ") else { return nil }
        return (key, value)
    }

    /// `error: <message>` on stderr.
    static func errorMessage(_ line: String) -> String? {
        line.hasPrefix("error: ") ? String(line.dropFirst(7)) : nil
    }

    /// The consent URL `dsync init` prints (indented by two spaces).
    static func authURL(_ line: String) -> URL? {
        let text = line.trimmingCharacters(in: .whitespaces)
        guard text.hasPrefix("https://accounts.google.com/") else { return nil }
        return URL(string: text)
    }

    /// `Initialized /Users/me/gdrive <-> My Drive/backups/lab (id 1AbC...)`
    static func initialized(_ line: String) -> InitOutcome? {
        guard let m = line.wholeMatch(of: #/Initialized (.+) <-> My Drive\/(.*) \(id (.+)\)/#) else { return nil }
        return InitOutcome(localPath: String(m.1), remoteFolder: String(m.2), remoteFolderId: String(m.3))
    }

    /// `dsync 0.4.2 (https://scaleninja.com/drivesync/)` -> `0.4.2`
    static func version(_ line: String) -> String? {
        guard let m = line.firstMatch(of: #/^dsync (\S+)/#) else { return nil }
        return String(m.1)
    }

    /// Finds the plan entry an execution event refers to: the longest entry path that prefixes
    /// the event text and is followed by nothing, `:` (failure reason) or a space (skip reason).
    static func matchEntry(for event: ExecEvent, in entries: [PlanEntry]) -> (index: Int, detail: String)? {
        var best: (index: Int, length: Int)?
        for (i, entry) in entries.enumerated() where !entry.path.isEmpty && entry.kind.isAction {
            let path = entry.path
            guard event.rest.hasPrefix(path), path.count > (best?.length ?? -1) else { continue }
            let after = event.rest.dropFirst(path.count)
            if after.isEmpty || after.hasPrefix(":") || after.hasPrefix(" ") {
                best = (i, path.count)
            }
        }
        guard let best else { return nil }
        var detail = String(event.rest.dropFirst(best.length))
        if detail.hasPrefix(":") { detail.removeFirst() }
        return (best.index, detail.trimmingCharacters(in: .whitespaces))
    }
}
