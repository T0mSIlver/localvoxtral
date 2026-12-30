import XCTest

@testable import localvoxtralCore

final class SpeechModelCatalogTests: XCTestCase {
    func testManagedCatalogContainsOnlyBundledHelpers() {
        XCTAssertEqual(BackendCatalog.speechd.displayName, "Dictation engine")
        XCTAssertEqual(BackendCatalog.speechd.executableName, "localvoxtral-speechd")
        XCTAssertEqual(BackendCatalog.speechd.port, 8471)
        XCTAssertEqual(BackendCatalog.all.map(\.id), ["speechd", "polishd"])
        XCTAssertEqual(BackendCatalog.polishd.executableName, "localvoxtral-polishd")
    }

    func testSpeechModelCatalogPinsFullCommitSHA() {
        let option = SpeechModelCatalog.defaultOption
        XCTAssertEqual(option.repoID, "T0mSIlver/Voxtral-Mini-4B-Realtime-2602-4bit-qhead")
        XCTAssertEqual(option.engine, .voxtral)
        XCTAssertEqual(option.revision.count, 40)
        XCTAssertTrue(option.revision.allSatisfy(\.isHexDigit))
    }

    /// The build host serves one test service per row of this list, and eval-e2e
    /// scores whichever one it names. A catalog model without a row cannot be
    /// scored there, and a stale row serves weights the app no longer ships.
    func testBuildHostServesEveryCatalogModelAtItsPin() throws {
        let list = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("scripts/mac/test-speech-models.tsv")
        let rows = try String(contentsOf: list, encoding: .utf8)
            .split(separator: "\n")
            .filter { !$0.hasPrefix("#") && !$0.allSatisfy(\.isWhitespace) }
            .map { $0.split(whereSeparator: \.isWhitespace).map(String.init) }

        XCTAssertTrue(rows.allSatisfy { $0.count == 4 }, "\(rows)")
        XCTAssertEqual(rows.count, SpeechModelCatalog.options.count, "one row per model")
        XCTAssertEqual(
            Set(rows.map { "\($0[2])@\($0[3])" }),
            Set(SpeechModelCatalog.options.map { "\($0.repoID)@\($0.revision)" })
        )
        XCTAssertEqual(Set(rows.map { $0[0] }).count, rows.count, "names must be unique")
        XCTAssertEqual(Set(rows.map { $0[1] }).count, rows.count, "ports must be unique")
        // lv-test-servers.sh and the build gate accept 8000-8079 only.
        XCTAssertTrue(
            rows.allSatisfy { Int($0[1]).map { (8000...8079).contains($0) } ?? false },
            "ports must stay in 8000-8079"
        )
        // CI and older build gates reach Voxtral on 8000 without reading the list.
        XCTAssertEqual(rows.first { $0[0] == "voxtral" }?[1], "8000")
    }

    func testEveryCatalogEntryIsUniqueAndPinnedToACommit() {
        let repoIDs = SpeechModelCatalog.options.map(\.repoID)
        XCTAssertEqual(Set(repoIDs).count, repoIDs.count)
        for option in SpeechModelCatalog.options {
            XCTAssertEqual(option.revision.count, 40, option.repoID)
            XCTAssertTrue(option.revision.allSatisfy(\.isHexDigit), option.repoID)
        }
    }

    func testNemotronEntriesPinTheirRevisionsAndEngine() throws {
        let pins = [
            "mlx-community/nemotron-3.5-asr-streaming-0.6b-8bit": "7279359e4481b5e9e185a318bd618e429c6d86cd",
            "T0mSIlver/nemotron-labs-unified-asr-0.6b-8bit": "b7108f135cd732fbdf86af5fa7bc8a30f38cb069",
        ]
        for (repoID, revision) in pins {
            let option = try XCTUnwrap(SpeechModelCatalog.option(forRepoID: repoID))
            XCTAssertEqual(option.engine, .nemotron, repoID)
            XCTAssertEqual(option.revision, revision, repoID)
            // The whole point of the Nemotron entries: they are the small ones.
            XCTAssertLessThan(option.sizeOnDiskGB, SpeechModelCatalog.defaultOption.sizeOnDiskGB, repoID)
        }
    }

