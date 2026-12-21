import Accelerate
import AppKit
import ImageIO
import UniformTypeIdentifiers
import zlib

// MARK: - Signal-safe terminal restoration

private nonisolated(unsafe) var savedTermios = termios()
private nonisolated(unsafe) var termiosActive: sig_atomic_t = 0

private func restoreTermios() {
    if termiosActive != 0 {
        termiosActive = 0
        _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &savedTermios)
    }
}

private func handleTerminationSignal(_ sig: Int32) {
    restoreTermios()
    signal(sig, SIG_DFL)
    raise(sig)
}

private func installSignalHandlers() {
    var action = sigaction()
    action.__sigaction_u.__sa_handler = handleTerminationSignal
    sigemptyset(&action.sa_mask)
    action.sa_flags = 0
    sigaction(SIGTERM, &action, nil)
    sigaction(SIGHUP, &action, nil)
    sigaction(SIGINT, &action, nil)
}

// MARK: - Fast POSIX file writing

private func writeAll(fd: Int32, bytes: UnsafeRawPointer, count: Int) -> Bool {
    var offset = 0
    while offset < count {
        let written = Darwin.write(fd, bytes.advanced(by: offset), count - offset)
        if written > 0 {
            offset += written
        } else if written < 0 && errno == EINTR {
            continue
        } else {
            return false
        }
    }
    return true
}

private func writeVector(fd: Int32, iovecs: inout [iovec]) -> Bool {
    var index = 0
    let maxBatch = 1024 // IOV_MAX on macOS
    while index < iovecs.count {
        let count = min(iovecs.count - index, maxBatch)
        let written: Int = iovecs.withUnsafeMutableBufferPointer { buf in
            Darwin.writev(fd, buf.baseAddress!.advanced(by: index), Int32(count))
        }
        if written < 0 {
            if errno == EINTR { continue }
            return false
        }
        if written == 0 {
            return false
        }
        var remaining = written
        while remaining > 0 && index < iovecs.count {
            let curLen = iovecs[index].iov_len
            if remaining >= curLen {
                remaining -= curLen
                index += 1
            } else {
                iovecs[index].iov_base = iovecs[index].iov_base!.advanced(by: remaining)
                iovecs[index].iov_len = curLen - remaining
                remaining = 0
            }
        }
    }
    return true
}

// MARK: - Prepared PNG representation (zero-copy scatter-gather output)

private final class DeflatedChunk: @unchecked Sendable {
    var buffer: UnsafeMutablePointer<UInt8>?
    var length: Int = 0
    var adler: UInt = 1
    var crc: UInt = 0
    var rawLength: Int = 0
    var ok: Bool = false

    deinit {
        buffer?.deallocate()
    }
}

private enum PreparedPNG: @unchecked Sendable {
    case raw(Data)
    case chunked(header: [UInt8], chunks: [DeflatedChunk], trailer: [UInt8])

    func writeToFile(named name: String) -> Int32 {
        let fd = Darwin.open(name, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard fd >= 0 else { return errno }

        let ok: Bool
        switch self {
        case .raw(let data):
            ok = data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return true }
                return writeAll(fd: fd, bytes: base, count: raw.count)
            }
        case .chunked(var header, let chunks, var trailer):
            ok = header.withUnsafeMutableBytes { hBuf in
                trailer.withUnsafeMutableBytes { tBuf in
                    var iovecs: [iovec] = []
                    iovecs.reserveCapacity(chunks.count + 2)
                    if hBuf.count > 0 {
                        iovecs.append(iovec(iov_base: hBuf.baseAddress, iov_len: hBuf.count))
                    }
                    for chunk in chunks where chunk.length > 0 {
                        iovecs.append(iovec(iov_base: chunk.buffer, iov_len: chunk.length))
                    }
                    if tBuf.count > 0 {
                        iovecs.append(iovec(iov_base: tBuf.baseAddress, iov_len: tBuf.count))
                    }
                    return writeVector(fd: fd, iovecs: &iovecs)
                }
            }
        }

        let writeErr = ok ? 0 : errno
        let closeErr = Darwin.close(fd) == 0 ? 0 : errno
        if !ok || closeErr != 0 {
            _ = Darwin.unlink(name)
            return writeErr != 0 ? writeErr : closeErr
        }
        return 0
    }
}

// MARK: - Parallel PNG encoder

