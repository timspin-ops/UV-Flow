import Foundation
import simd

/// Memory-safe tiled PNG UV Guide Exporter (2048 / 4096 / 8192) engineered for 2 GB RAM iPads.
/// Rasterizes in 256-pixel horizontal bands (~8 MB peak buffer at 8192px wide) so Procreate guides never OOM.
public enum PNGGuideExporter {

    private struct UVLineSegment {
        let x0: Float, y0: Float
        let x1: Float, y1: Float
        let r: UInt8, g: UInt8, b: UInt8, a: UInt8
        let minY: Int, maxY: Int
    }

    private struct IslandLabelMarker {
        let text: String
        let cx: Int
        let cy: Int
    }

    public static func exportPNGData(mesh: MeshData, config: PNGExportConfig) -> Data {
        let size = config.resolution.rawValue
        let bandHeight = 256
        let fSize = Float(size - 1)

        // Precompute UV segments & island bounding centers
        var segments: [UVLineSegment] = []
        segments.reserveCapacity(mesh.triangleCount * 3)

        var islandUVAccum: [Int32: (sum: SIMD2<Float>, count: Int)] = [:]
        let wireRGB: (UInt8, UInt8, UInt8) = config.background == .white ? (30, 34, 42) : (235, 240, 248)

        for ti in 0..<mesh.triangleCount {
            let u0 = mesh.cornerUVs[ti * 3 + 0]
            let u1 = mesh.cornerUVs[ti * 3 + 1]
            let u2 = mesh.cornerUVs[ti * 3 + 2]

            let iID = ti < mesh.islandIDs.count ? mesh.islandIDs[ti] : 0
            let prev = islandUVAccum[iID] ?? (.zero, 0)
            islandUVAccum[iID] = (prev.sum + u0 + u1 + u2, prev.count + 3)

            if config.includeWireframe {
                let pairs = [(u0, u1), (u1, u2), (u2, u0)]
                for (a, b) in pairs {
                    let x0 = a.x * fSize, y0 = (1.0 - a.y) * fSize
                    let x1 = b.x * fSize, y1 = (1.0 - b.y) * fSize
                    let pad = max(2, config.marginPixels > 0 ? 1 : 1)
                    segments.append(
                        UVLineSegment(
                            x0: x0, y0: y0, x1: x1, y1: y1,
                            r: wireRGB.0, g: wireRGB.1, b: wireRGB.2, a: 255,
                            minY: max(0, Int(floor(min(y0, y1))) - pad),
                            maxY: min(size - 1, Int(ceil(max(y0, y1))) + pad)
                        )
                    )
                }
            }
        }

        var labels: [IslandLabelMarker] = []
        if config.includeIslandLabels {
            for (id, acc) in islandUVAccum where acc.count > 0 {
                let center = acc.sum / Float(acc.count)
                let prio = mesh.islandPriorities[id]
                let tag: String
                if let p = prio, p.scale != .x1 {
                    tag = "I\(id + 1)-\(p.category.rawValue.uppercased())-\(p.scale.label)"
                } else {
                    tag = "I\(id + 1)"
                }
                labels.append(
                    IslandLabelMarker(
                        text: tag,
                        cx: Int(center.x * fSize),
                        cy: Int((1.0 - center.y) * fSize)
                    )
                )
            }
        }

        let bgRGBA: (UInt8, UInt8, UInt8, UInt8)
        switch config.background {
        case .transparent: bgRGBA = (0, 0, 0, 0)
        case .white:       bgRGBA = (255, 255, 255, 255)
        case .black:       bgRGBA = (16, 18, 22, 255)
        }

        // Band RGBA buffer reused across all bands (max ~8 MB at 8192x256)
        var bandRGBA = [UInt8](repeating: 0, count: size * bandHeight * 4)
        var rawScanlines = Data()
        // Stored uncompressed zlib blocks inside PNG IDAT stream keep peak memory tiny and zero external deps.
        var zlibStream = Data([0x78, 0x01]) // zlib CMF/FLG (no compression / fast)
        var adlerA: UInt32 = 1
        var adlerB: UInt32 = 0

        let lineThickness = size >= 4096 ? 2 : 1
        let labelScale = max(2, size / 1024)

        var yStart = 0
        while yStart < size {
            let rows = min(bandHeight, size - yStart)
            let yEnd = yStart + rows - 1

            // Fill band background
            for p in 0..<(size * rows) {
                let i = p * 4
                bandRGBA[i] = bgRGBA.0
                bandRGBA[i + 1] = bgRGBA.1
                bandRGBA[i + 2] = bgRGBA.2
                bandRGBA[i + 3] = bgRGBA.3
            }

            // Optional margin padding frame guide around UV border
            if config.marginPixels > 0 {
                let m = config.marginPixels
                let mRGB: (UInt8, UInt8, UInt8, UInt8) = (90, 165, 255, 160)
                for y in yStart...yEnd {
                    let ly = y - yStart
                    if y == m || y == size - 1 - m {
                        for x in m..<(size - m) {
                            setPixel(&bandRGBA, stride: size, x: x, y: ly, rgba: mRGB)
                        }
                    } else if y > m && y < size - 1 - m {
                        setPixel(&bandRGBA, stride: size, x: m, y: ly, rgba: mRGB)
                        setPixel(&bandRGBA, stride: size, x: size - 1 - m, y: ly, rgba: mRGB)
                    }
                }
            }

            // Draw segments intersecting this band
            for seg in segments where seg.maxY >= yStart && seg.minY <= yEnd {
                drawLineInBand(
                    &bandRGBA,
                    width: size,
                    bandStartY: yStart,
                    bandRows: rows,
                    x0: seg.x0, y0: seg.y0,
                    x1: seg.x1, y1: seg.y1,
                    thickness: lineThickness,
                    rgba: (seg.r, seg.g, seg.b, seg.a)
                )
            }

            // Draw crisp 5x7 bitmap island labels intersecting this band
            let labelColor: (UInt8, UInt8, UInt8, UInt8) = config.background == .white ? (215, 70, 35, 255) : (255, 175, 65, 255)
            for label in labels {
                let glyphH = 7 * labelScale
                if label.cy + glyphH < yStart || label.cy - glyphH > yEnd { continue }
                drawBitmapText(
                    label.text,
                    centerX: label.cx,
                    centerY: label.cy,
                    scale: labelScale,
                    bandRGBA: &bandRGBA,
                    width: size,
                    bandStartY: yStart,
                    bandRows: rows,
                    rgba: labelColor
                )
            }

            // Encode scanlines for this band into raw filter=0 blocks + Adler-32
            rawScanlines.removeAll(keepingCapacity: true)
            for ly in 0..<rows {
                rawScanlines.append(0) // PNG filter None
                let rowOffset = ly * size * 4
                rawScanlines.append(contentsOf: bandRGBA[rowOffset..<(rowOffset + size * 4)])
            }
            updateAdler32(&adlerA, &adlerB, bytes: rawScanlines)
            appendStoredDeflateBlocks(rawScanlines, into: &zlibStream, isFinal: (yStart + rows >= size))

            yStart += rows
        }

        let adler32 = (adlerB << 16) | adlerA
        zlibStream.appendUInt32BE(adler32)

        return buildPNGContainer(width: size, height: size, compressedIDAT: zlibStream)
    }