    /// The app passes `--engine <rawValue>` and the helper's
    /// `SpeechASREngineKind` parses it; the helper is a separate package, so
    /// its accepted values are spelled out here.
    func testCatalogEnginesAreNamesTheHelperAccepts() {
        for option in SpeechModelCatalog.options {
            XCTAssertTrue(["voxtral", "nemotron"].contains(option.engine.rawValue), option.repoID)
        }
    }

    /// Unified takes a language hint for exactly the 25 languages of NVIDIA's
    /// model card; the other models detect the language themselves.
    func testOnlyUnifiedTakesALanguageAndExactlyItsTwentyFive() throws {
        let unified = try XCTUnwrap(
            SpeechModelCatalog.option(forRepoID: "T0mSIlver/nemotron-labs-unified-asr-0.6b-8bit")
        )
        XCTAssertEqual(
            Set(unified.capabilities.languages),
            ["bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de", "el", "hu", "it",
             "lv", "lt", "mt", "pl", "pt", "ro", "sk", "sl", "es", "sv", "ru", "uk"]
        )
        XCTAssertEqual(unified.capabilities.languages.count, 25)
        for option in SpeechModelCatalog.options where option.repoID != unified.repoID {
            XCTAssertEqual(option.capabilities.languages, [], option.repoID)
        }
    }

    func testLanguagePickerListsNamesAlphabetically() {
        let entries = SpeechModelPickerSupport.languageEntries(["fr", "de", "en"], locale: Locale(identifier: "en_US"))
        XCTAssertEqual(entries.map(\.code), ["en", "fr", "de"])
        XCTAssertEqual(entries.map(\.name), ["English", "French", "German"])
    }

    func testPickerMenuLabelNamesTheSize() throws {
        let option = try XCTUnwrap(
            SpeechModelCatalog.option(
                forRepoID: "mlx-community/nemotron-3.5-asr-streaming-0.6b-8bit"
            )
        )
        // The size renders in the user's locale (0.8 / 0,8), so assert around it.
        XCTAssertEqual(option.sizeOnDiskGB, 0.8)
        let label = SpeechModelPickerSupport.menuLabel(for: option)
        XCTAssertTrue(label.hasPrefix("Nemotron 3.5 ASR Streaming 0.6B (8-bit) — "), label)
        XCTAssertTrue(label.hasSuffix(" GB"), label)
    }

    func testLocalCheckpointOverrideInfersEngineAndDelay() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("lvx-local-ckpt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: tmp) }

        let voxDir = tmp.appendingPathComponent("vox80")
        try FileManager.default.createDirectory(at: voxDir, withIntermediateDirectories: true)
        try Data(#"{"model_type":"voxtral_realtime","transcription_delay_ms":80}"#.utf8)
            .write(to: voxDir.appendingPathComponent("config.json"))
        try Data().write(to: voxDir.appendingPathComponent("model.safetensors"))

        let vox = try XCTUnwrap(SpeechLocalCheckpointOverride.resolve(directoryPath: voxDir.path))
        XCTAssertEqual(vox.engine, .voxtral)
        XCTAssertEqual(vox.transcriptionDelayMs, 80)
        XCTAssertNil(vox.transcriptMode)
        XCTAssertNoThrow(try vox.validate())

        let cohDir = tmp.appendingPathComponent("cohere2")
        try FileManager.default.createDirectory(at: cohDir, withIntermediateDirectories: true)
        try Data(#"{"model_type":"cohere_asr_v2"}"#.utf8)
            .write(to: cohDir.appendingPathComponent("config.json"))
        try Data().write(to: cohDir.appendingPathComponent("model.safetensors"))

        let coh = try XCTUnwrap(
            SpeechLocalCheckpointOverride.resolve(
                directoryPath: cohDir.path,
                transcriptModeOverride: "verbatim"
            )
        )
        XCTAssertEqual(coh.engine, .cohere)
        XCTAssertNil(coh.transcriptionDelayMs)
        XCTAssertEqual(coh.transcriptMode, "verbatim")
        XCTAssertNoThrow(try coh.validate())
    }
}
