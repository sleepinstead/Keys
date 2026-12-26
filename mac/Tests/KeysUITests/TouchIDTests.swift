import CryptoKit
import XCTest
@testable import KeysUI

/// The sealing around the vault key, with an ordinary key standing in for the Secure Enclave's.
final class TouchIDTests: XCTestCase {
    func testOnlyTheOwnerOpensIt() throws {
        let key = Data((0 ..< 32).map { _ in UInt8.random(in: 0 ... 255) })
        let owner = P256.KeyAgreement.PrivateKey(), other = P256.KeyAgreement.PrivateKey()
        let sealed = try TouchID.seal(key, to: owner.publicKey)
        XCTAssertNil(sealed.box.range(of: key))
        XCTAssertEqual(try TouchID.open(sealed.box, sealed.sender) { try owner.sharedSecretFromKeyAgreement(with: $0) }, key)
        XCTAssertThrowsError(try TouchID.open(sealed.box, sealed.sender) { try other.sharedSecretFromKeyAgreement(with: $0) })
        var bent = sealed.box
        bent[bent.count - 1] ^= 1
        XCTAssertThrowsError(try TouchID.open(bent, sealed.sender) { try owner.sharedSecretFromKeyAgreement(with: $0) })
    }
}
