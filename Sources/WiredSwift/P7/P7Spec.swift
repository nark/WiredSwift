//
//  Spec.swift
//  Wired
//
//  Created by Rafael Warnault on 17/07/2019.
//  Copyright © 2019 Read-Write. All rights reserved.
//

import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
import AEXML

public typealias SpecItem       = P7SpecItem
public typealias SpecType       = P7SpecType
public typealias SpecField      = P7SpecField
public typealias SpecMessage    = P7SpecMessage
public typealias SpecError      = P7SpecError

/**
 This class is a wrapper for the Wired 2.0 specification.
 The specification is based on a XML file named "wired.xml"
 that defines types, fields, messages, transactions and many
 other data-structures that are used by the Wired protocol.
 The Spec class is mainly used to construct, handle
 and verify messages against the specification. It defines
 a set of classes and methods that abstract and optimize
 operations around the XML specification.
 
 The Spec class also takes care of the built-in XSD specification
 internally used by the protocol to establish communication.
 
     // Initialize a specification based on a XML file
     spec = Spec(withPath: "wired.xml")
 
 @author Rafaël Warnault (mailto:rw@read-write.fr)
 */
public class P7Spec: NSObject, XMLParserDelegate {
    private var parser: XMLParser = XMLParser(data: Data())

    public var xml: String?

    public var builtinProtocolVersion: String?
    public var protocolVersion: String?
    public var protocolName: String?
    /// Whether the last XML text loaded was read to its end without error.
    private(set) var wellFormed = true

    public var fields: [SpecField]             = []
    public var fieldsByName: [String: SpecField]      = [:]
    public var fieldsByID: [UInt32: SpecField]         = [:]

    public var messages: [SpecMessage]           = []
    public var messagesByName: [String: SpecMessage]    = [:]
    public var messagesByID: [Int: SpecMessage]       = [:]

    private var accountPrivilegesLock: Bool = false
    public var accountPrivileges: [String]?

    public var errors: [SpecError]             = []
    public var errorsByID: [Int: SpecError]         = [:]
    public var errorsByName: [String: SpecError]         = [:]

    private var currentMessage: SpecMessage?

    public var path: String?

