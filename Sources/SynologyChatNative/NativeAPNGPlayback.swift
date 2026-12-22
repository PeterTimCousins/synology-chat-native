import Foundation
import ImageIO
import zlib

enum NativeAPNGPlayback {
    private enum Chunk: UInt32 {
        case animationControl = 0x6163544C // acTL
        case frameControl = 0x6663544C     // fcTL
        case frameData = 0x66644154        // fdAT
        case imageData = 0x49444154        // IDAT
        case end = 0x49454E44              // IEND
    }

    /// ImageIO can skip the first animation frame when the PNG has a separate
    /// default image. Make the default image an explicit, immediately cleared
    /// frame for ImageIO, then omit it from playback. ImageIO still composes the
    /// actual frames, including blending, subrectangles and disposal.
    static func frameSource(_ data: Data, original: CGImageSource, count: Int) -> (source: CGImageSource, start: Int)? {
        guard let (control, firstImage) = separatePoster(in: data) else { return (original, 0) }
        guard word(in: data, at: control + 8) == UInt32(count) else { return nil }

        // Edit a private copy, keeping the original bytes for downloads and cache identity.
        var copy = Data(data)
        var sequence: UInt32 = 0
        var frames = 0
        let valid = copy.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) -> Bool in
            guard replaceWord(in: bytes, at: control, length: 8, value: UInt32(count + 1)) else { return false }
            var index = firstImage
            while index <= bytes.count - 12 {
                let length = Int(bytes.loadUnaligned(fromByteOffset: index, as: UInt32.self).bigEndian)
                guard !Task.isCancelled, length <= bytes.count - index - 12 else { return false }
                let type = Chunk(rawValue: bytes.loadUnaligned(fromByteOffset: index + 4, as: UInt32.self).bigEndian)
                if type == .frameControl || type == .frameData {
                    guard length >= 4, bytes.loadUnaligned(fromByteOffset: index + 8, as: UInt32.self).bigEndian == sequence else { return false }
                    if type == .frameControl {
                        guard length == 26 else { return false }
                        frames += 1
                    }
                    sequence += 1
                    guard replaceWord(in: bytes, at: index, length: length, value: sequence) else { return false }
                }
                index += length + 12
                if type == .end { return frames == count }
            }
            return false
        }
        guard valid else { return nil }

        // fcTL sequence 0: full IHDR canvas, zero offsets, 1/100 s,
        // clear to transparent after drawing and use source blending.
        var frameControl: [UInt8] = [0, 0, 0, 26, 102, 99, 84, 76, 0, 0, 0, 0]
        frameControl += data.dropFirst(16).prefix(8)
        frameControl += [0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 100, 1, 0]
        var crc = frameControl.withUnsafeBufferPointer {
            UInt32(crc32(0, $0.baseAddress! + 4, UInt32($0.count - 4))).bigEndian
        }
        withUnsafeBytes(of: &crc) { frameControl.append(contentsOf: $0) }
        copy.insert(contentsOf: frameControl, at: firstImage)
        guard let source = CGImageSourceCreateWithData(copy as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) == count + 1 else { return nil }
        return (source, 1)
    }

    /// A bounded still needs only the first animated frame. End the stream
    /// before the next frame so ImageIO can downsample it without decoding
    /// later frames or retaining a rewritten copy of the whole animation.
    static func firstFrameSource(_ data: Data, original: CGImageSource) -> CGImageSource? {
        guard CGImageSourceGetType(original) as String? == "public.png",
              let (control, firstImage) = separatePoster(in: data),
              word(in: data, at: control + 8) > 1 else { return original }
        var offset = firstImage
        var foundFirst = false
        while offset <= data.count - 12 {
            let length = Int(word(in: data, at: offset))
            guard !Task.isCancelled, length <= data.count - offset - 12 else { return nil }
            if word(in: data, at: offset + 4) == Chunk.frameControl.rawValue {
                guard length == 26 else { return nil }
                if foundFirst {
                    var first = Data(data.prefix(offset))
                    let updated = first.withUnsafeMutableBytes {
                        replaceWord(in: $0, at: control, length: 8, value: 1)
                    }
                    guard updated else { return nil }
                    // Empty IEND chunk with its fixed CRC.
                    first.append(contentsOf: [0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130])
                    return CGImageSourceCreateWithData(first as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
                }
                foundFirst = true
            }
            offset += length + 12
        }
        return nil
    }

    private static func separatePoster(in data: Data) -> (control: Int, firstImage: Int)? {
        let headerEnd = 33 // signature and IHDR
        var offset = headerEnd
        var control: Int?
        while offset <= data.count - 12 {
            let length = Int(word(in: data, at: offset))
            guard !Task.isCancelled, length <= data.count - offset - 12 else { return nil }
            switch Chunk(rawValue: word(in: data, at: offset + 4)) {
            case .animationControl:
                guard length == 8, control == nil else { return nil }
                control = offset
            case .frameControl: return nil // fcTL before IDAT: ordinary animation
            case .imageData:
                guard let control else { return nil }
                return (control, offset) // IDAT before fcTL: separate default image
            default: break
            }
            offset += length + 12
        }
        return nil
    }

    private static func replaceWord(in bytes: UnsafeMutableRawBufferPointer, at offset: Int, length: Int, value: UInt32) -> Bool {
        let chunk = bytes.baseAddress!.advanced(by: offset + 4).assumingMemoryBound(to: UInt8.self)
        let size = UInt32(length + 4)
        let crcOffset = offset + length + 8
        let oldCRC = crc32(0, chunk, size)
        guard bytes.loadUnaligned(fromByteOffset: crcOffset, as: UInt32.self).bigEndian == UInt32(oldCRC) else { return false }
        bytes.storeBytes(of: value.bigEndian, toByteOffset: offset + 8, as: UInt32.self)
        bytes.storeBytes(of: UInt32(crc32(0, chunk, size)).bigEndian, toByteOffset: crcOffset, as: UInt32.self)
        return true
    }

    private static func word(in data: Data, at offset: Int) -> UInt32 {
        data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).bigEndian }
    }
}