@inline(__always)
private func appendBE32(_ out: inout [UInt8], _ value: UInt32) {
    out.append(UInt8(truncatingIfNeeded: value >> 24))
    out.append(UInt8(truncatingIfNeeded: value >> 16))
    out.append(UInt8(truncatingIfNeeded: value >> 8))
    out.append(UInt8(truncatingIfNeeded: value))
}

private func appendPNGChunk(_ out: inout [UInt8], type: (UInt8, UInt8, UInt8, UInt8), payload: [UInt8]) {
    appendBE32(&out, UInt32(payload.count))
    let typeStart = out.count
    out.append(type.0)
    out.append(type.1)
    out.append(type.2)
    out.append(type.3)
    out.append(contentsOf: payload)
    let crc: UInt = out.withUnsafeBytes { raw in
        let ptr = raw.baseAddress!.assumingMemoryBound(to: UInt8.self).advanced(by: typeStart)
        return crc32(0, ptr, uInt(4 + payload.count))
    }
    appendBE32(&out, UInt32(truncatingIfNeeded: crc))
}

private func buildICCPPayload(from iccBytes: UnsafeBufferPointer<UInt8>) -> [UInt8]? {
    guard !iccBytes.isEmpty, let base = iccBytes.baseAddress else { return nil }
    var destLen = compressBound(uLong(iccBytes.count))
    var compressed = [UInt8](repeating: 0, count: Int(destLen))
    let rc = compress2(&compressed, &destLen, base, uLong(iccBytes.count), Z_BEST_SPEED)
    guard rc == Z_OK else { return nil }
    compressed.removeSubrange(Int(destLen)..<compressed.count)

    // Profile name "ICC\0" + compression method 0 (zlib) + compressed profile
    var payload: [UInt8] = [0x49, 0x43, 0x43, 0x00, 0x00]
    payload.reserveCapacity(5 + compressed.count)
    payload.append(contentsOf: compressed)
    return payload
}

private enum PixelLayout {
    case rgb24
    case rgba32Straight
    case rgba32Premultiplied
    case rgbx32Opaque
}

private func isAllOpaqueRGBA32(
    pixels: UnsafePointer<UInt8>,
    width: Int,
    height: Int,
    bytesPerRow: Int
) -> Bool {
    let cpuCount = max(1, ProcessInfo.processInfo.activeProcessorCount)
    let stripes = height >= 64 ? min(cpuCount, height) : 1
    let flags = UnsafeMutablePointer<UInt8>.allocate(capacity: stripes)
    flags.initialize(repeating: 1, count: stripes)
    defer { flags.deallocate() }

    DispatchQueue.concurrentPerform(iterations: stripes) { s in
        let y0 = height * s / stripes
        let y1 = height * (s + 1) / stripes
        for y in y0..<y1 {
            let row = pixels.advanced(by: y * bytesPerRow)
            var x = 0
            #if _endian(little)
            let simdEnd = width - 16
            var acc = SIMD16<UInt32>(repeating: 0xFF00_0000)
            while x <= simdEnd {
                let v = UnsafeRawPointer(row.advanced(by: x * 4)).loadUnaligned(as: SIMD16<UInt32>.self)
                acc &= v
                x += 16
            }
            var merged: UInt32 = 0xFF00_0000
            for lane in 0..<16 { merged &= acc[lane] }
            if (merged & 0xFF00_0000) != 0xFF00_0000 {
                flags[s] = 0
                return
            }
            #endif
            while x < width {
                if row[x * 4 + 3] != 0xFF {
                    flags[s] = 0
                    return
                }
                x += 1
            }
        }
    }

    for s in 0..<stripes where flags[s] == 0 {
        return false
    }
    return true
}