    /**
     The following XML long string contains the built-in XSD
     specification against which the Wired protocol is built.
     
     This part of the specification is responsible of the connection
     handshake, setup of encryption, compression settings, and compatibility
     check between peers.
     
     This scheame is automatically loaded alongside the hosted
     specification loaded at `init()`
     */
    public var p7xml: String = """
<?xml version="1.0" encoding="UTF-8"?>
<p7:protocol xmlns:p7="http://wired.read-write.fr/P7/Specification"
       xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
       xsi:schemaLocation="http://wired.read-write.fr/wired/html/p7-specification.xsd"
       name="P7"
       version="1.5">

  <p7:types>
    <p7:type name="bool" id="1" size="1" />
    <p7:type name="enum" id="2" size="4" />
    <p7:type name="int32" id="3" size="4" />
    <p7:type name="uint32" id="4" size="4" />
    <p7:type name="int64" id="5" size="8" />
    <p7:type name="uint64" id="6" size="8" />
    <p7:type name="double" id="7" size="8" />
    <p7:type name="string" id="8" />
    <p7:type name="uuid" id="9" size="16" />
    <p7:type name="date" id="10" size="8" />
    <p7:type name="data" id="11" />
    <p7:type name="oobdata" id="12" size="8" />
    <p7:type name="list" id="13" />
  </p7:types>

  <p7:fields>
    <p7:field name="p7.handshake.version" type="string" id="1" />
    <p7:field name="p7.handshake.protocol.name" type="string" id="2" />
    <p7:field name="p7.handshake.protocol.version" type="string" id="3" />
    <p7:field name="p7.handshake.compression" type="enum" id="4">
      <p7:enum name="p7.handshake.compression.deflate" value="2" />
    </p7:field>
    <p7:field name="p7.handshake.encryption" type="enum" id="5">
        <p7:enum name="p7.handshake.encryption.ecdh_aes256_sha256" value="2" />
        <p7:enum name="p7.handshake.encryption.ecdh_chacha20_sha256" value="3" />
    </p7:field>
    <p7:field name="p7.handshake.checksum" type="enum" id="6">
      <p7:enum name="p7.handshake.checksum.sha2_256" value="2" />
      <p7:enum name="p7.handshake.checksum.sha3_256" value="3" />
      <p7:enum name="p7.handshake.checksum.hmac_256" value="4" />
      <p7:enum name="p7.handshake.checksum.poly_1305" value="5" />
    </p7:field>
    <p7:field name="p7.handshake.compatibility_check" type="bool" id="7" />

    <p7:field name="p7.encryption.public_key" id="9" type="data" />
    <p7:field name="p7.encryption.cipher.key" id="10" type="data" />
    <p7:field name="p7.encryption.username" id="12" type="data" />
    <p7:field name="p7.encryption.client_password" id="13" type="data" />
    <p7:field name="p7.encryption.server_password" id="14" type="data" />
    <!-- Per-session client nonce; server uses it to derive the expected salted password hash -->
    <p7:field name="p7.encryption.password_salt" id="17" type="data" />
    <!-- Per-user stored salt sent encrypted by the server; client uses it to derive the base hash -->
    <p7:field name="p7.encryption.stored_salt"   id="18" type="data" />
    <!-- New in P7 v1.3: server persistent identity key (raw P256 public key, 64 bytes) -->
    <p7:field name="p7.encryption.server_identity_key" id="19" type="data" />
    <!-- New in P7 v1.3: ECDSA signature over the ephemeral ECDH public key, signed by identity key -->
    <p7:field name="p7.encryption.server_identity_sig" id="20" type="data" />
    <!-- New in P7 v1.3: if true, clients MUST reject connections when the server identity key changes -->
    <p7:field name="p7.encryption.strict_identity" id="21" type="bool" />
    <!-- New in P7 v1.4: if true, the account was migrated from Wired 2.5 and uses a SHA1 password hash.
         The client must hash its password with SHA1 instead of SHA256 for this session, and
         will be required to set a new password immediately after login. -->
    <p7:field name="p7.encryption.legacy_password" id="22" type="bool" />
    <!-- New in P7 v1.5: hybrid key exchange. The server's one-time ML-KEM-768 public key, and the
         ciphertext the client answers with. The session keys then depend on both the ECDH
         secret and the ML-KEM one. Only sent to a peer that announced 1.5 or later. -->
    <p7:field name="p7.encryption.kem_public_key" id="23" type="data" />
    <p7:field name="p7.encryption.kem_ciphertext" id="24" type="data" />
    <!-- New in P7 v1.5: the server's persistent ML-DSA-65 identity key and its signature over
         the same data as the P256 one. -->
    <p7:field name="p7.encryption.server_identity_pq_key" id="25" type="data" />
    <p7:field name="p7.encryption.server_identity_pq_sig" id="26" type="data" />

    <p7:field name="p7.compatibility_check.specification" id="15" type="string" />
    <p7:field name="p7.compatibility_check.status" id="16" type="bool" />
  </p7:fields>

  <p7:messages>
    <p7:message name="p7.handshake.client_handshake" id="1">
      <p7:parameter field="p7.handshake.version" use="required" />
      <p7:parameter field="p7.handshake.protocol.name" use="required" />
      <p7:parameter field="p7.handshake.protocol.version" use="required" />
      <p7:parameter field="p7.handshake.encryption" />
      <p7:parameter field="p7.handshake.compression" />
      <p7:parameter field="p7.handshake.checksum" />
    </p7:message>

    <p7:message name="p7.handshake.server_handshake" id="2">
      <p7:parameter field="p7.handshake.version" use="required" />
      <p7:parameter field="p7.handshake.protocol.name" use="required" />
      <p7:parameter field="p7.handshake.protocol.version" use="required" />
      <p7:parameter field="p7.handshake.encryption" />
      <p7:parameter field="p7.handshake.compression" />
      <p7:parameter field="p7.handshake.checksum" />
      <p7:parameter field="p7.handshake.compatibility_check" />
    </p7:message>

    <p7:message name="p7.handshake.acknowledge" id="3">
      <p7:parameter field="p7.handshake.compatibility_check" />
    </p7:message>

    <!-- P7 v1.3: server_key now carries the persistent identity key and its signature for TOFU -->
    <p7:message name="p7.encryption.server_key" id="4">
      <p7:parameter field="p7.encryption.public_key" use="required" />
      <p7:parameter field="p7.encryption.server_identity_key" />
      <p7:parameter field="p7.encryption.server_identity_sig" />
      <p7:parameter field="p7.encryption.strict_identity" />
      <p7:parameter field="p7.encryption.kem_public_key" />
      <p7:parameter field="p7.encryption.server_identity_pq_key" />
      <p7:parameter field="p7.encryption.server_identity_pq_sig" />
    </p7:message>

    <!-- In P7 v1.2 cipher.key and username moved to username_request (separate round trip) -->
    <p7:message name="p7.encryption.client_key" id="5">
      <p7:parameter field="p7.encryption.client_password" use="required" />
      <p7:parameter field="p7.encryption.password_salt"   use="required" />
    </p7:message>

    <p7:message name="p7.encryption.acknowledge" id="6">
      <p7:parameter field="p7.encryption.server_password" use="required" />
    </p7:message>

    <p7:message name="p7.encryption.authentication_error" id="7" />

    <!-- New in P7 v1.2: client sends identity first so server can look up per-user salt -->
    <p7:message name="p7.encryption.username_request" id="10">
      <p7:parameter field="p7.encryption.cipher.key" use="required" />
      <p7:parameter field="p7.encryption.username"   use="required" />
      <p7:parameter field="p7.encryption.kem_ciphertext" />
    </p7:message>

    <!-- New in P7 v1.2: server sends per-user stored salt (encrypted) before client proves password.
         In P7 v1.4 the optional legacy_password flag indicates the account uses a SHA1 hash. -->
    <p7:message name="p7.encryption.server_challenge" id="11">
      <p7:parameter field="p7.encryption.stored_salt" use="required" />
      <p7:parameter field="p7.encryption.legacy_password" />
    </p7:message>

    <p7:message name="p7.compatibility_check.specification" id="8">
      <p7:parameter field="p7.compatibility_check.specification" use="required" />
    </p7:message>

    <p7:message name="p7.compatibility_check.status" id="9">
      <p7:parameter field="p7.compatibility_check.status" use="required" />
    </p7:message>
  </p7:messages>

  <p7:transactions>
    <p7:transaction message="p7.handshake.client_handshake" originator="client" use="required">
      <p7:reply message="p7.handshake.server_handshake" count="1" use="required" />
    </p7:transaction>

    <p7:transaction message="p7.handshake.server_handshake" originator="server" use="required">
      <p7:reply message="p7.handshake.acknowledge" count="1" use="required" />
    </p7:transaction>

    <p7:transaction message="p7.encryption.server_key" originator="server" use="required">
      <p7:reply message="p7.encryption.username_request" count="1" use="required" />
    </p7:transaction>

    <p7:transaction message="p7.encryption.username_request" originator="client" use="required">
      <p7:reply message="p7.encryption.server_challenge" count="1" use="required" />
    </p7:transaction>

    <p7:transaction message="p7.encryption.server_challenge" originator="server" use="required">
      <p7:reply message="p7.encryption.client_key" count="1" use="required" />
    </p7:transaction>

    <p7:transaction message="p7.encryption.client_key" originator="client" use="required">
      <p7:or>
        <p7:reply message="p7.encryption.acknowledge" count="1" use="required" />
        <p7:reply message="p7.encryption.authentication_error" count="1" use="required" />
      </p7:or>
    </p7:transaction>

    <p7:transaction message="p7.compatibility_check.specification" originator="both" use="required">
      <p7:reply message="p7.compatibility_check.status" count="1" use="required" />
    </p7:transaction>
  </p7:transactions>
</p7:protocol>
"""

