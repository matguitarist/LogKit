import Foundation
import Testing
@testable import LogKitUI

/// The apps ship in these languages; a string missing one shows in English there.
@Suite("Localization")
struct LocalizationTests {
    static let languages = ["fr", "de", "es", "pt-BR", "zh-Hans"]

    private static var catalogURL: URL {
        URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/LogKitUI/Resources/Localizable.xcstrings")
    }

    /// LogKitUI's resources, with the catalog compiled. `swift build` before
    /// Swift 6.4 (CI's) copies the catalog as is, and only Xcode compiles it:
    /// then it's compiled here, the way Xcode does.
    private static func compiledStrings() throws -> Bundle {
        let built = Bundle.logKitUIResources
        if built.path(forResource: "fr", ofType: "lproj") != nil { return built }
        let folder = FileManager.default.temporaryDirectory.appending(path: "LogKitTests-\(UUID().uuidString).bundle")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tool = Process()
        tool.executableURL = URL(filePath: "/usr/bin/xcrun")
        tool.arguments = ["xcstringstool", "compile", "--output-directory", folder.path(percentEncoded: false),
                          catalogURL.path(percentEncoded: false)]
        try tool.run()
        tool.waitUntilExit()
        try #require(tool.terminationStatus == 0)
        return try #require(Bundle(url: folder))
    }

    @Test("Every viewer string is translated into every language the apps ship")
    func everyStringTranslated() throws {
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: Self.catalogURL)) as? [String: Any]
        let strings = try #require(json?["strings"] as? [String: [String: Any]])
        #expect(!strings.isEmpty)
        var missing: [String] = []
        for (key, entry) in strings {
            let localizations = entry["localizations"] as? [String: Any] ?? [:]
            for language in Self.languages where localizations[language] == nil {
                missing.append("\(key) [\(language)]")
            }
        }
        #expect(missing.isEmpty, "Untranslated: \(missing.sorted().joined(separator: ", "))")
    }

    @Test("French colons use a non-breaking space")
    func frenchNonBreakingColons() throws {
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: Self.catalogURL)) as? [String: Any]
        let strings = try #require(json?["strings"] as? [String: [String: Any]])
        let problems = (((strings["Problems:"]?["localizations"] as? [String: Any])?["fr"] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
        let source = (((strings["Source: %@"]?["localizations"] as? [String: Any])?["fr"] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
        #expect(problems == "Problèmes\u{00A0}:")
        #expect(source == "Source\u{00A0}: %@")
    }

    @Test("Plural strings resolve singular and plural forms across all supported locales")
    func pluralVariations() throws {
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: Self.catalogURL)) as? [String: Any]
        let strings = try #require(json?["strings"] as? [String: [String: Any]])
        for key in ["%lld messages", "%lld of %lld messages", "Cleared at %@ · %lld earlier messages hidden"] {
            let locs = try #require(strings[key]?["localizations"] as? [String: [String: Any]])
            for lang in ["en"] + Self.languages {
                let entry = try #require(locs[lang], "Missing \(lang) for \(key)")
                let hasTopPlural = (entry["variations"] as? [String: Any])?["plural"] != nil
                let hasSubPlural = (entry["substitutions"] as? [String: [String: Any]])?.values.contains {
                    ($0["variations"] as? [String: Any])?["plural"] != nil
                } ?? false
                #expect(hasTopPlural || hasSubPlural, "Missing plural variation for \(key) [\(lang)]")
            }
        }

        // Runtime verification via the compiled LogKitUI resource bundle.
        let bundle = try Self.compiledStrings()
        func localized(_ key: String.LocalizationValue, locale id: String) -> String {
            var resource = LocalizedStringResource(key, bundle: .atURL(bundle.bundleURL))
            resource.locale = Locale(identifier: id)
            return String(localized: resource)
        }
        #expect(localized("\(1) messages", locale: "en") == "1 message")
        #expect(localized("\(5) messages", locale: "en") == "5 messages")
        #expect(localized("\(1) messages", locale: "fr") == "1 message")
        #expect(localized("\(5) messages", locale: "fr") == "5 messages")
        #expect(localized("\(1) messages", locale: "de") == "1 Meldung")
        #expect(localized("\(5) messages", locale: "de") == "5 Meldungen")

        #expect(localized("\(1) of \(1) messages", locale: "en") == "1 of 1 message")
        #expect(localized("\(1) of \(5) messages", locale: "en") == "1 of 5 messages")
        #expect(localized("\(1) of \(5) messages", locale: "fr") == "1 message sur 5")
        #expect(localized("\(3) of \(5) messages", locale: "fr") == "3 messages sur 5")
        #expect(localized("\(1) of \(1) messages", locale: "de") == "1 von 1 Meldung")
        #expect(localized("\(2) of \(5) messages", locale: "de") == "2 von 5 Meldungen")

        #expect(localized("Cleared at \("12:00:00") · \(1) earlier messages hidden", locale: "en")
                == "Cleared at 12:00:00 · 1 earlier message hidden")
        #expect(localized("Cleared at \("12:00:00") · \(4) earlier messages hidden", locale: "en")
                == "Cleared at 12:00:00 · 4 earlier messages hidden")
        #expect(localized("Cleared at \("12:00:00") · \(1) earlier messages hidden", locale: "fr")
                == "Effacé à 12:00:00 · 1 message antérieur masqué")
        #expect(localized("Cleared at \("12:00:00") · \(4) earlier messages hidden", locale: "fr")
                == "Effacé à 12:00:00 · 4 messages antérieurs masqués")
    }
}