private func encodePNGParallel(
    pixels: UnsafePointer<UInt8>,
    width: Int,
    height: Int,
    bytesPerRow: Int,
    layout: PixelLayout,
    iccProfile: UnsafeBufferPointer<UInt8>?
) -> PreparedPNG? {
    guard width > 0, height > 0 else { return nil }

    // Fast optimization: screenshots are usually 32-bit RGBA with alpha=255 everywhere.
    // Dropping the redundant alpha channel cuts filter/adler32/deflate/disk work by ~25%.
    let effectiveLayout: PixelLayout
    if (layout == .rgba32Premultiplied || layout == .rgba32Straight),
       isAllOpaqueRGBA32(pixels: pixels, width: width, height: height, bytesPerRow: bytesPerRow) {
        effectiveLayout = .rgbx32Opaque
    } else {
        effectiveLayout = layout
    }

    let outBpp: Int
    let colorType: UInt8
    switch effectiveLayout {
    case .rgb24, .rgbx32Opaque:
        outBpp = 3
        colorType = 2 // RGB
    case .rgba32Straight, .rgba32Premultiplied:
        outBpp = 4
        colorType = 6 // RGBA
    }

    let rowBytes = width * outBpp
    let rawRow = 1 + rowBytes
    // Dynamic load balancing across heterogeneous P-cores + E-cores on Apple Silicon.
    let cpuCount = max(1, ProcessInfo.processInfo.activeProcessorCount)
    let chunkCount = height >= 64 ? min(cpuCount * 3, max(1, height / 32)) : 1
    let chunks = (0..<chunkCount).map { _ in DeflatedChunk() }

    DispatchQueue.concurrentPerform(iterations: chunkCount) { c in
        let y0 = height * c / chunkCount
        let y1 = height * (c + 1) / chunkCount
        let rows = y1 - y0
        let inLen = rows * rawRow
        guard inLen <= Int(UInt32.max) else { return }

        let filtered = UnsafeMutablePointer<UInt8>.allocate(capacity: inLen)
        defer { filtered.deallocate() }

        if effectiveLayout == .rgbx32Opaque {
            // Fused RGBA/RGBX -> RGB24 + PNG Sub filter in a single pass (zero scratch buffer).
            for r in 0..<rows {
                let src = pixels.advanced(by: (y0 + r) * bytesPerRow)
                let dst = filtered.advanced(by: r * rawRow)
                dst[0] = 1
                let out = dst.advanced(by: 1)
                var pr: UInt8 = 0
                var pg: UInt8 = 0
                var pb: UInt8 = 0
                var si = 0
                var di = 0
                for _ in 0..<width {
                    let cr = src[si]
                    let cg = src[si + 1]
                    let cb = src[si + 2]
                    out[di] = cr &- pr
                    out[di + 1] = cg &- pg
                    out[di + 2] = cb &- pb
                    pr = cr
                    pg = cg
                    pb = cb
                    si += 4
                    di += 3
                }
            }
        } else {
            let stripRowBytes = rowBytes
            var scratch: UnsafeMutablePointer<UInt8>?
            if effectiveLayout == .rgba32Premultiplied {
                let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: rows * stripRowBytes)
                scratch = buf
                var srcBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: pixels.advanced(by: y0 * bytesPerRow)),
                    height: vImagePixelCount(rows),
                    width: vImagePixelCount(width),
                    rowBytes: bytesPerRow
                )
                var dstBuf = vImage_Buffer(
                    data: buf,
                    height: vImagePixelCount(rows),
                    width: vImagePixelCount(width),
                    rowBytes: stripRowBytes
                )
                vImageUnpremultiplyData_RGBA8888(&srcBuf, &dstBuf, vImage_Flags(kvImageNoFlags))
            }
            defer { scratch?.deallocate() }

            let srcBase: UnsafePointer<UInt8> = scratch.map { UnsafePointer($0) } ?? pixels.advanced(by: y0 * bytesPerRow)
            let srcStride = scratch != nil ? stripRowBytes : bytesPerRow

            // PNG Sub filter (filter type 1) with SIMD16 vectorization.
            for r in 0..<rows {
                let src = srcBase.advanced(by: r * srcStride)
                let dst = filtered.advanced(by: r * rawRow)
                dst[0] = 1
                let dstPayload = dst.advanced(by: 1)
                for i in 0..<outBpp {
                    dstPayload[i] = src[i]
                }
                var x = outBpp
                let simdEnd = rowBytes - 16
                while x <= simdEnd {
                    let cur = UnsafeRawPointer(src.advanced(by: x)).loadUnaligned(as: SIMD16<UInt8>.self)
                    let prev = UnsafeRawPointer(src.advanced(by: x - outBpp)).loadUnaligned(as: SIMD16<UInt8>.self)
                    UnsafeMutableRawPointer(dstPayload.advanced(by: x)).storeBytes(of: cur &- prev, as: SIMD16<UInt8>.self)
                    x += 16
                }
                while x < rowBytes {
                    dstPayload[x] = src[x] &- src[x - outBpp]
                    x += 1
                }
            }
        }

        let adler = adler32(1, filtered, uInt(inLen))

        var strm = z_stream()
        guard deflateInit2_(
            &strm,
            Z_BEST_SPEED,
            Z_DEFLATED,
            -MAX_WBITS,
            9,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        ) == Z_OK else { return }
        defer { deflateEnd(&strm) }

        let bound = Int(deflateBound(&strm, uLong(inLen))) + 16
        let out = UnsafeMutablePointer<UInt8>.allocate(capacity: bound)
        strm.next_in = filtered
        strm.avail_in = uInt(inLen)
        strm.next_out = out
        strm.avail_out = uInt(bound)

        let flush = (c == chunkCount - 1) ? Z_FINISH : Z_SYNC_FLUSH
        let ret = deflate(&strm, flush)
        if strm.avail_in == 0 && ((flush == Z_FINISH && ret == Z_STREAM_END) || (flush == Z_SYNC_FLUSH && ret == Z_OK)) {
            let outLen = Int(strm.total_out)
            chunks[c].buffer = out
            chunks[c].length = outLen
            chunks[c].adler = adler
            chunks[c].crc = crc32(0, out, uInt(outLen))
            chunks[c].rawLength = inLen
            chunks[c].ok = true
        } else {
            out.deallocate()
        }
    }

    var totalDeflate = 0
    var totalAdler: UInt = 1
    // CRC covers "IDAT" + 2-byte zlib header (0x78 0x01) + deflate payload + 4-byte Adler32.
    var idatPrefix: [UInt8] = [0x49, 0x44, 0x41, 0x54, 0x78, 0x01]
    var totalCRC = crc32(0, &idatPrefix, 6)

    for c in 0..<chunkCount {
        guard chunks[c].ok else { return nil }
        totalDeflate += chunks[c].length
        totalAdler = (c == 0)
            ? chunks[c].adler
            : adler32_combine(totalAdler, chunks[c].adler, chunks[c].rawLength)
        totalCRC = crc32_combine(totalCRC, chunks[c].crc, chunks[c].length)
    }

    let idatPayloadLen = 2 + totalDeflate + 4
    guard idatPayloadLen <= Int(Int32.max) else { return nil }

    var adlerBytes: [UInt8] = [
        UInt8(truncatingIfNeeded: totalAdler >> 24),
        UInt8(truncatingIfNeeded: totalAdler >> 16),
        UInt8(truncatingIfNeeded: totalAdler >> 8),
        UInt8(truncatingIfNeeded: totalAdler)
    ]
    totalCRC = crc32(totalCRC, &adlerBytes, 4)

    // Header: PNG signature + IHDR + optional iCCP + IDAT length + "IDAT" + zlib header
    var header: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
    header.reserveCapacity(128)

    var ihdr: [UInt8] = []
    ihdr.reserveCapacity(13)
    appendBE32(&ihdr, UInt32(width))
    appendBE32(&ihdr, UInt32(height))
    ihdr.append(8)          // bit depth
    ihdr.append(colorType)  // RGB or RGBA
    ihdr.append(0)          // compression method
    ihdr.append(0)          // filter method
    ihdr.append(0)          // interlace method
    appendPNGChunk(&header, type: (0x49, 0x48, 0x44, 0x52), payload: ihdr)

    if let icc = iccProfile, let iccpPayload = buildICCPPayload(from: icc) {
        appendPNGChunk(&header, type: (0x69, 0x43, 0x43, 0x50), payload: iccpPayload)
    }

    appendBE32(&header, UInt32(idatPayloadLen))
    header.append(contentsOf: idatPrefix)

    // Trailer: Adler32 + IDAT CRC32 + IEND
    var trailer: [UInt8] = []
    trailer.reserveCapacity(20)
    trailer.append(contentsOf: adlerBytes)
    appendBE32(&trailer, UInt32(truncatingIfNeeded: totalCRC))
    trailer.append(contentsOf: [0, 0, 0, 0, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82])

    return .chunked(header: header, chunks: chunks, trailer: trailer)
}

