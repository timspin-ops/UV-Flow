import Foundation
import simd

/// Unbounded world-space 3D Floor / Stand Slicer with watertight ear-clipping flat cap (Phase 1).
public enum PlaneSlicer {

    public struct FloorCutPlane: Codable, Equatable, Sendable {
        public var point: SIMD3<Float>
        public var normal: SIMD3<Float>
        public var capFlat: Bool

        public init(point: SIMD3<Float>, normal: SIMD3<Float> = SIMD3<Float>(0, 1, 0), capFlat: Bool = true) {
            self.point = point
            let len = simd_length(normal)
            self.normal = len > 1e-6 ? (normal / len) : SIMD3<Float>(0, 1, 0)
            self.capFlat = capFlat
        }
    }

    /// Slices `mesh` keeping the half-space `dot(p - plane.point, plane.normal) >= 0`.
    /// `plane.point` is completely unbounded in world space (can move infinitely downward or upward).
    /// Returns `nil` if the plane does not intersect the mesh (either all clipped or all kept).
    public static func slice(mesh: MeshData, plane: FloorCutPlane) -> MeshData? {
        let n = plane.normal
        var dists = Array(repeating: Float(0), count: mesh.positions.count)
        var anyPos = false, anyNeg = false
        for i in 0..<mesh.positions.count {
            var d = simd_dot(mesh.positions[i] - plane.point, n)
            if abs(d) < 1e-6 { d = 1e-6 } // Symbolic perturbation prevents degenerate on-plane edges
            dists[i] = d
            if d > 0 { anyPos = true } else { anyNeg = true }
        }
        guard anyPos && anyNeg else { return nil }

        var newPositions: [SIMD3<Float>] = []
        var newTriangles: [SIMD3<UInt32>] = []
        var oldToNew: [Int: UInt32] = [:]
        var edgeSplitCache: [EdgeKey: UInt32] = [:]
        var capSegments: [(UInt32, UInt32)] = []

        func keptVertex(_ oldIdx: Int) -> UInt32 {
            if let existing = oldToNew[oldIdx] { return existing }
            let id = UInt32(newPositions.count)
            newPositions.append(mesh.positions[oldIdx])
            oldToNew[oldIdx] = id
            return id
        }

        func splitEdge(_ a: Int, _ b: Int) -> UInt32 {
            let ek = EdgeKey(UInt32(a), UInt32(b))
            if let existing = edgeSplitCache[ek] { return existing }
            let da = dists[a], db = dists[b]
            let t = max(0, min(1, da / (da - db)))
            let p = mesh.positions[a] + (mesh.positions[b] - mesh.positions[a]) * t
            let id = UInt32(newPositions.count)
            newPositions.append(p)
            edgeSplitCache[ek] = id
            return id
        }

        for tri in mesh.triangles {
            let idxs = [Int(tri.x), Int(tri.y), Int(tri.z)]
            let posIdx = idxs.filter { dists[$0] > 0 }
            let negIdx = idxs.filter { dists[$0] < 0 }

            if posIdx.count == 3 {
                newTriangles.append(SIMD3<UInt32>(keptVertex(idxs[0]), keptVertex(idxs[1]), keptVertex(idxs[2])))
            } else if posIdx.count == 1 {
                let a = posIdx[0]
                let aPos = idxs.firstIndex(of: a)!
                let b = idxs[(aPos + 1) % 3]
                let c = idxs[(aPos + 2) % 3]
                let va = keptVertex(a), vab = splitEdge(a, b), vac = splitEdge(a, c)
                newTriangles.append(SIMD3<UInt32>(va, vab, vac))
                capSegments.append((vac, vab))
            } else if posIdx.count == 2 {
                let c = negIdx[0]
                let cPos = idxs.firstIndex(of: c)!
                let a = idxs[(cPos + 1) % 3]
                let b = idxs[(cPos + 2) % 3]
                let va = keptVertex(a), vb = keptVertex(b), vac = splitEdge(a, c), vbc = splitEdge(b, c)
                newTriangles.append(SIMD3<UInt32>(va, vb, vbc))
                newTriangles.append(SIMD3<UInt32>(va, vbc, vac))
                capSegments.append((vbc, vac))
            }
        }

        guard !newTriangles.isEmpty else { return nil }

        if plane.capFlat && !capSegments.isEmpty {
            appendFlatCaps(
                segments: capSegments,
                positions: newPositions,
                planePoint: plane.point,
                planeNormal: n,
                triangles: &newTriangles
            )
        }

        return MeshData(
            name: "\(mesh.name)_sliced",
            positions: newPositions,
            triangles: newTriangles
        )
    }

