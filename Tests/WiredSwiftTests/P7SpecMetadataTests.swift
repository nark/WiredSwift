import XCTest
@testable import WiredSwift

final class P7SpecMetadataTests: XCTestCase {
    func testSpecTypeMappingSupportsAliasesAndUnknownReturnsNil() {
        XCTAssertEqual(P7SpecType.specType(forString: "bool"), .bool)
        XCTAssertEqual(P7SpecType.specType(forString: "enum"), .enum32)
        XCTAssertEqual(P7SpecType.specType(forString: "enum32"), .enum32)
        XCTAssertEqual(P7SpecType.specType(forString: "oobdata"), .oobdata)
        XCTAssertNil(P7SpecType.specType(forString: "definitely-unknown"))
    }

    func testSpecTypeSizeForFixedAndVariableLengthTypes() {
        XCTAssertEqual(P7SpecType.size(forType: .bool), 1)
        XCTAssertEqual(P7SpecType.size(forType: .uint32), 4)
        XCTAssertEqual(P7SpecType.size(forType: .uint64), 8)
        XCTAssertEqual(P7SpecType.size(forType: .uuid), 16)
        XCTAssertEqual(P7SpecType.size(forType: .string), 0)
        XCTAssertEqual(P7SpecType.size(forType: .data), 0)
        XCTAssertEqual(P7SpecType.size(forType: .list), 0)
    }

    func testAParsedSpecificationIsReleasedOnceUnused() throws {
        let xml = try String(contentsOf: TestResources.specURL, encoding: .utf8)
        weak var parsed: P7Spec?
        do {
            let spec = try XCTUnwrap(P7Spec(withString: xml))
            XCTAssertNotNil(spec.protocolVersion)
            XCTAssertFalse(spec.messagesByName.isEmpty)
            parsed = spec
        }
        // It used to stay for ever: its items kept it alive, about 1.4 MB per parsing.
        XCTAssertNil(parsed)
    }

    func testPeersSendingTheSameSpecificationShareOneParsedCopy() throws {
        let xml = try String(contentsOf: TestResources.specURL, encoding: .utf8)
        let first = try XCTUnwrap(P7Spec.peerSpec(parsing: xml))
        XCTAssertTrue(first === P7Spec.peerSpec(parsing: xml))
        XCTAssertNil(P7Spec.peerSpec(parsing: "not a specification"))

        // Only the last few are kept: a peer sending something new each time fills nothing.
        weak var old: P7Spec?
        do { old = P7Spec.peerSpec(parsing: xml + "<!-- 0 -->") }
        XCTAssertNotNil(old)
        for i in 1...P7Spec.peerSpecsLimit { XCTAssertNotNil(P7Spec.peerSpec(parsing: xml + "<!-- \(i) -->")) }
        XCTAssertNil(old)
    }

    func testSpecFieldHasExplicitLengthForStringDataAndListOnly() {
        let spec = P7Spec(withPath: nil)
        let stringField = P7SpecField(name: "name", spec: spec, attributes: ["type": "string"])
        let dataField = P7SpecField(name: "payload", spec: spec, attributes: ["type": "data"])
        let listField = P7SpecField(name: "items", spec: spec, attributes: ["type": "list"])
        let intField = P7SpecField(name: "count", spec: spec, attributes: ["type": "uint32"])

        XCTAssertTrue(stringField.hasExplicitLength())
        XCTAssertTrue(dataField.hasExplicitLength())
        XCTAssertTrue(listField.hasExplicitLength())
        XCTAssertFalse(intField.hasExplicitLength())
    }

    func testSpecItemDescriptionUsesSafeFallbacksWhenIDMissing() {
        let spec = P7Spec(withPath: nil)
        let noID = P7SpecItem(name: "wired.custom", spec: spec, attributes: [:])
        XCTAssertEqual(noID.description, "[?] wired.custom")

        let withID = P7SpecItem(name: "wired.okay", spec: spec, attributes: ["id": "1000"])
        XCTAssertEqual(withID.description, "[1000] wired.okay")
    }

    func testAccountPrivilegesCollectionIncludesFileLabelPrivilege() throws {
        let spec = try XCTUnwrap(P7Spec(withUrl: TestResources.specURL))

        XCTAssertTrue(spec.accountPrivileges?.contains("wired.account.file.set_label") == true)
    }

    func testAccountPrivilegesCollectionIncludesChatReactionsPrivilege() throws {
        let spec = try XCTUnwrap(P7Spec(withUrl: TestResources.specURL))

        XCTAssertTrue(spec.accountPrivileges?.contains("wired.account.chat.add_reactions") == true)
    }

    func testFieldIDsAreUnique() throws {
        let spec = try XCTUnwrap(P7Spec(withUrl: TestResources.specURL))
        let fieldsByID = Dictionary(grouping: spec.fields, by: { $0.id ?? "" })
            .filter { !$0.key.isEmpty }
        let duplicates = fieldsByID
            .filter { $0.value.count > 1 }
            .map { id, fields in "\(id): \(fields.map(\.name).joined(separator: ", "))" }
            .sorted()

        XCTAssertTrue(duplicates.isEmpty, "Duplicate field IDs: \(duplicates.joined(separator: "; "))")
    }
}