    /**
    Init the built-in spec
    */

    private override init() {
        super.init()

        let data = p7xml.data(using: .utf8)
        self.parser = XMLParser(data: data!)
        self.parser.delegate = self

        self.parser.parse()

        do {
            let builtinDoc = try AEXMLDocument(xml: p7xml)
            self.builtinProtocolVersion = builtinDoc.root.attributes["version"]

        } catch {
            Logger.error("ERROR: Cannot parse built-in spec, fatal")
        }
    }

    /**
     Init a new specification object for a given XML
     specification file.

    - Parameters:
        - path: The path of your XML specification file

    - Returns: An instance of P7Spec
    */
    public convenience init(withPath path: String? = nil) {
        self.init()

        if let p = path {
            self.loadFile(path: p)
        } else {
            if let url = WiredProtocolSpec.bundledSpecURL() {
                self.loadFile(at: url)
            // SECURITY (FINDING_P_010): safe unwrap — Bundle(identifier:) returns nil on Linux
            } else if let bundle = Bundle(identifier: "fr.read-write.WiredSwift"),
                      let p = bundle.path(forResource: "wired", ofType: "xml") {
                self.loadFile(path: p)
            }
        }
    }

    /**
     Init a new specification object for a given XML
     specification file.

    - Parameters:
        - url: The URL of your XML specification file

    - Returns: An instance of P7Spec
    */
    public convenience init?(withUrl url: URL) {
        self.init()

        if !self.loadFile(at: url) {
            return nil
        }
    }

