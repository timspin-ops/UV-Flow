import Foundation
import simd

/// Pure geometric analyzer for quad flow reconstruction, loop detection, and seam candidate ranking.
/// Runs 100% offline with zero ML/AI dependencies.
public enum QuadFlowAnalyzer {

    /// Reconstructs virtual quads from triangulated GLB/OBJ meshes using dihedral coplanarity & aspect scoring.
    public static func reconstructQuads(mesh: MeshData, topology: HalfEdgeTopology) -> [SIMD4<UInt32>] {
        if !mesh.quads.isEmpty { return mesh.quads }
        var usedTri = Array(repeating: false, count: mesh.triangleCount)
        var candidates: [(edge: EdgeKey, t0: Int, t1: Int, score: Float)] = []

        @inline(__always)
        func triNormal(_ idx: Int) -> SIMD3<Float> {
            let t = mesh.triangles[idx]
            let a = mesh.positions[Int(t.x)], b = mesh.positions[Int(t.y)], c = mesh.positions[Int(t.z)]
            let cr = simd_cross(b - a, c - a)
            let len = simd_length(cr)
            return len > 1e-8 ? cr / len : SIMD3<Float>(0, 1, 0)
        }

        for (edge, tris) in topology.edgeToTriangles where tris.count == 2 {
            let t0 = tris[0], t1 = tris[1]
            let n0 = triNormal(t0), n1 = triNormal(t1)
            let coplanarity = simd_dot(n0, n1)
            guard coplanarity > 0.86 else { continue } // < ~30 deg dihedral
            let diagLen = simd_length(mesh.positions[Int(edge.v1)] - mesh.positions[Int(edge.v0)])
            let score = coplanarity + min(diagLen, 1.0) * 0.1
            candidates.append((edge, t0, t1, score))
        }

        candidates.sort { $0.score > $1.score }
        var quads: [SIMD4<UInt32>] = []
        quads.reserveCapacity(mesh.triangleCount / 2)

        for c in candidates {
            if usedTri[c.t0] || usedTri[c.t1] { continue }
            let triA = mesh.triangles[c.t0]
            let triB = mesh.triangles[c.t1]
            let oppA = [triA.x, triA.y, triA.z].first { $0 != c.edge.v0 && $0 != c.edge.v1 }
            let oppB = [triB.x, triB.y, triB.z].first { $0 != c.edge.v0 && $0 != c.edge.v1 }
            guard let a = oppA, let b = oppB else { continue }
            usedTri[c.t0] = true
            usedTri[c.t1] = true
            quads.append(SIMD4<UInt32>(c.edge.v0, a, c.edge.v1, b))
        }
        return quads
    }

