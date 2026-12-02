import Foundation
import simd

/// Layer blend modes for the UV Wrap non-destructive paint stack (Phase 3).
public enum PaintBlendMode: String, Codable, CaseIterable, Sendable {
    case normal
    case multiply
    case screen
    case overlay
}

/// Professional painting tools supported in 3D, intermediate morph (0%–100%), and 2D UV views.
public enum PaintToolKind: String, Codable, CaseIterable, Sendable {
    case brush
    case airbrush
    case fillIsland
    case lasso
    case polygonLasso
    case colorPicker
    case cloneStamp
    case blur
    case smudge
    case erase
}

public enum PaintStencilKind: String, Codable, CaseIterable, Sendable {
    case none
    case dots
    case stripes
    case checker
}

/// Single Apple Pencil / touch stamp sample.
public struct BrushStrokeSample: Sendable {
    public var uv: SIMD2<Float>
    public var worldPosition: SIMD3<Float>
    public var pressure: Float        // 0.0..1.0+ from UITouch.force
    public var tiltAltitude: Float    // radians from UITouch.altitudeAngle
    public var azimuth: Float         // radians from UITouch.azimuthAngle
    public var radiusUV: Float
    public var opacity: Float
    public var hardness: Float
    public var flow: Float
    public var color: SIMD4<Float>
    public var tool: PaintToolKind
    public var stencil: PaintStencilKind
    public var symmetryX: Bool

    public init(
        uv: SIMD2<Float>,
        worldPosition: SIMD3<Float> = .zero,
        pressure: Float = 1.0,
        tiltAltitude: Float = .pi * 0.5,
        azimuth: Float = 0,
        radiusUV: Float = 0.02,
        opacity: Float = 0.9,
        hardness: Float = 0.65,
        flow: Float = 1.0,
        color: SIMD4<Float> = SIMD4<Float>(0.22, 0.74, 0.97, 1.0),
        tool: PaintToolKind = .brush,
        stencil: PaintStencilKind = .none,
        symmetryX: Bool = false
    ) {
        self.uv = uv
        self.worldPosition = worldPosition
        self.pressure = pressure
        self.tiltAltitude = tiltAltitude
        self.azimuth = azimuth
        self.radiusUV = radiusUV
        self.opacity = opacity
        self.hardness = hardness
        self.flow = flow
        self.color = color
        self.tool = tool
        self.stencil = stencil
        self.symmetryX = symmetryX
    }
}

public struct TileCoord: Hashable, Sendable {
    public let x: Int
    public let y: Int
    public init(x: Int, y: Int) { self.x = x; self.y = y }
}

public struct PaintLayer: Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var isVisible: Bool
    public var isLocked: Bool
    public var opacity: Float
    public var blendMode: PaintBlendMode
    public var rgba: [UInt8] // resolution * resolution * 4

    public init(
        id: UUID = UUID(),
        name: String,
        resolution: Int,
        fillRGBA: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0)
    ) {
        self.id = id
        self.name = name
        self.isVisible = true
        self.isLocked = false
        self.opacity = 1.0
        self.blendMode = .normal
        var buf = [UInt8](repeating: 0, count: resolution * resolution * 4)
        if fillRGBA != (0, 0, 0, 0) {
            for i in stride(from: 0, to: buf.count, by: 4) {
                buf[i] = fillRGBA.0
                buf[i + 1] = fillRGBA.1
                buf[i + 2] = fillRGBA.2
                buf[i + 3] = fillRGBA.3
            }
        }
        self.rgba = buf
    }
}

/// Multi-layer sparse-tiled painting document with dirty-tile tracking & UV re-bake support.
public struct PaintDocument: Sendable {
    public let resolution: Int
    public let tileSize: Int
    public var layers: [PaintLayer]
    public var activeLayerIndex: Int
    public var dirtyTiles: Set<TileCoord>