    /// Init a spec from an in-memory XML payload (typically a peer's
    /// specification received via `p7.compatibility_check.specification`).
    public convenience init?(withData data: Data) {
        self.init()

        if !self.loadXMLData(data) {
            return nil
        }
    }

    /// Init a spec from an in-memory XML string.
    public convenience init?(withString xml: String) {
        guard let data = xml.data(using: .utf8) else { return nil }
        self.init(withData: data)
    }

    // MARK: - Specifications received from peers

    private static let peerSpecsLock = NSLock()
    /// The last specifications parsed for peers, most recent last.
    private static var peerSpecs: [(xml: String, spec: P7Spec)] = []
    static let peerSpecsLimit = 8

    /// The parsed form of a specification a peer sent, shared between the connections that
    /// send the same text. A peer of another version sends its whole specification at each
    /// connection, transfers included: parsing it once keeps a server full of such clients
    /// from holding one copy (over a megabyte) per connection. The object is read-only.
    private static func sameText(_ a: String, _ b: String) -> Bool {
        a.utf8.count == b.utf8.count && a.utf8.elementsEqual(b.utf8)
    }

    public static func peerSpec(parsing xml: String) -> P7Spec? {
        peerSpecsLock.lock()
        if let index = peerSpecs.firstIndex(where: { sameText($0.xml, xml) }) {
            let entry = peerSpecs.remove(at: index)
            peerSpecs.append(entry)
            peerSpecsLock.unlock()
            return entry.spec
        }
        peerSpecsLock.unlock()

        // Text that is not XML leaves an object holding the built-in messages only: treated as
        // unreadable, so that the caller falls back on the negotiated version.
        guard let parsed = P7Spec(withString: xml), parsed.wellFormed else { return nil }

        peerSpecsLock.lock()
        defer { peerSpecsLock.unlock() }
        if let known = peerSpecs.first(where: { sameText($0.xml, xml) }) { return known.spec }
        peerSpecs.append((xml, parsed))
        if peerSpecs.count > peerSpecsLimit { peerSpecs.removeFirst(peerSpecs.count - peerSpecsLimit) }
        return parsed
    }

    /**
    Check whether the given specification name and version
     are compatible with the current protocol.

    - Parameters:
        - name: The name of your spec (here, Wired)
        - version: The version of the given spec

    - Returns: A boolean set to `true` if compatible
    */
    public func isCompatibleWithProtocol(withName name: String, version: String) -> Bool {
        // Verify protocol name matches
        guard let localName = self.protocolName, localName == name else {
            Logger.error("Protocol name mismatch: local=\(self.protocolName ?? "nil") remote=\(name)")
            return false
        }

        // Same-major compatibility — minor differences are tolerated and
        // resolved via the receiver-side tolerance and capability diff.
        guard let localVersion = self.protocolVersion.flatMap(ProtocolVersion.init),
              let remoteVersion = ProtocolVersion(version) else {
            Logger.error("Cannot parse version: local=\(self.protocolVersion ?? "nil") remote=\(version)")
            return false
        }

        if !localVersion.isCompatible(with: remoteVersion) {
            Logger.error("Incompatible major version: local=\(localVersion.major) remote=\(remoteVersion.major)")
            return false
        }

        return true
    }

    /// The locally-shipped Wired protocol version, parsed.
    public var parsedProtocolVersion: ProtocolVersion? {
        protocolVersion.flatMap(ProtocolVersion.init)
    }

    /// The locally-shipped P7 framing version, parsed.
    public var parsedBuiltinProtocolVersion: ProtocolVersion? {
        builtinProtocolVersion.flatMap(ProtocolVersion.init)
    }

    /**
     Returns an error for a given P7 Message

    - Parameters:
        - message: The error message

    - Returns: An instance of SpecError
    */
    public func error(forMessage message: P7Message) -> SpecError? {
        if let errorID = message.enumeration(forField: "wired.error") {
            return errorsByID[Int(errorID)]
        }
        return nil
    }

