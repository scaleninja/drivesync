import XCTest
@testable import DriveSync

/// Reading Google's answer out of what dsync passes through. The abusive-file sample is the
/// real one seen during a pull.
final class FailureInfoTests: XCTestCase {
    /// Exactly what dsync put in `result.detail`.
    private let abusiveFile = """
    Drive API error 403 Forbidden: {
      "error": {
        "code": 403,
        "message": "This file has been identified as malware or spam and cannot be downloaded.",
        "errors": [
          {
            "message": "This file has been identified as malware or spam and cannot be downloaded.",
            "domain": "global",
            "reason": "cannotDownloadAbusiveFile"
          }
        ]
      }
    }
    """

    func testAbusiveFileIsUnderstood() {
        let info = FailureInfo.parse(abusiveFile)
        XCTAssertEqual(info.statusCode, 403)
        XCTAssertEqual(info.reason, "cannotDownloadAbusiveFile")
        XCTAssertEqual(info.message, "This file has been identified as malware or spam and cannot be downloaded.")
        XCTAssertTrue(info.explanation.contains("malware"), info.explanation)
        XCTAssertFalse(info.explanation.contains("{"), "the explanation is a sentence, not JSON")
        XCTAssertEqual(info.shortLabel, "Blocked by Google")
        XCTAssertEqual(info.raw, abusiveFile.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func testReportCarriesEverythingNeededToAskForHelp() {
        let info = FailureInfo.parse(abusiveFile)
        let report = info.report(path: "ScaleNinja/Accounting/receipt.pdf")
        XCTAssertTrue(report.contains("ScaleNinja/Accounting/receipt.pdf"))
        XCTAssertTrue(report.contains("cannotDownloadAbusiveFile"))
        XCTAssertTrue(report.contains("HTTP 403"))
        XCTAssertTrue(report.contains("malware"))
    }

    func testOtherDriveReasonsAreWordedForThePerson() {
        let cases: [(String, String)] = [
            ("storageQuotaExceeded", "Drive is full"),
            ("insufficientFilePermissions", "Not permitted"),
            ("rateLimitExceeded", "Rate limited"),
            ("notFound", "Missing on Drive"),
            ("fileNotDownloadable", "Blocked by Google"),
        ]
        for (reason, label) in cases {
            let json = #"Drive API error 403 Forbidden: {"error":{"code":403,"message":"nope","errors":[{"reason":"\#(reason)"}]}}"#
            let info = FailureInfo.parse(json)
            XCTAssertEqual(info.reason, reason)
            XCTAssertEqual(info.shortLabel, label, "label for \(reason)")
            XCTAssertNotEqual(info.explanation, info.message, "\(reason) should be explained in our own words")
        }
    }

    func testUnknownReasonKeepsGooglesOwnWords() {
        let json = #"Drive API error 500 Internal Server Error: {"error":{"code":500,"message":"Backend Error","errors":[{"reason":"backendError"}]}}"#
        let info = FailureInfo.parse(json)
        XCTAssertEqual(info.explanation, "Backend Error")
        XCTAssertEqual(info.shortLabel, "Google Drive error 500")
    }

    func testNonApiFailuresPassThroughUnchanged() {
        for text in ["could not write: Permission denied", "local file changed while it was being read", ""] {
            let info = FailureInfo.parse(text)
            XCTAssertEqual(info.message, text)
            XCTAssertEqual(info.explanation, text)
            XCTAssertNil(info.reason)
            XCTAssertNil(info.statusCode)
        }
        XCTAssertEqual(FailureInfo.parse("something broke {not json}").message, "something broke {not json}")
    }

    func testLastRunDecodesFromBeforeFailuresWereKept() throws {
        let old = #"{"date":776000000,"mode":"pull","summary":"Pulled 3 changes","succeeded":true}"#
        let run = try JSONDecoder().decode(LastRun.self, from: Data(old.utf8))
        XCTAssertEqual(run.summary, "Pulled 3 changes")
        XCTAssertTrue(run.failures.isEmpty)
    }

    func testLastRunCapsWhatItKeeps() {
        let many = (0..<200).map {
            FailureRecord(path: "f\($0)", info: FailureInfo.parse("boom"))
        }
        let run = LastRun(date: Date(), mode: .push, summary: "200 failed", succeeded: false, failures: many)
        XCTAssertEqual(run.failures.count, LastRun.keptFailures)
    }
}