// MARK: - Zero-copy uncompressed TIFF parser

private struct UncompressedTIFF {
    let width: Int
    let height: Int
    let layout: PixelLayout
    let dataOffset: Int
    let iccRange: Range<Int>?
}

private func parseUncompressedTIFF(_ data: Data) -> UncompressedTIFF? {
    let n = data.count
    guard n >= 16 else { return nil }
    return data.withUnsafeBytes { raw -> UncompressedTIFF? in
        let b = raw.bindMemory(to: UInt8.self)
        let le: Bool
        if b[0] == 0x49 && b[1] == 0x49 { le = true }
        else if b[0] == 0x4D && b[1] == 0x4D { le = false }
        else { return nil }

        @inline(__always) func u16(_ off: Int) -> UInt16 {
            le ? (UInt16(b[off]) | (UInt16(b[off + 1]) << 8))
               : ((UInt16(b[off]) << 8) | UInt16(b[off + 1]))
        }
        @inline(__always) func u32(_ off: Int) -> UInt32 {
            le ? (UInt32(b[off]) | (UInt32(b[off + 1]) << 8) | (UInt32(b[off + 2]) << 16) | (UInt32(b[off + 3]) << 24))
               : ((UInt32(b[off]) << 24) | (UInt32(b[off + 1]) << 16) | (UInt32(b[off + 2]) << 8) | UInt32(b[off + 3]))
        }

        guard u16(2) == 42 else { return nil }
        let ifdOff = Int(u32(4))
        guard ifdOff >= 8 && ifdOff + 2 <= n else { return nil }
        let entryCount = Int(u16(ifdOff))
        guard ifdOff + 2 + entryCount * 12 <= n else { return nil }

        func readInts(type: UInt16, count: Int, valOff: Int) -> [Int]? {
            guard count > 0 else { return nil }
            let elemSize: Int
            switch type {
            case 1, 7: elemSize = 1
            case 3: elemSize = 2
            case 4: elemSize = 4
            default: return nil
            }
            let (totalBytes, ov) = count.multipliedReportingOverflow(by: elemSize)
            guard !ov else { return nil }
            let start = totalBytes <= 4 ? valOff : Int(u32(valOff))
            guard start >= 0 && start + totalBytes <= n else { return nil }
            var out: [Int] = []
            out.reserveCapacity(count)
            for i in 0..<count {
                let p = start + i * elemSize
                switch elemSize {
                case 1: out.append(Int(b[p]))
                case 2: out.append(Int(u16(p)))
                default: out.append(Int(u32(p)))
                }
            }
            return out
        }

        var width = 0
        var height = 0
        var compression = 1
        var photometric = -1
        var fillOrder = 1
        var samplesPerPixel = 0
        var planar = 1
        var orientation = 1
        var bitsPerSample: [Int] = []
        var stripOffsets: [Int] = []
        var stripByteCounts: [Int] = []
        var extraSamples: [Int] = []
        var sampleFormat: [Int] = []
        var iccRange: Range<Int>?

        for i in 0..<entryCount {
            let e = ifdOff + 2 + i * 12
            let tag = u16(e)
            let type = u16(e + 2)
            let count = Int(u32(e + 4))
            let valOff = e + 8
            switch tag {
            case 256: if let v = readInts(type: type, count: 1, valOff: valOff)?.first { width = v }
            case 257: if let v = readInts(type: type, count: 1, valOff: valOff)?.first { height = v }
            case 258: if let v = readInts(type: type, count: count, valOff: valOff) { bitsPerSample = v }
            case 259: if let v = readInts(type: type, count: 1, valOff: valOff)?.first { compression = v }
            case 262: if let v = readInts(type: type, count: 1, valOff: valOff)?.first { photometric = v }
            case 266: if let v = readInts(type: type, count: 1, valOff: valOff)?.first { fillOrder = v }
            case 273: if let v = readInts(type: type, count: count, valOff: valOff) { stripOffsets = v }
            case 274: if let v = readInts(type: type, count: 1, valOff: valOff)?.first { orientation = v }
            case 277: if let v = readInts(type: type, count: 1, valOff: valOff)?.first { samplesPerPixel = v }
            case 279: if let v = readInts(type: type, count: count, valOff: valOff) { stripByteCounts = v }
            case 284: if let v = readInts(type: type, count: 1, valOff: valOff)?.first { planar = v }
            case 322, 323: return nil // Tiled TIFF -> fallback
            case 338: if let v = readInts(type: type, count: count, valOff: valOff) { extraSamples = v }
            case 339: if let v = readInts(type: type, count: count, valOff: valOff) { sampleFormat = v }
            case 34675:
                if count > 4 {
                    let off = Int(u32(valOff))
                    if off >= 0 && off + count <= n { iccRange = off..<(off + count) }
                }
            default: break
            }
        }

        guard width > 0, height > 0,
              compression == 1,
              photometric == 2,
              fillOrder == 1,
              planar == 1,
              orientation == 1,
              (samplesPerPixel == 3 || samplesPerPixel == 4),
              bitsPerSample.count == samplesPerPixel,
              bitsPerSample.allSatisfy({ $0 == 8 }),
              (sampleFormat.isEmpty || sampleFormat.allSatisfy({ $0 == 1 })),
              !stripOffsets.isEmpty,
              stripOffsets.count == stripByteCounts.count else {
            return nil
        }

        let layout: PixelLayout
        if samplesPerPixel == 3 {
            layout = .rgb24
        } else {
            guard extraSamples.count == 1 else { return nil }
            switch extraSamples[0] {
            case 1: layout = .rgba32Premultiplied
            case 2: layout = .rgba32Straight
            default: return nil
            }
        }

        let (pixelCount, ov1) = width.multipliedReportingOverflow(by: height)
        let (expectedBytes, ov2) = pixelCount.multipliedReportingOverflow(by: samplesPerPixel)
        guard !ov1 && !ov2 else { return nil }

        let baseOffset = stripOffsets[0]
        var cursor = baseOffset
        for i in 0..<stripOffsets.count {
            guard stripOffsets[i] == cursor, stripByteCounts[i] >= 0 else { return nil }
            cursor += stripByteCounts[i]
        }
        guard baseOffset >= 0, cursor <= n, (cursor - baseOffset) >= expectedBytes else {
            return nil
        }

        return UncompressedTIFF(
            width: width,
            height: height,
            layout: layout,
            dataOffset: baseOffset,
            iccRange: iccRange
        )
    }
}