    /// Returns the `SpecError` whose spec name matches `withName`.
    ///
    /// - Parameter withName: The fully-qualified error name (e.g. `"wired.error.internal_error"`).
    /// - Returns: The matching `SpecError`, or `nil` if not found.
    public func error(withName: String) -> SpecError? {
        return errorsByName[withName]
    }

    /// `XMLParserDelegate` callback fired when the parser encounters an opening element.
    ///
    /// Dispatches to the appropriate loader (`loadField`, `loadMessage`, `loadParam`,
    /// `loadError`) based on the element name.
    public func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        if elementName == "p7:protocol" {
            if let name = attributeDict["name"] {
                self.protocolName = name
            }
            if let version = attributeDict["version"] {
                self.protocolVersion = version
            }
        } else if elementName == "p7:field" {
            self.loadField(attributeDict)
        } else if elementName == "p7:message" {
            self.loadMessage(attributeDict)
        } else if elementName == "p7:collection" {
            if attributeDict["name"] == "wired.account.privileges" {
                accountPrivileges = []
                accountPrivilegesLock = true
            }
        } else if elementName == "p7:member" {
            // SECURITY (FINDING_P_015): guard against missing "field" attribute
            if accountPrivilegesLock, let fieldName = attributeDict["field"] {
                accountPrivileges?.append(fieldName)
            }
        } else if elementName == "p7:parameter" {
            self.loadParam(attributeDict)
        } else if elementName == "p7:enum" {
            if let name = attributeDict["name"] {
                if name.starts(with: "wired.error.") {
                    self.loadError(attributeDict)
                }
            }
        }
    }

    /// `XMLParserDelegate` callback fired when the parser encounters a closing element.
    ///
    /// Used to close collection-scope tracking (e.g. `wired.account.privileges`).
    public func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if elementName == "p7:collection" {
            if accountPrivilegesLock {
                accountPrivilegesLock = false
            }
        }
    }

    private func loadError(_ attributes: [String: String]) {
        guard let name = attributes["name"] else {
            return
        }

        guard let value = attributes["value"], let asInt = Int(value) else {
            return
        }

        let e = SpecError(name: name, spec: self, attributes: attributes)
        e.id = value

        errors.append(e)
        errorsByID[asInt] = e
        errorsByName[name] = e
    }

    private func loadFile(path: String) {
        let url = URL(fileURLWithPath: path)

        self.loadFile(at: url)
    }

    @discardableResult
    private func loadFile(at url: URL) -> Bool {
        do {
            let data = try Data(contentsOf: url)
            return loadXMLData(data)
        } catch let e {
            Logger.error("Cannot load spec at URL: \(e.localizedDescription)")
            return false
        }
    }

    @discardableResult
    private func loadXMLData(_ data: Data) -> Bool {
        self.xml = String(data: data, encoding: .utf8)

        let xmlParser = XMLParser(data: data)
        self.parser = xmlParser
        self.parser.delegate = self
        self.wellFormed = self.parser.parse()

        // SECURITY (FINDING_P_011): nil-coalescing instead of force unwrap
        Logger.debug("Loaded spec \(self.protocolName ?? "unknown") version \(self.protocolVersion ?? "unknown")")

        return self.protocolName != nil
    }

    private func loadField(_ attributes: [String: String]) {
        guard let name = attributes["name"] else {
            return
        }

        guard let strID = attributes["id"], let fieldID = UInt32(strID) else {
            return
        }

        let field = SpecField(name: name, spec: self, attributes: attributes)
        self.fields.append(field)
        self.fieldsByName[name]     = field
        self.fieldsByID[fieldID]    = field
    }

    private func loadMessage(_ attributes: [String: String]) {
        guard let name = attributes["name"] else {
            return
        }

        guard let strID = attributes["id"], let messageID = Int(strID) else {
            return
        }

        let message = SpecMessage(name: name, spec: self, attributes: attributes)
        self.messages.append(message)

        self.messagesByName[name]       = message
        self.messagesByID[messageID]    = message

        self.currentMessage = message
    }

    private func loadParam(_ attributes: [String: String]) {
        guard let fieldName = attributes["field"] else {
            return
        }

        if let cm = self.currentMessage, let field = self.fieldsByName[fieldName] {
            cm.parameters.append(field)
        }
    }

    private func loadTransaction() {

    }
}
