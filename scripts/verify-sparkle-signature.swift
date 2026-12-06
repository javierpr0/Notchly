import CryptoKit
import Foundation

let args = CommandLine.arguments
guard args.count == 4,
      let publicBytes = Data(base64Encoded: args[2]), publicBytes.count == 32,
      let signature = Data(base64Encoded: args[3]), signature.count == 64,
      let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicBytes),
      let file = try? Data(contentsOf: URL(fileURLWithPath: args[1])),
      key.isValidSignature(signature, for: file) else {
    FileHandle.standardError.write(Data("Sparkle signature does not match the embedded public key\n".utf8))
    exit(1)
}
print("Sparkle EdDSA signature verified against the app public key")
