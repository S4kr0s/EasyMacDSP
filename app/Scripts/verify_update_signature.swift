// Checks a Sparkle update archive against SUPublicEDKey (Ed25519).
import CryptoKit; import Foundation
func fail(_ msg: String, _ code: Int32 = 1) -> Never { FileHandle.standardError.write(Data((msg + "\n").utf8)); exit(code) }
let args = CommandLine.arguments
guard args.count == 4 else { fail("usage: verify_update_signature.swift <public key b64> <archive> <signature b64>", 2) }
guard let keyData = Data(base64Encoded: args[1]), let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData) else { fail("not an Ed25519 public key") }
guard let sig = Data(base64Encoded: args[3]), let archive = FileManager.default.contents(atPath: args[2]) else { fail("cannot read the signature or the archive") }
if key.isValidSignature(sig, for: archive) { print("OK: \(args[2]) is signed for the app's SUPublicEDKey") } else { fail("FAIL: \(args[2]) is not signed for the app's SUPublicEDKey") }