    /// Detects face, cloth, limb, and hard-surface loops and ranks them as seam candidates.
    public static func analyzeAndSuggestSeamCandidates(
        mesh: MeshData,
        topology: HalfEdgeTopology,
        currentDistortion: DistortionReport,
        maxSuggestions: Int = 6
    ) -> [SeamSuggestion] {
        guard mesh.triangleCount > 0 else { return [] }

        let bounds = mesh.boundingBox()
        let center = (bounds.min + bounds.max) * 0.5
        let extent = simd_max(bounds.max - bounds.min, SIMD3<Float>(repeating: 1e-4))

        // Precompute face normals
        var faceNormals = Array(repeating: SIMD3<Float>(0, 1, 0), count: mesh.triangleCount)
        for (i, t) in mesh.triangles.enumerated() {
            let p0 = mesh.positions[Int(t.x)], p1 = mesh.positions[Int(t.y)], p2 = mesh.positions[Int(t.z)]
            let cr = simd_cross(p1 - p0, p2 - p0)
            let l = simd_length(cr)
            faceNormals[i] = l > 1e-8 ? cr / l : SIMD3<Float>(0, 1, 0)
        }

        // Score edges for dihedral creases, high local distortion, and low front-visibility
        var scoredSeeds: [(edge: EdgeKey, score: Float, category: SeamFlowCategory, visibility: Float, stretch: Float)] = []
        for (edge, tris) in topology.edgeToTriangles where tris.count == 2 && !mesh.seamEdges.contains(edge) {
            let t0 = tris[0], t1 = tris[1]
            let dotN = simd_clamp(simd_dot(faceNormals[t0], faceNormals[t1]), -1.0, 1.0)
            let dihedral = acos(dotN) // radians
            let avgN = simd_normalize(faceNormals[t0] + faceNormals[t1] + SIMD3<Float>(0, 0, -1e-4))
            // Lower visibility if facing -Z (back of head/body) or steep crease
            let backFacing = simd_clamp((-avgN.z + 1.0) * 0.5, 0.0, 1.0)
            let visibility = simd_clamp(1.0 - (backFacing * 0.65 + min(dihedral / .pi, 1.0) * 0.35), 0.05, 1.0)

            var localStretch: Float = 0
            if t0 < currentDistortion.perTriangle.count {
                localStretch += currentDistortion.perTriangle[t0].stretchMagnitude
            }
            if t1 < currentDistortion.perTriangle.count {
                localStretch += currentDistortion.perTriangle[t1].stretchMagnitude
            }
            localStretch *= 0.5

            let pMid = (mesh.positions[Int(edge.v0)] + mesh.positions[Int(edge.v1)]) * 0.5
            let rel = (pMid - center) / extent

            let category: SeamFlowCategory
            if dihedral > 0.61 { // > 35 deg
                category = .hardSurfacePanel
            } else if abs(rel.x) > 0.24 && abs(rel.y) < 0.35 {
                category = .limbLoop
            } else if rel.y > 0.15 && rel.z < 0.05 {
                category = .faceLoop
            } else {
                category = .clothLoop
            }

            let isQuadEdge: Float = topology.oppositeEdgeInQuad[edge] != nil ? 1.2 : 0.9
            let score = (localStretch * 1.5 + Float(dihedral) * 0.7 + (1.0 - visibility) * 0.8) * isQuadEdge
            if score > 0.35 {
                scoredSeeds.append((edge, score, category, visibility, localStretch))
            }
        }

        scoredSeeds.sort { $0.score > $1.score }

        var usedEdges = Set<EdgeKey>()
        var suggestions: [SeamSuggestion] = []

        for seed in scoredSeeds {
            if suggestions.count >= maxSuggestions { break }
            if usedEdges.contains(seed.edge) { continue }

            let loop = topology.traceQuadEdgeLoop(startingAt: seed.edge, maxSteps: 96)
            let filtered = loop.filter { !mesh.seamEdges.contains($0) && !usedEdges.contains($0) }
            guard filtered.count >= 3 else { continue }
            filtered.forEach { usedEdges.insert($0) }

            let label = humanLabel(for: seed.category, edges: filtered, mesh: mesh, center: center, extent: extent)
            let confidence = simd_clamp(0.55 + seed.score * 0.18, 0.50, 0.97)
            let expectedGain = simd_clamp(12.0 + seed.stretch * 24.0 + (1.0 - seed.visibility) * 14.0, 8.0, 52.0)

            suggestions.append(
                SeamSuggestion(
                    label: label,
                    category: seed.category,
                    edges: filtered,
                    confidence: confidence,
                    expectedDistortionImprovementPercent: expectedGain,
                    visibilityScore: seed.visibility
                )
            )
        }
        return suggestions
    }

    private static func humanLabel(
        for category: SeamFlowCategory,
        edges: [EdgeKey],
        mesh: MeshData,
        center: SIMD3<Float>,
        extent: SIMD3<Float>
    ) -> String {
        guard let first = edges.first else { return category.rawValue }
        let p = (mesh.positions[Int(first.v0)] + mesh.positions[Int(first.v1)]) * 0.5
        let rel = (p - center) / extent

        switch category {
        case .hardSurfacePanel:
            return "Hard surface panel crease"
        case .faceLoop:
            return rel.z < 0 ? "Behind ear / back-head loop" : "Jaw / under-chin loop"
        case .limbLoop:
            return rel.x < 0 ? "Left limb boundary loop" : "Right limb boundary loop"
        case .clothLoop:
            return rel.y < 0 ? "Lower garment seam" : "Collar / shoulder flow"
        case .userDrawn:
            return "User seam"
        }
    }
}