    public init(resolution: Int = 2048, tileSize: Int = 128) {
        self.resolution = resolution
        self.tileSize = tileSize
        let base = PaintLayer(name: "Base Clay", resolution: resolution, fillRGBA: (216, 222, 233, 255))
        let top = PaintLayer(name: "Paint 1", resolution: resolution)
        self.layers = [base, top]
        self.activeLayerIndex = 1
        self.dirtyTiles = []
    }

    public mutating func markDirtyRegion(uv: SIMD2<Float>, radiusUV: Float) {
        let minX = max(0, Int(floor((uv.x - radiusUV) * Float(resolution))) / tileSize)
        let maxX = min((resolution - 1) / tileSize, Int(ceil((uv.x + radiusUV) * Float(resolution))) / tileSize)
        let minY = max(0, Int(floor(((1 - uv.y) - radiusUV) * Float(resolution))) / tileSize)
        let maxY = min((resolution - 1) / tileSize, Int(ceil(((1 - uv.y) + radiusUV) * Float(resolution))) / tileSize)
        guard minX <= maxX && minY <= maxY else { return }
        for ty in minY...maxY {
            for tx in minX...maxX {
                dirtyTiles.insert(TileCoord(x: tx, y: ty))
            }
        }
    }

    /// Re-bakes a layer's RGBA pixels from `oldCornerUVs` onto `newCornerUVs` when UVs change.
    public static func rebakeRGBA(
        sourceRGBA: [UInt8],
        resolution: Int,
        triangleCount: Int,
        oldCornerUVs: [SIMD2<Float>],
        newCornerUVs: [SIMD2<Float>]
    ) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: resolution * resolution * 4)
        let sz = Float(resolution)
        for ti in 0..<triangleCount {
            let b = ti * 3
            let s0 = oldCornerUVs[b], s1 = oldCornerUVs[b + 1], s2 = oldCornerUVs[b + 2]
            let d0 = SIMD2<Float>(newCornerUVs[b].x * sz, (1 - newCornerUVs[b].y) * sz)
            let d1 = SIMD2<Float>(newCornerUVs[b + 1].x * sz, (1 - newCornerUVs[b + 1].y) * sz)
            let d2 = SIMD2<Float>(newCornerUVs[b + 2].x * sz, (1 - newCornerUVs[b + 2].y) * sz)
            let minX = max(0, Int(floor(min(d0.x, min(d1.x, d2.x)))))
            let maxX = min(resolution - 1, Int(ceil(max(d0.x, max(d1.x, d2.x)))))
            let minY = max(0, Int(floor(min(d0.y, min(d1.y, d2.y)))))
            let maxY = min(resolution - 1, Int(ceil(max(d0.y, max(d1.y, d2.y)))))
            let denom = (d1.y - d2.y) * (d0.x - d2.x) + (d2.x - d1.x) * (d0.y - d2.y)
            if abs(denom) < 1e-5 || minX > maxX || minY > maxY { continue }
            for y in minY...maxY {
                let py = Float(y) + 0.5
                for x in minX...maxX {
                    let px = Float(x) + 0.5
                    let w0 = ((d1.y - d2.y) * (px - d2.x) + (d2.x - d1.x) * (py - d2.y)) / denom
                    let w1 = ((d2.y - d0.y) * (px - d2.x) + (d0.x - d2.x) * (py - d2.y)) / denom
                    let w2 = 1.0 - w0 - w1
                    if w0 < -0.01 || w1 < -0.01 || w2 < -0.01 { continue }
                    let srcUV = s0 * w0 + s1 * w1 + s2 * w2
                    let sx = max(0, min(resolution - 1, Int(srcUV.x * sz)))
                    let sy = max(0, min(resolution - 1, Int((1 - srcUV.y) * sz)))
                    let si = (sy * resolution + sx) * 4
                    let di = (y * resolution + x) * 4
                    out[di] = sourceRGBA[si]
                    out[di + 1] = sourceRGBA[si + 1]
                    out[di + 2] = sourceRGBA[si + 2]
                    out[di + 3] = sourceRGBA[si + 3]
                }
            }
        }
        return out
    }
}
