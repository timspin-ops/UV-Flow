import Foundation
import simd

/// Canonical undirected edge key packed into a single 64-bit value for low memory overhead.
public struct EdgeKey: Hashable, Comparable, Codable, Sendable {
    public let packed: UInt64

    public init(_ a: UInt32, _ b: UInt32) {
        let lo = min(a, b)
        let hi = max(a, b)
        self.packed = (UInt64(lo) << 32) | UInt64(hi)
    }

    public var v0: UInt32 { UInt32(packed >> 32) }
    public var v1: UInt32 { UInt32(packed & 0xFFFF_FFFF) }

    public static func < (lhs: EdgeKey, rhs: EdgeKey) -> Bool {
        lhs.packed < rhs.packed
    }
}

public struct IslandPriority: Codable, Equatable, Sendable {
    public var category: PriorityCategory
    public var scale: PriorityScale

    public init(category: PriorityCategory = .standard, scale: PriorityScale = .x1) {
        self.category = category
        self.scale = scale
    }
}

/// Per-island manual rotation, scale, and repack lock state (Phase 1).
public struct IslandTransform: Codable, Equatable, Sendable {
    public var rotationRadians: Float
    public var scale: Float
    public var isLocked: Bool

    public init(rotationRadians: Float = 0, scale: Float = 1.0, isLocked: Bool = false) {
        self.rotationRadians = rotationRadians
        self.scale = scale
        self.isLocked = isLocked
    }
}

/// Structure-of-Arrays (SoA) mesh representation tuned for A10 2 GB RAM devices.
public struct MeshData: Sendable {
    public var name: String
    public var positions: [SIMD3<Float>]
    public var normals: [SIMD3<Float>]
    /// Per-triangle corner UVs (3 * triangles.count) so seam splits require no duplicated 3D positions.
    public var cornerUVs: [SIMD2<Float>]
    public var triangles: [SIMD3<UInt32>]
    /// Optional quad faces preserved or reconstructed for Quad Flow and quad OBJ export.
    public var quads: [SIMD4<UInt32>]
    public var seamEdges: Set<EdgeKey>
    public var islandIDs: [Int32]
    public var islandPriorities: [Int32: IslandPriority]
    public var islandTransforms: [Int32: IslandTransform]
    public var uvLockState: UVLockState

    public init(
        name: String = "Untitled",
        positions: [SIMD3<Float>],
        normals: [SIMD3<Float>] = [],
        cornerUVs: [SIMD2<Float>] = [],
        triangles: [SIMD3<UInt32>],
        quads: [SIMD4<UInt32>] = [],
        seamEdges: Set<EdgeKey> = [],
        islandIDs: [Int32] = [],
        islandPriorities: [Int32: IslandPriority] = [:],
        islandTransforms: [Int32: IslandTransform] = [:],
        uvLockState: UVLockState = .unlocked
    ) {
        self.name = name
        self.positions = positions
        self.normals = normals
        self.triangles = triangles
        self.quads = quads
        self.seamEdges = seamEdges
        self.islandPriorities = islandPriorities
        self.islandTransforms = islandTransforms
        self.uvLockState = uvLockState

        if cornerUVs.count == triangles.count * 3 {
            self.cornerUVs = cornerUVs
        } else {
            self.cornerUVs = Array(repeating: .zero, count: triangles.count * 3)
        }

        if islandIDs.count == triangles.count {
            self.islandIDs = islandIDs
        } else {
            self.islandIDs = Array(repeating: 0, count: triangles.count)
        }

        if self.normals.count != positions.count {
            computeVertexNormals()
        }
    }

    public var vertexCount: Int { positions.count }
    public var triangleCount: Int { triangles.count }

    /// Approximate CPU working-set bytes for memory budget enforcement on iPad 6th Gen.
    public var estimatedMemoryBytes: Int {
        positions.count * MemoryLayout<SIMD3<Float>>.stride +
        normals.count * MemoryLayout<SIMD3<Float>>.stride +
        cornerUVs.count * MemoryLayout<SIMD2<Float>>.stride +
        triangles.count * MemoryLayout<SIMD3<UInt32>>.stride +
        quads.count * MemoryLayout<SIMD4<UInt32>>.stride +
        seamEdges.count * 16 +
        islandIDs.count * 4
    }

    public mutating func computeVertexNormals() {
        var accum = Array(repeating: SIMD3<Float>(repeating: 0), count: positions.count)
        for tri in triangles {
            let i0 = Int(tri.x), i1 = Int(tri.y), i2 = Int(tri.z)
            guard i0 < positions.count, i1 < positions.count, i2 < positions.count else { continue }
            let e1 = positions[i1] - positions[i0]
            let e2 = positions[i2] - positions[i0]
            let fn = simd_cross(e1, e2)
            accum[i0] += fn
            accum[i1] += fn
            accum[i2] += fn
        }
        normals = accum.map { n in
            let len = simd_length(n)
            return len > 1e-8 ? (n / len) : SIMD3<Float>(0, 1, 0)
        }
    }

    /// Deterministic 64-bit FNV-1a checksum across all UV coordinates and seam edges.
    /// Used to verify UV Lock invariants across Procreate texture round-trips.
    public func computeUVChecksum() -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        let prime: UInt64 = 0x0000_0100_0000_01b3
        @inline(__always)
        func mix(_ value: UInt64) {
            hash ^= value
            hash &*= prime
        }
        for uv in cornerUVs {
            mix(UInt64(uv.x.bitPattern))
            mix(UInt64(uv.y.bitPattern))
        }
        for edge in seamEdges.sorted() {
            mix(edge.packed)
        }
        return String(format: "%016llx", hash)
    }

    public mutating func lockUVs(at date: Date = Date()) {
        uvLockState = .locked(uvChecksum: computeUVChecksum(), lockedAt: date)
    }

    public mutating func unlockUVs() {
        uvLockState = .unlocked
    }

    public func assertUnlocked(for action: String) throws {
        if case .locked = uvLockState {
            throw QuadWrapError.uvLocked(reason: "Cannot \(action) while UVs are locked.")
        }
    }

    public func boundingBox() -> (min: SIMD3<Float>, max: SIMD3<Float>) {
        guard let first = positions.first else { return (.zero, .zero) }
        var lo = first
        var hi = first
        for p in positions {
            lo = simd_min(lo, p)
            hi = simd_max(hi, p)
        }
        return (lo, hi)
    }
}