// MARK: - Image decoding & conversion

private func convertImageToPNG(_ data: Data, isTIFF: Bool) -> PreparedPNG? {
    // Fast path: zero-copy uncompressed TIFF (typical macOS pasteboard format).
    if isTIFF, let tiff = parseUncompressedTIFF(data) {
        let bpp = tiff.layout == .rgb24 ? 3 : 4
        let encoded: PreparedPNG? = data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let icc: UnsafeBufferPointer<UInt8>? = tiff.iccRange.map { r in
                UnsafeBufferPointer(start: base.advanced(by: r.lowerBound), count: r.count)
            }
            return encodePNGParallel(
                pixels: base.advanced(by: tiff.dataOffset),
                width: tiff.width,
                height: tiff.height,
                bytesPerRow: tiff.width * bpp,
                layout: tiff.layout,
                iccProfile: icc
            )
        }
        if let encoded { return encoded }
    }

    // General path: ImageIO decode (JPEG, HEIC, WebP, GIF, compressed TIFF, etc.) -> parallel PNG.
    guard let src = CGImageSourceCreateWithData(data as CFData, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
        return nil
    }

    let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
    let orientation = (props?[kCGImagePropertyOrientation] as? UInt32) ?? 1

    let iccData = img.colorSpace?.copyICCData() as Data?
    func encodeWithICC(_ body: (UnsafeBufferPointer<UInt8>?) -> PreparedPNG?) -> PreparedPNG? {
        if let iccData {
            return iccData.withUnsafeBytes { raw in
                body(raw.bindMemory(to: UInt8.self))
            }
        }
        return body(nil)
    }

    let byteOrder = img.bitmapInfo.intersection(.byteOrderMask)
    let isDefaultOrder = (byteOrder == [] || byteOrder == .byteOrder32Big)
    if orientation == 1 && img.bitsPerComponent == 8 && isDefaultOrder,
       let rawCF = img.dataProvider?.data {
        let layout: PixelLayout?
        switch (img.bitsPerPixel, img.alphaInfo) {
        case (24, .none): layout = .rgb24
        case (32, .last): layout = .rgba32Straight
        case (32, .premultipliedLast): layout = .rgba32Premultiplied
        case (32, .noneSkipLast): layout = .rgbx32Opaque
        default: layout = nil
        }
        if let layout, let ptr = CFDataGetBytePtr(rawCF) {
            let needed = img.bytesPerRow * max(0, img.height - 1) + img.width * (img.bitsPerPixel / 8)
            if CFDataGetLength(rawCF) >= needed {
                if let encoded = encodeWithICC({ icc in
                    encodePNGParallel(
                        pixels: ptr,
                        width: img.width,
                        height: img.height,
                        bytesPerRow: img.bytesPerRow,
                        layout: layout,
                        iccProfile: icc
                    )
                }) {
                    return encoded
                }
            }
        }
    }

    // Normalize orientation / exotic pixel formats via CGContext, then parallel PNG encode.
    let swapped = (orientation >= 5 && orientation <= 8)
    let outW = swapped ? img.height : img.width
    let outH = swapped ? img.width : img.height
    let stride = outW * 4
    let rgba = UnsafeMutablePointer<UInt8>.allocate(capacity: stride * outH)
    defer { rgba.deallocate() }

    let targetCS = (img.colorSpace?.model == .rgb ? img.colorSpace : nil)
        ?? CGColorSpace(name: CGColorSpace.sRGB)
        ?? CGColorSpaceCreateDeviceRGB()

    guard let ctx = CGContext(
        data: rgba,
        width: outW,
        height: outH,
        bitsPerComponent: 8,
        bytesPerRow: stride,
        space: targetCS,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    ) else {
        return fallbackImageIOPNG(img)
    }

    applyOrientationTransform(ctx, orientation: orientation, width: CGFloat(outW), height: CGFloat(outH))
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))

    let targetICC = targetCS.copyICCData() as Data?
    let encoded: PreparedPNG?
    if let targetICC {
        encoded = targetICC.withUnsafeBytes { raw in
            encodePNGParallel(
                pixels: rgba,
                width: outW,
                height: outH,
                bytesPerRow: stride,
                layout: .rgba32Premultiplied,
                iccProfile: raw.bindMemory(to: UInt8.self)
            )
        }
    } else {
        encoded = encodePNGParallel(
            pixels: rgba,
            width: outW,
            height: outH,
            bytesPerRow: stride,
            layout: .rgba32Premultiplied,
            iccProfile: nil
        )
    }
    return encoded ?? fallbackImageIOPNG(img)
}