    /// Dilates opaque painted texture pixels into transparent/gutter regions (`marginPixels` passes)
    /// to eliminate seam bleeding on mipmapped iPad GPUs.
    public static func dilateTextureMargins(rgba: inout [UInt8], width: Int, height: Int, passes: Int) {
        guard width > 0, height > 0, rgba.count == width * height * 4, passes > 0 else { return }
        var scratch = rgba
        let offsets = [(-1, 0), (1, 0), (0, -1), (0, 1)]
        for _ in 0..<passes {
            scratch = rgba
            for y in 0..<height {
                for x in 0..<width {
                    let idx = (y * width + x) * 4
                    if scratch[idx + 3] > 10 { continue }
                    var rSum = 0, gSum = 0, bSum = 0, n = 0
                    for (dx, dy) in offsets {
                        let nx = x + dx, ny = y + dy
                        if nx >= 0, nx < width, ny >= 0, ny < height {
                            let ni = (ny * width + nx) * 4
                            if scratch[ni + 3] > 10 {
                                rSum += Int(scratch[ni])
                                gSum += Int(scratch[ni + 1])
                                bSum += Int(scratch[ni + 2])
                                n += 1
                            }
                        }
                    }
                    if n > 0 {
                        rgba[idx] = UInt8(rSum / n)
                        rgba[idx + 1] = UInt8(gSum / n)
                        rgba[idx + 2] = UInt8(bSum / n)
                        rgba[idx + 3] = 255
                    }
                }
            }
        }
    }

    // MARK: - Raster Helpers

    @inline(__always)
    private static func setPixel(
        _ buf: inout [UInt8],
        stride: Int,
        x: Int,
        y: Int,
        rgba: (UInt8, UInt8, UInt8, UInt8)
    ) {
        guard x >= 0, x < stride, y >= 0 else { return }
        let idx = (y * stride + x) * 4
        guard idx + 3 < buf.count else { return }
        buf[idx] = rgba.0
        buf[idx + 1] = rgba.1
        buf[idx + 2] = rgba.2
        buf[idx + 3] = rgba.3
    }

    private static func drawLineInBand(
        _ buf: inout [UInt8],
        width: Int,
        bandStartY: Int,
        bandRows: Int,
        x0: Float, y0: Float,
        x1: Float, y1: Float,
        thickness: Int,
        rgba: (UInt8, UInt8, UInt8, UInt8)
    ) {
        let dx = x1 - x0, dy = y1 - y0
        let steps = max(1, Int(ceil(max(abs(dx), abs(dy)))))
        let inv = 1.0 / Float(steps)
        let r = thickness - 1
        for s in 0...steps {
            let t = Float(s) * inv
            let px = Int((x0 + dx * t).rounded())
            let py = Int((y0 + dy * t).rounded())
            let ly = py - bandStartY
            if ly < -r || ly >= bandRows + r { continue }
            for oy in -r...r {
                let yy = ly + oy
                guard yy >= 0 && yy < bandRows else { continue }
                for ox in -r...r {
                    setPixel(&buf, stride: width, x: px + ox, y: yy, rgba: rgba)
                }
            }
        }
    }