    private static func appendFlatCaps(
        segments: [(UInt32, UInt32)],
        positions: [SIMD3<Float>],
        planePoint: SIMD3<Float>,
        planeNormal: SIMD3<Float>,
        triangles: inout [SIMD3<UInt32>]
    ) {
        var nextMap: [UInt32: [UInt32]] = [:]
        for (a, b) in segments { nextMap[a, default: []].append(b) }

        let ref = abs(planeNormal.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
        let basisU = simd_normalize(simd_cross(ref, planeNormal))
        let basisV = simd_cross(planeNormal, basisU)

        var usedEdges = Set<UInt64>()
        func dirKey(_ a: UInt32, _ b: UInt32) -> UInt64 { (UInt64(a) << 32) | UInt64(b) }

        for (startA, startB) in segments {
            guard !usedEdges.contains(dirKey(startA, startB)) else { continue }
            var loop: [UInt32] = [startA]
            var cur = startA
            var nxt = startB
            var guardCnt = 0
            while guardCnt < segments.count + 2 {
                guardCnt += 1
                usedEdges.insert(dirKey(cur, nxt))
                if nxt == startA { break }
                loop.append(nxt)
                cur = nxt
                guard let candidates = nextMap[cur], let nextChoice = candidates.first(where: { !usedEdges.contains(dirKey(cur, $0)) }) else {
                    break
                }
                nxt = nextChoice
            }
            guard loop.count >= 3 else { continue }
            let pts2D = loop.map { vi -> SIMD2<Float> in
                let rel = positions[Int(vi)] - planePoint
                return SIMD2<Float>(simd_dot(rel, basisU), simd_dot(rel, basisV))
            }
            let capTris = triangulatePolygon2D(pts2D)
            for (i0, i1, i2) in capTris {
                let va = loop[i0], vb = loop[i1], vc = loop[i2]
                let fn = simd_cross(positions[Int(vb)] - positions[Int(va)], positions[Int(vc)] - positions[Int(va)])
                // Cap faces outward along -planeNormal
                if simd_dot(fn, planeNormal) > 0 {
                    triangles.append(SIMD3<UInt32>(va, vc, vb))
                } else {
                    triangles.append(SIMD3<UInt32>(va, vb, vc))
                }
            }
        }
    }

    private static func triangulatePolygon2D(_ pts: [SIMD2<Float>]) -> [(Int, Int, Int)] {
        let n = pts.count
        if n < 3 { return [] }
        if n == 3 { return [(0, 1, 2)] }
        var area2: Float = 0
        for i in 0..<n {
            let a = pts[i], b = pts[(i + 1) % n]
            area2 += a.x * b.y - b.x * a.y
        }
        var idxs = Array(0..<n)
        if area2 < 0 { idxs.reverse() }

        func cross2(_ a: SIMD2<Float>, _ b: SIMD2<Float>, _ c: SIMD2<Float>) -> Float {
            (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
        }
        func pointInTri(_ p: SIMD2<Float>, _ a: SIMD2<Float>, _ b: SIMD2<Float>, _ c: SIMD2<Float>) -> Bool {
            cross2(a, b, p) >= -1e-6 && cross2(b, c, p) >= -1e-6 && cross2(c, a, p) >= -1e-6
        }

        var out: [(Int, Int, Int)] = []
        var guardIter = 0
        while idxs.count > 3 && guardIter < n * n {
            guardIter += 1
            var clipped = false
            for i in 0..<idxs.count {
                let prev = idxs[(i + idxs.count - 1) % idxs.count]
                let curr = idxs[i]
                let next = idxs[(i + 1) % idxs.count]
                if cross2(pts[prev], pts[curr], pts[next]) <= 1e-7 { continue }
                var hasInside = false
                for j in idxs where j != prev && j != curr && j != next {
                    if pointInTri(pts[j], pts[prev], pts[curr], pts[next]) { hasInside = true; break }
                }
                if !hasInside {
                    out.append((prev, curr, next))
                    idxs.remove(at: i)
                    clipped = true
                    break
                }
            }
            if !clipped { break }
        }
        if idxs.count == 3 { out.append((idxs[0], idxs[1], idxs[2])) }
        return out
    }
}
