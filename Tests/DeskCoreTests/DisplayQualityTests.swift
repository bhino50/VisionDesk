import XCTest
@testable import DeskCore

final class DisplayQualityTests: XCTestCase {
    func testAutomaticPreservesTextDetailWhenAddingDisplays() throws {
        let single = DisplayQuality.automatic.profile(displayCount: 1)
        for count in 1...4 {
            let profile = DisplayQuality.automatic.profile(displayCount: count)
            let size = try DisplayCaptureSize(pixelWidth: 2560, aspectWidth: 2560,
                                              aspectHeight: 1440, format: .h264, quality: profile)
            XCTAssertEqual(size.width, 2560, "Adding a display must not reduce source detail.")
            XCTAssertEqual(size.height, 1440)
            XCTAssertEqual(profile.maximumBitRate, single.maximumBitRate)
            XCTAssertEqual(profile, .sharp)
        }
    }

    func testExplicitEfficientProfileRemainsAvailable() {
        for count in [0, 1, 4] {
            XCTAssertEqual(DisplayQuality.sharperText.profile(displayCount: count), .sharp)
            XCTAssertEqual(DisplayQuality.efficient.profile(displayCount: count), .efficient)
        }
    }

    func testUnknownPreferencesUseAutomaticAndKnownValuesRoundTrip() {
        XCTAssertEqual(DisplayQuality(savedValue: nil), .automatic)
        XCTAssertEqual(DisplayQuality(savedValue: "unknown future mode"), .automatic)
        for quality in DisplayQuality.allCases {
            XCTAssertEqual(DisplayQuality(savedValue: quality.rawValue), quality)
        }
    }

    func testSharpProfileUsesMoreSourceDetailWithoutUpscaling() throws {
        for (width, height, expectedWidth, expectedHeight) in [
            (3840, 2160, 2560, 1440), (2160, 3840, 2160, 3840),
            (1920, 1080, 1920, 1080), (1080, 1920, 1080, 1920)
        ] {
            let size = try DisplayCaptureSize(pixelWidth: width, aspectWidth: width,
                                               aspectHeight: height, format: .h264, quality: .sharp)
            XCTAssertEqual(size.width, expectedWidth)
            XCTAssertEqual(size.height, expectedHeight)
        }
        let retina = try DisplayCaptureSize(pixelWidth: 2880, aspectWidth: 1440,
                                             aspectHeight: 900, format: .h264, quality: .sharp)
        XCTAssertEqual(retina.width, 2560)
        XCTAssertEqual(retina.height, 1600)
    }

    func testEveryProfilePreservesAllocationAndPaddedVideoBounds() throws {
        for profile in DisplayQuality.Profile.allCases {
            for format in DisplayCaptureSize.Format.allCases {
                for (width, height) in [(2160, 5120), (2160, 7680), (2880, 5120), (3840, 2160),
                                        (3840, 3840), (2160, 3840), (Int.max, Int.max)] {
                    let size = try DisplayCaptureSize(pixelWidth: width, aspectWidth: width,
                                                       aspectHeight: height, format: format, quality: profile)
                    XCTAssertLessThanOrEqual(size.width, min(width, profile.maximumWidth))
                    XCTAssertLessThanOrEqual(size.width * size.height, EncodedVideoFrame.maximumPixels)
                    let quantum = format == .h264 ? 2.0 : 1.0
                    let minScale = max(Double(size.width) / Double(width), Double(size.height) / Double(height))
                    let maxScale = min((Double(size.width) + quantum) / Double(width),
                                       (Double(size.height) + quantum) / Double(height))
                    XCTAssertLessThanOrEqual(minScale, maxScale + 1e-12)
                    if format == .h264 {
                        let codedWidth = (size.width + 15) / 16 * 16
                        let codedHeight = (size.height + 15) / 16 * 16
                        XCTAssertLessThanOrEqual(codedWidth, 4096)
                        XCTAssertLessThanOrEqual(codedHeight, 4096)
                        XCTAssertLessThanOrEqual(codedWidth * codedHeight, EncodedVideoFrame.maximumPixels)
                        XCTAssertLessThanOrEqual(codedWidth * codedHeight * H264Geometry.bytesPerCodedPixel,
                                                 H264DecoderBudget.perStreamLimit)
                        XCTAssertTrue(size.width.isMultiple(of: 2) && size.height.isMultiple(of: 2))
                    }
                }
            }
        }
    }

    func testProfileBitRatesAndRemoteCaps() {
        XCTAssertEqual(DisplayQuality.Profile.sharp.maximumWidth, 2_560)
        XCTAssertEqual(DisplayQuality.Profile.sharp.maximumBitRate, 30_000_000)
        XCTAssertEqual(DisplayQuality.Profile.sharp.bitsPerPixelPerFrame, 0.14, accuracy: 1e-12)
        XCTAssertEqual(DisplayQuality.Profile.sharp.maximumBitRate(remote: false), 30_000_000)
        XCTAssertEqual(DisplayQuality.Profile.sharp.maximumBitRate(remote: true), 14_000_000)

        XCTAssertEqual(DisplayQuality.Profile.efficient.maximumWidth, 1_920)
        XCTAssertEqual(DisplayQuality.Profile.efficient.maximumBitRate, 10_000_000)
        XCTAssertEqual(DisplayQuality.Profile.efficient.bitsPerPixelPerFrame, 0.10, accuracy: 1e-12)
        XCTAssertEqual(DisplayQuality.Profile.efficient.maximumBitRate(remote: false), 10_000_000)
        XCTAssertEqual(DisplayQuality.Profile.efficient.maximumBitRate(remote: true), 6_000_000)

        for profile in DisplayQuality.Profile.allCases {
            XCTAssertEqual(profile.maximumBitRate(remote: false), profile.maximumBitRate)
            XCTAssertLessThan(profile.maximumBitRate(remote: true), profile.maximumBitRate(remote: false))
        }
    }

    func testTargetFrameRateSavedValuesAndRawValues() {
        XCTAssertEqual(TargetFrameRate.allCases, [.auto, .fps60, .fps90, .fps120])
        XCTAssertEqual(TargetFrameRate.auto.rawValue, 0)
        XCTAssertEqual(TargetFrameRate.fps60.rawValue, 60)
        XCTAssertEqual(TargetFrameRate.fps90.rawValue, 90)
        XCTAssertEqual(TargetFrameRate.fps120.rawValue, 120)

        for rate in TargetFrameRate.allCases {
            XCTAssertEqual(TargetFrameRate(savedValue: rate.rawValue), rate)
        }
        for unknown in [Int.min, -60, -1, 30, 45, 75, 100, 144, Int.max] {
            XCTAssertEqual(TargetFrameRate(savedValue: unknown), .auto)
        }
    }

    func testTargetFrameRateTitlesAndExplanations() {
        XCTAssertEqual(TargetFrameRate.auto.title, "Auto (90 Hz)")
        XCTAssertEqual(TargetFrameRate.fps60.title, "60 Hz")
        XCTAssertEqual(TargetFrameRate.fps90.title, "90 Hz")
        XCTAssertEqual(TargetFrameRate.fps120.title, "120 Hz")

        for rate in TargetFrameRate.allCases {
            XCTAssertFalse(rate.explanation.allSatisfy(\.isWhitespace))
        }
        XCTAssertEqual(Set(TargetFrameRate.allCases.map(\.explanation)).count, TargetFrameRate.allCases.count)

        for quality in DisplayQuality.allCases {
            XCTAssertFalse(quality.explanation.allSatisfy(\.isWhitespace))
        }
    }
}