    private static func drawBitmapText(
        _ text: String,
        centerX: Int,
        centerY: Int,
        scale: Int,
        bandRGBA: inout [UInt8],
        width: Int,
        bandStartY: Int,
        bandRows: Int,
        rgba: (UInt8, UInt8, UInt8, UInt8)
    ) {
        let chars = Array(text.uppercased())
        let charW = 4 * scale
        let startX = centerX - (chars.count * charW) / 2
        let startY = centerY - (5 * scale) / 2

        for (ci, ch) in chars.enumerated() {
            let bits = glyph3x5(ch)
            let gx = startX + ci * charW
            for row in 0..<5 {
                for col in 0..<3 {
                    let bit = (bits >> ((4 - row) * 3 + (2 - col))) & 1
                    if bit == 1 {
                        for sy in 0..<scale {
                            let ly = (startY + row * scale + sy) - bandStartY
                            guard ly >= 0 && ly < bandRows else { continue }
                            for sx in 0..<scale {
                                setPixel(&bandRGBA, stride: width, x: gx + col * scale + sx, y: ly, rgba: rgba)
                            }
                        }
                    }
                }
            }
        }
    }

    private static func glyph3x5(_ c: Character) -> UInt16 {
        switch c {
        case "0": return 0b111_101_101_101_111
        case "1": return 0b010_110_010_010_111
        case "2": return 0b111_001_111_100_111
        case "3": return 0b111_001_111_001_111
        case "4": return 0b101_101_111_001_001
        case "5": return 0b111_100_111_001_111
        case "6": return 0b111_100_111_101_111
        case "7": return 0b111_001_001_010_010
        case "8": return 0b111_101_111_101_111
        case "9": return 0b111_101_111_001_111
        case "I": return 0b111_010_010_010_111
        case "F": return 0b111_100_110_100_100
        case "A": return 0b010_101_111_101_101
        case "C": return 0b111_100_100_100_111
        case "E": return 0b111_100_110_100_111
        case "H": return 0b101_101_111_101_101
        case "N": return 0b101_111_111_111_101
        case "D": return 0b110_101_101_101_110
        case "S": return 0b111_100_111_001_111
        case "L": return 0b100_100_100_100_111
        case "O": return 0b111_101_101_101_111
        case "G": return 0b111_100_101_101_111
        case "X": return 0b101_101_010_101_101
        case "-": return 0b000_000_111_000_000
        default:  return 0b000_000_000_000_000
        }
    }

    // MARK: - PNG / Zlib Container

    private static func updateAdler32(_ a: inout UInt32, _ b: inout UInt32, bytes: Data) {
        let mod: UInt32 = 65521
        for byte in bytes {
            a = (a + UInt32(byte)) % mod
            b = (b + a) % mod
        }
    }

    private static func appendStoredDeflateBlocks(_ data: Data, into out: inout Data, isFinal: Bool) {
        var offset = 0
        let maxBlock = 65535
        while offset < data.count {
            let chunk = min(maxBlock, data.count - offset)
            let lastChunk = isFinal && (offset + chunk >= data.count)
            out.append(lastChunk ? 0x01 : 0x00)
            let len = UInt16(chunk)
            let nlen = ~len
            out.append(UInt8(len & 0xFF)); out.append(UInt8(len >> 8))
            out.append(UInt8(nlen & 0xFF)); out.append(UInt8(nlen >> 8))
            out.append(data[offset..<(offset + chunk)])
            offset += chunk
        }
    }

    private static func buildPNGContainer(width: Int, height: Int, compressedIDAT: Data) -> Data {
        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        var ihdr = Data()
        ihdr.appendUInt32BE(UInt32(width))
        ihdr.appendUInt32BE(UInt32(height))
        ihdr.append(contentsOf: [8, 6, 0, 0, 0]) // 8-bit RGBA
        appendPNGChunk(type: "IHDR", payload: ihdr, to: &png)
        appendPNGChunk(type: "IDAT", payload: compressedIDAT, to: &png)
        appendPNGChunk(type: "IEND", payload: Data(), to: &png)
        return png
    }

    private static func appendPNGChunk(type: String, payload: Data, to out: inout Data) {
        let typeBytes = Array(type.utf8)
        out.appendUInt32BE(UInt32(payload.count))
        out.append(contentsOf: typeBytes)
        out.append(payload)
        var crcInput = Data(typeBytes)
        crcInput.append(payload)
        out.appendUInt32BE(crc32(crcInput))
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in data {
            var c = crc ^ UInt32(b)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
            }
            crc = c
        }
        return crc ^ 0xFFFF_FFFF
    }
}

private extension Data {
    mutating func appendUInt32BE(_ v: UInt32) {
        var be = v.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }
}