private func applyOrientationTransform(_ ctx: CGContext, orientation: UInt32, width: CGFloat, height: CGFloat) {
    switch orientation {
    case 2: // flip horizontal
        ctx.translateBy(x: width, y: 0)
        ctx.scaleBy(x: -1, y: 1)
    case 3: // rotate 180
        ctx.translateBy(x: width, y: height)
        ctx.rotate(by: .pi)
    case 4: // flip vertical
        ctx.translateBy(x: 0, y: height)
        ctx.scaleBy(x: 1, y: -1)
    case 5: // transpose
        ctx.translateBy(x: width, y: height)
        ctx.rotate(by: -.pi / 2)
        ctx.scaleBy(x: 1, y: -1)
    case 6: // rotate 90 CW
        ctx.translateBy(x: 0, y: height)
        ctx.rotate(by: -.pi / 2)
    case 7: // transverse
        ctx.rotate(by: .pi / 2)
        ctx.scaleBy(x: 1, y: -1)
    case 8: // rotate 90 CCW
        ctx.translateBy(x: width, y: 0)
        ctx.rotate(by: .pi / 2)
    default:
        break
    }
}

private func fallbackImageIOPNG(_ img: CGImage) -> PreparedPNG? {
    let out = NSMutableData()
    guard let dst = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
        return nil
    }
    CGImageDestinationAddImage(dst, img, nil)
    guard CGImageDestinationFinalize(dst) else { return nil }
    return .raw(out as Data)
}

