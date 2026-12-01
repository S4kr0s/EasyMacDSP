// Checks a Sparkle update archive the way the app will: EdDSA (Ed25519) over the file's bytes, against the
// public key embedded in the app (SUPublicEDKey).
// Usage: swift Scripts/verify_update_signature.swift <SUPublicEDKey base64> <archive> <sparkle:edSignature base64>
import CryptoKit
import Foundation

let args = CommandLine.arguments
guard args.count == 4 else {
    FileHandle.standardError.write(Data("usage: verify_update_signature.swift <public key b64> <archive> <signature b64>\n".utf8)); exit(2)
}
guard let keyData = Data(base64Encoded: args[1]), let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData) else {
    FileHandle.standardError.write(Data("not an Ed25519 public key\n".utf8)); exit(1)
}
guard let signature = Data(base64Encoded: args[3]), let archive = FileManager.default.contents(atPath: args[2]) else {
    FileHandle.standardError.write(Data("cannot read the signature or the archive\n".utf8)); exit(1)
}
if key.isValidSignature(signature, for: archive) {
    print("OK: \(args[2]) is signed for the app's SUPublicEDKey")
} else {
    FileHandle.standardError.write(Data("FAIL: \(args[2]) is not signed for the app's SUPublicEDKey\n".utf8)); exit(1)
}
