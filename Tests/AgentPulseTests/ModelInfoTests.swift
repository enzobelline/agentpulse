import XCTest
@testable import AgentPulseLib

/// Mirrors Tests/test_metrics.py — the Python and Swift sides must agree on
/// context windows and synthetic-line handling.
final class ModelInfoTests: XCTestCase {

    // MARK: - isSynthetic

    func testSyntheticDetected() {
        XCTAssertTrue(ModelInfo.isSynthetic("<synthetic>"))
        XCTAssertTrue(ModelInfo.isSynthetic(""))
    }

    func testRealModelsPass() {
        XCTAssertFalse(ModelInfo.isSynthetic("claude-fable-5"))
        XCTAssertFalse(ModelInfo.isSynthetic("claude-opus-4-7"))
    }

    // MARK: - version(of:)

    func testVersionMajorMinor() {
        XCTAssertEqual(ModelInfo.version(of: "claude-opus-4-5-20251101"), 4.5)
        XCTAssertEqual(ModelInfo.version(of: "claude-haiku-4-5-20251001"), 4.5)
        XCTAssertEqual(ModelInfo.version(of: "claude-opus-4-1-20250805"), 4.1)
        XCTAssertEqual(ModelInfo.version(of: "claude-opus-4-7[1m]"), 4.7)
    }

    func testVersionSingleDigitMajor() {
        XCTAssertEqual(ModelInfo.version(of: "claude-fable-5"), 5.0)
        XCTAssertEqual(ModelInfo.version(of: "claude-sonnet-5"), 5.0)
    }

    func testVersionDateStampIgnored() {
        XCTAssertEqual(ModelInfo.version(of: "claude-3-5-haiku-20241022"), 3.5)
    }

    func testVersionNoNumbers() {
        XCTAssertNil(ModelInfo.version(of: "claude-fable"))
        XCTAssertNil(ModelInfo.version(of: ""))
    }

    // MARK: - contextWindow(forModel:)

    func testOpusAndClaude5FamiliesMapTo1M() {
        XCTAssertEqual(ModelInfo.contextWindow(forModel: "claude-opus-4-7"), 1_000_000)
        XCTAssertEqual(ModelInfo.contextWindow(forModel: "claude-opus-5"), 1_000_000)
        XCTAssertEqual(ModelInfo.contextWindow(forModel: "claude-fable-5"), 1_000_000)
        XCTAssertEqual(ModelInfo.contextWindow(forModel: "claude-mythos-5"), 1_000_000)
    }

    func test46AndLaterMapTo1M() {
        XCTAssertEqual(ModelInfo.contextWindow(forModel: "claude-sonnet-4-6"), 1_000_000)
        XCTAssertEqual(ModelInfo.contextWindow(forModel: "claude-sonnet-5"), 1_000_000)
    }

    func testOlderSonnetHaikuMapTo200k() {
        XCTAssertEqual(ModelInfo.contextWindow(forModel: "claude-sonnet-4-5"), 200_000)
        XCTAssertEqual(ModelInfo.contextWindow(forModel: "claude-haiku-4-5-20251001"), 200_000)
    }

    func testUnknownMapsTo200k() {
        XCTAssertEqual(ModelInfo.contextWindow(forModel: ""), 200_000)
        XCTAssertEqual(ModelInfo.contextWindow(forModel: "claude-something"), 200_000)
    }

    // MARK: - overrides

    func testExactOverrideWins() {
        let overrides = ["claude-fable-5": 200_000]
        XCTAssertEqual(ModelInfo.contextWindow(forModel: "claude-fable-5", overrides: overrides), 200_000)
        // Other models untouched
        XCTAssertEqual(ModelInfo.contextWindow(forModel: "claude-opus-5", overrides: overrides), 1_000_000)
    }

    func testSubstringMatchAndLongestKeyWins() {
        let overrides = ["sonnet": 500_000, "claude-sonnet-5": 750_000]
        XCTAssertEqual(ModelInfo.contextWindow(forModel: "claude-sonnet-5", overrides: overrides), 750_000)
        XCTAssertEqual(ModelInfo.contextWindow(forModel: "claude-sonnet-4-5", overrides: overrides), 500_000)
    }

    func testNonpositiveOverrideIgnored() {
        XCTAssertEqual(ModelInfo.contextWindow(forModel: "claude-fable-5", overrides: ["fable": 0]), 1_000_000)
    }

    // MARK: - config parsing

    func testWindowOverridesParsing() {
        let json = #"{"context_windows": {"claude-fable-5": 1000000, "sonnet": 500000}}"#
        let parsed = ModelInfo.windowOverrides(fromConfigData: Data(json.utf8))
        XCTAssertEqual(parsed, ["claude-fable-5": 1_000_000, "sonnet": 500_000])
    }

    func testWindowOverridesMalformedInput() {
        XCTAssertEqual(ModelInfo.windowOverrides(fromConfigData: Data("not json{".utf8)), [:])
        XCTAssertEqual(ModelInfo.windowOverrides(fromConfigData: Data("{}".utf8)), [:])
        let badValues = #"{"context_windows": {"fable": "big", "opus": -5}}"#
        XCTAssertEqual(ModelInfo.windowOverrides(fromConfigData: Data(badValues.utf8)), [:])
    }
}
