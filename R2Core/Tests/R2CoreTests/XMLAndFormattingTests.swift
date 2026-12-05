import XCTest
@testable import R2Core

final class SimpleXMLTests: XCTestCase {
    func testExtractsValuesInOrder() {
        let xml = """
        <ListBucketResult>
          <Contents><Key>a.txt</Key><Size>10</Size></Contents>
          <Contents><Key>b.txt</Key><Size>20</Size></Contents>
        </ListBucketResult>
        """
        XCTAssertEqual(SimpleXML.values(xml, tag: "Key"), ["a.txt", "b.txt"])
        XCTAssertEqual(SimpleXML.values(xml, tag: "Size"), ["10", "20"])
        XCTAssertEqual(SimpleXML.firstValue(xml, tag: "Size"), "10")
    }

    func testNestedBlocks() {
        let xml = """
        <ListPartsResult>
          <Part><PartNumber>1</PartNumber><ETag>"abc"</ETag><Size>5242880</Size></Part>
          <Part><PartNumber>2</PartNumber><ETag>"def"</ETag><Size>10</Size></Part>
        </ListPartsResult>
        """
        let blocks = SimpleXML.blocks(xml, tag: "Part")
        XCTAssertEqual(blocks.count, 2)
        XCTAssertEqual(SimpleXML.firstValue(blocks[0], tag: "PartNumber"), "1")
        XCTAssertEqual(SimpleXML.firstValue(blocks[1], tag: "Size"), "10")
    }

    func testEntitiesAndCDATA() {
        let xml = """
        <Root>
          <Key>a&amp;b&lt;c&gt;.txt</Key>
          <Note><![CDATA[<script>]]></Note>
        </Root>
        """
        XCTAssertEqual(SimpleXML.firstValue(xml, tag: "Key"), "a&b<c>.txt")
        XCTAssertEqual(SimpleXML.firstValue(xml, tag: "Note"), "<script>")
    }

    func testQuotedETagNormalization() {
        XCTAssertEqual(SimpleXML.quotedETag("abc"), "\"abc\"")
        XCTAssertEqual(SimpleXML.quotedETag("\"abc\""), "\"abc\"")
        XCTAssertEqual(SimpleXML.unquotedETag("\"abc\""), "abc")
        XCTAssertEqual(SimpleXML.unquotedETag("abc"), "abc")
        XCTAssertNil(SimpleXML.unquotedETag(nil))
    }

    func testMissingTagReturnsNil() {
        XCTAssertNil(SimpleXML.firstValue("<Root></Root>", tag: "Nope"))
        XCTAssertTrue(SimpleXML.values("<Root/>", tag: "Key").isEmpty)
    }

    func testHeaderValueNormalization() {
        XCTAssertEqual(SigV4.normalizeHeaderValue("  a   b\t c \n"), "a b c")
        XCTAssertEqual(SigV4.normalizeHeaderValue(""), "")
    }

    func testHTTPDateParsing() {
        XCTAssertNotNil(HTTPDate.parse("Fri, 24 May 2013 00:00:00 GMT"))
        XCTAssertNotNil(HTTPDate.parse("2024-01-01T00:00:00.000Z"))
        XCTAssertNotNil(HTTPDate.parse("2024-01-01T00:00:00Z"))
        XCTAssertNil(HTTPDate.parse("not a date"))
        XCTAssertNil(HTTPDate.parse(nil))
    }
}

final class ByteFormatterTests: XCTestCase {
    func testByteFormatting() {
        XCTAssertEqual(ByteFormatter.string(0), "0 B")
        XCTAssertEqual(ByteFormatter.string(512), "512 B")
        XCTAssertEqual(ByteFormatter.string(1024), "1.0 KB")
        XCTAssertEqual(ByteFormatter.string(1024 * 1024), "1.0 MB")
        XCTAssertEqual(ByteFormatter.string(150 * 1024 * 1024), "150 MB")
    }

    func testSpeedFormatting() {
        XCTAssertEqual(ByteFormatter.speed(0), "—")
        XCTAssertEqual(ByteFormatter.speed(2 * 1024 * 1024), "2.0 MB/s")
    }

    func testRateMeterAveragesOverWindow() {
        var meter = RateMeter(window: 2)
        let start = Date()
        meter.record(bytes: 1024 * 1024, at: start)
        meter.record(bytes: 1024 * 1024, at: start.addingTimeInterval(1))
        let rate = meter.bytesPerSecond(at: start.addingTimeInterval(1))
        XCTAssertGreaterThan(rate, 1_500_000)
        XCTAssertLessThan(rate, 2_500_000)
    }
}
