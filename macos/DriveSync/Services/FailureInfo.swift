import Foundation

/// What dsync reported when an item could not be transferred, in a form the window can show.
///
/// dsync passes Google's response through verbatim, which for a Drive API error is a block of
/// JSON: `Drive API error 403 Forbidden: { "error": { "code": 403, "message": "…",
/// "errors": [{ "reason": "cannotDownloadAbusiveFile", … }] } }`. The message and the reason are
/// both useful and both buried, so they are pulled out here: the message explains the problem to
/// the person, the reason identifies it for support and for the few cases worth wording
/// ourselves. Anything that is not a Drive error is kept as it arrived.
struct FailureInfo: Hashable, Codable {
    /// Google's own sentence, or the raw text when there was no API error to parse.
    let message: String
    /// Google's machine-readable reason, e.g. `cannotDownloadAbusiveFile`.
    let reason: String?
    /// The HTTP status Google returned, when there was one.
    let statusCode: Int?
    /// Everything dsync said, for copying into a bug report.
    let raw: String

    // MARK: - Parsing

    static func parse(_ detail: String) -> FailureInfo {
        let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let object = jsonObject(in: trimmed),
              let error = object["error"] as? [String: Any] else {
            return FailureInfo(message: trimmed, reason: nil, statusCode: nil, raw: trimmed)
        }
        let errors = error["errors"] as? [[String: Any]]
        return FailureInfo(
            message: (error["message"] as? String) ?? trimmed,
            reason: errors?.compactMap { $0["reason"] as? String }.first,
            statusCode: (error["code"] as? NSNumber)?.intValue,
            raw: trimmed
        )
    }

    /// The JSON body embedded in a line like `Drive API error 403 Forbidden: { … }`.
    private static func jsonObject(in text: String) -> [String: Any]? {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end
        else { return nil }
        let body = String(text[start...end])
        guard let data = body.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    // MARK: - Wording

    /// One sentence for the Details column. Reasons we recognise are phrased in the user's
    /// language and say what to do; everything else keeps Google's own words.
    var explanation: String {
        switch reason {
        case "cannotDownloadAbusiveFile":
            return String(localized: "Google blocked this download: the file is flagged as malware or spam. Only its owner can retrieve it, from the Drive website.",
                          comment: "Drive refused to serve a file it considers abusive")
        case "fileNotDownloadable":
            return String(localized: "Google will not serve this file's contents. Google Docs, Sheets and Slides have no file to download.",
                          comment: "Drive refused to serve a file's bytes")
        case "insufficientFilePermissions", "forbidden":
            return String(localized: "You do not have permission to change this file on Google Drive.",
                          comment: "The signed-in account may not modify the file")
        case "storageQuotaExceeded":
            return String(localized: "The Google Drive is full, so nothing more can be uploaded.",
                          comment: "The account is out of Drive storage")
        case "rateLimitExceeded", "userRateLimitExceeded", "quotaExceeded":
            return String(localized: "Google is rate-limiting this account. Waiting a while and running again usually clears it.",
                          comment: "Drive returned a rate limit error")
        case "notFound":
            return String(localized: "This item is no longer on Google Drive.",
                          comment: "The remote file disappeared during the run")
        case "cannotModifyInheritedTeamDrivePermission", "teamDriveFileLimitExceeded":
            return String(localized: "A shared drive rule stopped this change.",
                          comment: "A shared drive policy refused the operation")
        default:
            return message
        }
    }

    /// A few words for grouping failures, e.g. "Blocked by Google". Falls back to the status.
    var shortLabel: String {
        switch reason {
        case "cannotDownloadAbusiveFile", "fileNotDownloadable":
            return String(localized: "Blocked by Google", comment: "Short label grouping files Google refused to serve")
        case "insufficientFilePermissions", "forbidden":
            return String(localized: "Not permitted", comment: "Short label grouping permission failures")
        case "storageQuotaExceeded":
            return String(localized: "Drive is full", comment: "Short label grouping out-of-storage failures")
        case "rateLimitExceeded", "userRateLimitExceeded", "quotaExceeded":
            return String(localized: "Rate limited", comment: "Short label grouping rate limit failures")
        case "notFound":
            return String(localized: "Missing on Drive", comment: "Short label grouping items that disappeared")
        default:
            if let statusCode {
                return String(localized: "Google Drive error \(statusCode)", comment: "Short label for an unrecognised Drive error. The value is an HTTP status")
            }
            return String(localized: "Failed", comment: "Short label when the failure has no further detail")
        }
    }

    /// Everything known about one failure, for copying.
    func report(path: String) -> String {
        var lines = [path, explanation]
        if let reason { lines.append("reason: \(reason)") }
        if let statusCode { lines.append("HTTP \(statusCode)") }
        if raw != explanation { lines.append(raw) }
        return lines.joined(separator: "\n")
    }
}

/// A failure kept after the run, so the window can be closed without losing why something broke.
struct FailureRecord: Hashable, Codable, Identifiable {
    var id: String { path }
    let path: String
    let info: FailureInfo
}
