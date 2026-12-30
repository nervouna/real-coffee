import Foundation

public enum EnvironmentImportPolicy {
    public static let maximumUTF8Bytes = 7_439

    public static func source(from bytes: Data) -> String? {
        guard !bytes.isEmpty, bytes.count <= maximumUTF8Bytes,
              !bytes.contains(where: isBinaryControl)
        else { return nil }
        let text = String(decoding: bytes, as: UTF8.self)
        guard text.utf8.elementsEqual(bytes) else { return nil }
        return text
    }

    private static func isBinaryControl(_ byte: UInt8) -> Bool {
        switch byte {
        case 9, 10, 13: false
        default: byte < 32 || byte == 127
        }
    }
}
