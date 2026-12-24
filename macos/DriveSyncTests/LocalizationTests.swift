import XCTest
@testable import DriveSync

/// Checks that every UI string ships in every language the app claims to support, and that the
/// plural forms follow each language's real rules rather than English "add an s".
///
/// The compiled tables are read straight out of the bundle (`Localizable.strings` for plain
/// strings, `Localizable.stringsdict` for counted ones) so the results do not depend on the
/// locale the tests happen to run in.
final class LocalizationTests: XCTestCase {
    static let languages = ["de", "es", "fr", "it", "ja", "ko", "pt-BR", "ro", "sv", "zh-Hans"]

    /// Keys the catalog deliberately leaves untranslated (pure format strings).
    static let untranslated: Set<String> = ["%@ %@ — %@", "%@ — %@", "%lld"]

    private struct Tables {
        let strings: [String: String]
        let plurals: [String: [String: String]]
        /// `NSStringLocalizedFormatKey` per counted string: the sentence the variations slot into.
        let formats: [String: String]
        var keys: Set<String> { Set(strings.keys).union(plurals.keys) }
    }

    private func tables(for language: String) throws -> Tables {
        let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"),
                                 "no \(language).lproj in the app bundle")
        let strings = NSDictionary(contentsOfFile: path + "/Localizable.strings") as? [String: String] ?? [:]
        var plurals: [String: [String: String]] = [:]
        var formats: [String: String] = [:]
        if let dict = NSDictionary(contentsOfFile: path + "/Localizable.stringsdict") as? [String: Any] {
            for (key, value) in dict {
                guard let entry = value as? [String: Any] else { continue }
                // { NSStringLocalizedFormatKey: "%#@v@", v: { one: "...", other: "..." } }
                formats[key] = entry["NSStringLocalizedFormatKey"] as? String
                for (name, spec) in entry where name != "NSStringLocalizedFormatKey" {
                    guard var forms = spec as? [String: String] else { continue }
                    forms.removeValue(forKey: "NSStringFormatSpecTypeKey")
                    forms.removeValue(forKey: "NSStringFormatValueTypeKey")
                    plurals[key] = forms
                }
            }
        }
        return Tables(strings: strings, plurals: plurals, formats: formats)
    }

    func testEveryLanguageTranslatesEveryKey() throws {
        let source = try tables(for: "de").keys   // German is complete by construction; use it as the roster
        XCTAssertGreaterThan(source.count, 150, "the catalog looks truncated")
        for language in Self.languages {
            let t = try tables(for: language)
            let missing = source.subtracting(t.keys).subtracting(Self.untranslated).sorted()
            XCTAssertEqual(missing.count, 0, "\(language) is missing \(missing.count) strings, e.g. \(missing.prefix(3))")
            let empty = t.strings.filter { $0.value.trimmingCharacters(in: .whitespaces).isEmpty }.keys.sorted()
            XCTAssertEqual(empty.count, 0, "\(language) has empty translations: \(empty.prefix(3))")
        }
    }

    func testTranslationsDifferFromEnglish() throws {
        let samples = ["Add Folder…", "Settings…", "Quit DriveSync", "Compare", "Force", "Trash missing"]
        for language in Self.languages {
            let t = try tables(for: language)
            for key in samples {
                let value = try XCTUnwrap(t.strings[key], "\(language) has no entry for \(key)")
                XCTAssertNotEqual(value, key, "\(language) did not translate \(key)")
            }
        }
    }

    func testPluralCategoriesMatchEachLanguage() throws {
        let expected: [String: Set<String>] = [
            "de": ["one", "other"], "es": ["one", "other"], "fr": ["one", "other"],
            "it": ["one", "other"], "pt-BR": ["one", "other"], "sv": ["one", "other"],
            "ja": ["other"], "ko": ["other"], "zh-Hans": ["other"],
            "ro": ["one", "few", "other"],
        ]
        let expectedCount = try tables(for: "de").plurals.count
        XCTAssertGreaterThanOrEqual(expectedCount, 10, "the counted strings look truncated")
        for (language, categories) in expected {
            let t = try tables(for: language)
            XCTAssertEqual(t.plurals.count, expectedCount,
                           "\(language) should have the same counted strings as the source")
            for (key, forms) in t.plurals {
                XCTAssertEqual(Set(forms.keys), categories, "\(language) plural categories for \(key)")
                for (category, value) in forms {
                    // The number may be positional (%1$lld) when a translation reorders values.
                    XCTAssertNotNil(value.firstMatch(of: /%(?:\d+\$)?l?l?d/),
                                    "\(language) \(key) \(category) lost its number: \(value)")
                }
            }
        }
    }

    /// German distinguishes singular and plural; Romanian adds "de" above 19; Japanese has one
    /// form for every count.
    func testRepresentativePluralWording() throws {
        let de = try tables(for: "de").plurals["%lld changes"]
        XCTAssertEqual(de?["one"], "%lld Änderung")
        XCTAssertEqual(de?["other"], "%lld Änderungen")

        let ro = try tables(for: "ro").plurals["%lld changes"]
        XCTAssertEqual(ro?["one"], "%lld schimbare")
        XCTAssertEqual(ro?["few"], "%lld schimbări")
        XCTAssertEqual(ro?["other"], "%lld de schimbări")

        let ja = try tables(for: "ja").plurals["%lld changes"]
        XCTAssertEqual(ja?.count, 1)
        XCTAssertEqual(ja?["other"], "%lld 件の変更")
    }

    /// The source language needs its own plural table, or "1 changes" leaks into the UI.
    func testEnglishPluralsResolveAtRuntime() throws {
        try XCTSkipUnless(Bundle.main.preferredLocalizations.first == "en", "tests are running in another language")
        XCTAssertEqual(Plural.changes(1), "1 change")
        XCTAssertEqual(Plural.changes(3), "3 changes")
        XCTAssertEqual(Plural.deletions(1), "1 deletion")
        XCTAssertEqual(Plural.differences(2), "2 differences")
        XCTAssertEqual(Plural.levels(1), "1 level")
    }

    /// A string with two numbers cannot infer which one drives the plural, so it carries an
    /// explicit substitution. This checks the substitution resolves and keeps both numbers in
    /// the right places.
    func testProgressStringWithTwoNumbers() throws {
        try XCTSkipUnless(Bundle.main.preferredLocalizations.first == "en", "tests are running in another language")
        XCTAssertEqual(String(localized: "\(1) of \(12) done"), "1 of 12 done")
        XCTAssertEqual(String(localized: "\(7) of \(12) done"), "7 of 12 done")
        XCTAssertEqual(String(localized: "\(0) of \(0) done"), "0 of 0 done")
    }

    /// The same string in every other language. A string with two numbers has to say which one
    /// the plural belongs to; leaving that to inference is what the compiler warns about, and
    /// the warning is only visible on a clean build, so it is asserted here instead.
    func testTwoNumberProgressIsASubstitutionEverywhere() throws {
        let key = "%lld of %lld done"
        for language in Self.languages + ["en"] {
            let t = try tables(for: language)
            let forms = try XCTUnwrap(t.plurals[key], "\(language) lost the progress string")
            for (category, value) in forms {
                XCTAssertTrue(value.contains("%1$"), "\(language) \(category) must use the first number: \(value)")
                XCTAssertFalse(value.contains("%2$"), "\(language) \(category) must not pull in the second: \(value)")
            }
            // The sentence names the substitution for the first number and carries the second
            // itself, so neither has to be inferred.
            let format = try XCTUnwrap(t.formats[key], "\(language) has no format for the progress string")
            XCTAssertTrue(format.contains("%1$#@"), "\(language): \(format)")
            XCTAssertTrue(format.contains("%2$lld"), "\(language): \(format)")
        }
    }

    /// Positional specifiers must survive translation: a sentence that reorders its values has
    /// to use %1$@ / %2$@, or the values come out swapped at runtime.
    func testPlaceholdersSurviveTranslation() throws {
        let specifier = /%(?:\d+\$)?(?:@|lld|ld|d)/
        for language in Self.languages {
            let t = try tables(for: language)
            for (key, value) in t.strings where !Self.untranslated.contains(key) {
                let expected = key.matches(of: specifier).count
                let actual = value.matches(of: specifier).count
                XCTAssertEqual(actual, expected, "\(language): \(key) has \(expected) placeholders, translation has \(actual)")
                // More than one value means the order may change, so they must be positional.
                if expected > 1 {
                    XCTAssertTrue(value.contains("%1$"), "\(language): \(key) must use positional placeholders")
                }
            }
        }
    }
}
