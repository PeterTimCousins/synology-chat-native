import Foundation

enum NativePlainText {
    private static let utf8Mark: [UInt8] = [0xef, 0xbb, 0xbf]

    // AppKit’s plain-text paste can consume a leading U+FEFF from source copied as UTF-8.
    static func decodeMarkedUTF8(_ bytes: Data?) -> String? {
        guard let bytes, bytes.starts(with: utf8Mark) else { return nil }
        return decodeUTF8(bytes)
    }

    /// A snippet's UTF-8 payload is its source, including an initial U+FEFF.
    static func decodeUTF8(_ bytes: Data) -> String? {
        let text = String(decoding: bytes, as: UTF8.self)
        // Swift preserves U+FEFF here. Reject any repair made to malformed input.
        guard text.utf8.elementsEqual(bytes), !bytes.contains(0) else { return nil }
        return text
    }

    static func decodeFile(_ bytes: Data, preserveUTF8Mark: Bool = false) -> String? {
        let encoding: String.Encoding
        if bytes.starts(with: [0xff, 0xfe]) {
            encoding = .utf16LittleEndian
        } else if bytes.starts(with: [0xfe, 0xff]) {
            encoding = .utf16BigEndian
        } else {
            if !preserveUTF8Mark, bytes.starts(with: utf8Mark) {
                return decodeUTF8(bytes.dropFirst(3))
            }
            return decodeUTF8(bytes)
        }
        // Foundation can return the valid prefix when the last code unit is incomplete.
        guard bytes.count.isMultiple(of: 2),
              let text = String(data: bytes.dropFirst(2), encoding: encoding),
              !text.utf8.contains(0) else { return nil }
        return text
    }
}
