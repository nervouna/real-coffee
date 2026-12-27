import CryptoKit
import Foundation

guard CommandLine.arguments.count == 2,
      let encodedKey = readLine(),
      let keyData = Data(base64Encoded: encodedKey),
      let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
      let encodedSignature = readLine(),
      let signature = Data(base64Encoded: encodedSignature),
      let image = FileManager.default.contents(atPath: CommandLine.arguments[1]),
      key.isValidSignature(signature, for: image)
else {
    exit(1)
}