// MARK: - Clipboard reading & speculative prefetch cache

private func extractImage(from clipboard: NSPasteboard) -> PreparedPNG? {
    for item in clipboard.pasteboardItems ?? [] {
        let types = item.types

        // 1. Prefer PNG directly: zero decoding, zero re-encoding.
        if types.contains(.png), let data = item.data(forType: .png), !data.isEmpty {
            return .raw(data)
        }

        // 2. Prefer TIFF next: hits the zero-copy uncompressed TIFF fast path.
        if types.contains(.tiff), let data = item.data(forType: .tiff),
           let png = convertImageToPNG(data, isTIFF: true) {
            return png
        }

        // 3. Any other image type conforming to public.image (JPEG, HEIC, WebP, GIF, ...).
        for type in types where type != .png && type != .tiff {
            guard UTType(type.rawValue)?.conforms(to: .image) == true,
                  let data = item.data(forType: type),
                  let png = convertImageToPNG(data, isTIFF: false) else {
                continue
            }
            return png
        }
    }
    return nil
}

private final class ClipboardCache: @unchecked Sendable {
    private let queue = DispatchQueue(label: "pih.clipboard", qos: .userInitiated)
    private var cachedChangeCount: Int = -1
    private var cachedImage: PreparedPNG?

    func warmUp() {
        queue.async { [self] in
            _ = prepareCurrentIfNeeded()
        }
    }

