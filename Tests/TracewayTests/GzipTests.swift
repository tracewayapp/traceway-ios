#if canImport(zlib)
import XCTest
@testable import Traceway

final class GzipTests: XCTestCase {

    func testGzipMagicBytes() throws {
        let input = Data("hello traceway".utf8)
        let compressed = try XCTUnwrap(Gzip.compress(input))
        XCTAssertGreaterThanOrEqual(compressed.count, 2)
        XCTAssertEqual(compressed[compressed.startIndex], 0x1f)
        XCTAssertEqual(compressed[compressed.index(after: compressed.startIndex)], 0x8b)
    }

    func testRoundTrip() throws {
        let input = Data(#"{"collectionFrames":[],"appVersion":"1.0.0","serverName":""}"#.utf8)
        let compressed = try XCTUnwrap(Gzip.compress(input))
        let restored = try XCTUnwrap(Gzip.decompress(compressed))
        XCTAssertEqual(restored, input)
    }

    func testRoundTripLargePayload() throws {
        let big = String(repeating: "The quick brown fox. ", count: 5000)
        let input = Data(big.utf8)
        let compressed = try XCTUnwrap(Gzip.compress(input))
        XCTAssertLessThan(compressed.count, input.count, "should actually compress")
        let restored = try XCTUnwrap(Gzip.decompress(compressed))
        XCTAssertEqual(restored, input)
    }

    func testRoundTripHighlyCompressiblePayloadOver64KiB() throws {
        // Compresses well below one 16 KiB inflate output chunk, so zlib
        // consumes all input (`avail_in == 0`) while still holding >48 KiB
        // of buffered output (`avail_out == 0`, status == Z_OK).
        let input = Data(String(repeating: "a", count: 65_536).utf8)
        let compressed = try XCTUnwrap(Gzip.compress(input))
        XCTAssertLessThan(compressed.count, 1024)
        let restored = try XCTUnwrap(Gzip.decompress(compressed))
        XCTAssertEqual(restored.count, 65_536)
        XCTAssertEqual(restored, input)
    }

    func testRoundTripExactInflateChunkBoundary() throws {
        let input = Data(String(repeating: "a", count: 16_384).utf8)
        let compressed = try XCTUnwrap(Gzip.compress(input))
        let restored = try XCTUnwrap(Gzip.decompress(compressed))
        XCTAssertEqual(restored, input)
    }

    func testDecompressRejectsTruncatedStream() throws {
        let input = Data(String(repeating: "hello traceway ", count: 200).utf8)
        let compressed = try XCTUnwrap(Gzip.compress(input))
        XCTAssertGreaterThan(compressed.count, 12)
        XCTAssertNil(Gzip.decompress(compressed.dropLast(4)))
        XCTAssertNil(Gzip.decompress(compressed.prefix(compressed.count / 2)))
    }
}
#endif