    func currentImage() -> PreparedPNG? {
        queue.sync { [self] in
            prepareCurrentIfNeeded()
        }
    }

    private func prepareCurrentIfNeeded() -> PreparedPNG? {
        autoreleasepool {
            let pb = NSPasteboard.general
            let count = pb.changeCount
            if count == cachedChangeCount {
                return cachedImage
            }
            let prepared = extractImage(from: pb)
            cachedChangeCount = count
            cachedImage = prepared
            return prepared
        }
    }
}

// MARK: - CLI

private func writeString(_ fd: Int32, _ s: String) {
    var copy = s
    copy.withUTF8 { buf in
        guard let base = buf.baseAddress else { return }
        _ = writeAll(fd: fd, bytes: base, count: buf.count)
    }
}

private func pasteImage(using cache: ClipboardCache) -> Bool {
    guard let png = cache.currentImage() else {
        writeString(STDERR_FILENO, "pih: no image in clipboard\n")
        return false
    }
    let name = "paste-\(UUID().uuidString.lowercased()).png"
    let err = png.writeToFile(named: name)
    if err != 0 {
        let msg = String(cString: strerror(err))
        writeString(STDERR_FILENO, "pih: \(msg)\n")
        return false
    }
    writeString(STDOUT_FILENO, "\(name)\n")
    return true
}

private func printUsage() {
    let usage = """
    Usage: pih [-1 | --once] [-h | --help]

    Put image here: save clipboard images to the current working directory as PNG files.
      -1, --once   Save the current clipboard image once and exit
      -h, --help   Show this help message
    """
    writeString(STDOUT_FILENO, usage + "\n")
}

private func run() -> Int32 {
    let args = Array(CommandLine.arguments.dropFirst())
    if args.count == 1 && (args[0] == "-h" || args[0] == "--help") {
        printUsage()
        return 0
    }
    if args.count == 1 && (args[0] == "-1" || args[0] == "--once") {
        let cache = ClipboardCache()
        return pasteImage(using: cache) ? 0 : 1
    }
    if !args.isEmpty {
        writeString(STDERR_FILENO, "pih: unknown option '\(args[0])' (try --help)\n")
        return 2
    }

    var original = termios()
    guard tcgetattr(STDIN_FILENO, &original) == 0 else {
        writeString(STDERR_FILENO, "pih: stdin must be a terminal (or use --once)\n")
        return 1
    }
    savedTermios = original
    installSignalHandlers()

    var input = original
    // Read Ctrl-V and Ctrl-C as raw bytes while preserving normal newline output.
    cfmakeraw(&input)
    input.c_oflag = original.c_oflag
    guard tcsetattr(STDIN_FILENO, TCSANOW, &input) == 0 else {
        perror("pih: tcsetattr")
        return 1
    }
    termiosActive = 1

    writeString(STDERR_FILENO, "Ctrl-V: save clipboard image  Ctrl-C: exit\n")

    // Pre-warm NSPasteboard XPC connection and speculatively prepare current image while waiting for input.
    let cache = ClipboardCache()
    cache.warmUp()

    var key: UInt8 = 0
    while true {
        switch Darwin.read(STDIN_FILENO, &key, 1) {
        case 1:
            if key == 0x03 {
                restoreTermios()
                return 130
            }
            if key == 0x04 {
                restoreTermios()
                return 0
            }
            if key == 0x16 {
                _ = pasteImage(using: cache)
            }
        case 0:
            restoreTermios()
            return 0
        case -1 where errno == EINTR:
            continue
        default:
            let err = errno
            restoreTermios()
            errno = err
            perror("pih: read")
            return 1
        }
    }
}

_exit(run())
