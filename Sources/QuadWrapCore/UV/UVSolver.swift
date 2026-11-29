import Foundation
import simd

public struct UVCandidateMetric: Sendable {
    public let name: String
    public let compositeScore: Float
    public let distortionPercent: Float
    public let seamCount: Int
    public let islandCount: Int
}

public struct UVSolveResult: Sendable {
    public let mesh: MeshData
    public let distortion: DistortionReport
    public let winningCandidate: UVCandidateMetric
    public let evaluatedCandidates: [UVCandidateMetric]
}

/// Memory-compact symmetric sparse matrix (CSR) + Jacobi-Preconditioned Conjugate Gradient solver.
struct SparseMatrixBuilder {
    let size: Int
    private var rows: [[Int: Double]]

    init(size: Int) {
        self.size = size
        self.rows = Array(repeating: [:], count: size)
    }

    mutating func add(_ r: Int, _ c: Int, _ val: Double) {
        guard r >= 0, r < size, c >= 0, c < size, abs(val) > 1e-18 else { return }
        rows[r][c, default: 0] += val
    }

    func solvePCG(rhs: [Double], maxIterations: Int = 600, tolerance: Double = 1e-6) -> [Double] {
        guard size > 0 else { return [] }
        // Build CSR arrays for fast cache-friendly matvec
        var rowPtr = Array(repeating: 0, count: size + 1)
        var colIdx: [Int] = []
        var values: [Double] = []
        var diagInv = Array(repeating: 1.0, count: size)

        for r in 0..<size {
            let sorted = rows[r].sorted { $0.key < $1.key }
            rowPtr[r + 1] = rowPtr[r] + sorted.count
            for (c, v) in sorted {
                colIdx.append(c)
                values.append(v)
                if r == c, abs(v) > 1e-12 {
                    diagInv[r] = 1.0 / v
                }
            }
        }

        func matVec(_ x: [Double], into y: inout [Double]) {
            for r in 0..<size {
                var sum = 0.0
                for idx in rowPtr[r]..<rowPtr[r + 1] {
                    sum += values[idx] * x[colIdx[idx]]
                }
                y[r] = sum
            }
        }

        var x = Array(repeating: 0.0, count: size)
        var r = rhs
        var z = Array(repeating: 0.0, count: size)
        for i in 0..<size { z[i] = diagInv[i] * r[i] }
        var p = z
        var ap = Array(repeating: 0.0, count: size)

        var rzOld = 0.0
        for i in 0..<size { rzOld += r[i] * z[i] }
        if rzOld < tolerance * tolerance { return x }

        for _ in 0..<maxIterations {
            matVec(p, into: &ap)
            var pAp = 0.0
            for i in 0..<size { pAp += p[i] * ap[i] }
            if abs(pAp) < 1e-18 { break }

            let alpha = rzOld / pAp
            var resNorm2 = 0.0
            for i in 0..<size {
                x[i] += alpha * p[i]
                r[i] -= alpha * ap[i]
                resNorm2 += r[i] * r[i]
            }
            if sqrt(resNorm2) < tolerance { break }

            var rzNew = 0.0
            for i in 0..<size {
                z[i] = diagInv[i] * r[i]
                rzNew += r[i] * z[i]
            }
            let beta = rzNew / max(rzOld, 1e-18)
            for i in 0..<size {
                p[i] = z[i] + beta * p[i]
            }
            rzOld = rzNew
        }
        return x
    }
}

/// Multi-candidate UV generation pipeline: ABF++ -> LSCM -> Sander L2 Stretch Minimization & Relaxation.
public enum UVSolver {

    /// Generates UVs by evaluating multiple seam/unwrap candidates and picking the winner for `mode`.
    public static func generateUVs(
        mesh: MeshData,
        mode: SurfaceMode,
        topology existingTopology: HalfEdgeTopology? = nil,
        existingSeamEdges: Set<EdgeKey>? = nil,
        fastPreview: Bool = false
    ) throws -> UVSolveResult {
        try mesh.assertUnlocked(for: "regenerate UVs")
        guard mesh.triangleCount > 0 else {
            throw QuadWrapError.invalidMesh("Mesh contains no triangles.")
        }

        var baseMesh = mesh
        let topology = existingTopology ?? HalfEdgeTopology(mesh: baseMesh)
        if baseMesh.quads.isEmpty {
            baseMesh.quads = QuadFlowAnalyzer.reconstructQuads(mesh: baseMesh, topology: topology)
        }

        let userSeams = existingSeamEdges ?? baseMesh.seamEdges
        let initialReport = DistortionAnalyzer.analyze(mesh: baseMesh)
        let flowSuggestions = QuadFlowAnalyzer.analyzeAndSuggestSeamCandidates(
            mesh: baseMesh,
            topology: topology,
            currentDistortion: initialReport,
            maxSuggestions: 6
        )

        // Construct candidate seam sets according to mode
        var candidateConfigs: [(name: String, seams: Set<EdgeKey>)] = []

        switch mode {
        case .manualHybrid:
            candidateConfigs.append(("Artist Seams", userSeams))
            if let top = flowSuggestions.first {
                candidateConfigs.append(("Artist + Top Helper", userSeams.union(top.edges)))
            }
        case .singleSurface:
            candidateConfigs.append(("Minimal Seams", userSeams))
            if let hidden = flowSuggestions.min(by: { $0.visibilityScore < $1.visibilityScore }) {
                candidateConfigs.append(("Single Hidden Cut", userSeams.union(hidden.edges)))
            }
        case .balanced:
            candidateConfigs.append(("Base + Top 1 Loop", userSeams.union(flowSuggestions.prefix(1).flatMap(\.edges))))
            candidateConfigs.append(("Base + Top 2 Loops", userSeams.union(flowSuggestions.prefix(2).flatMap(\.edges))))
            candidateConfigs.append(("Base + Top 3 Loops", userSeams.union(flowSuggestions.prefix(3).flatMap(\.edges))))
        case .painting:
            let hiddenLoops = flowSuggestions.filter { $0.visibilityScore < 0.55 }.prefix(2).flatMap(\.edges)
            candidateConfigs.append(("Occluded Brush Seams", userSeams.union(hiddenLoops)))
            candidateConfigs.append(("Low-Seam Continuous", userSeams.union(flowSuggestions.prefix(1).flatMap(\.edges))))
        case .gameAsset:
            let creases = flowSuggestions.filter { $0.category == .hardSurfacePanel || $0.confidence > 0.7 }
            candidateConfigs.append(("Hard Surface + Flow", userSeams.union(creases.prefix(4).flatMap(\.edges))))
            candidateConfigs.append(("Aggressive Charting", userSeams.union(flowSuggestions.prefix(5).flatMap(\.edges))))
        }

        if candidateConfigs.isEmpty {
            candidateConfigs.append(("Default", userSeams))
        }

        var bestResult: UVSolveResult?
        var metrics: [UVCandidateMetric] = []
        let weights = mode.weights

        for candidate in candidateConfigs {
            var candMesh = baseMesh
            candMesh.seamEdges = candidate.seams
            let islands = topology.extractIslands(mesh: candMesh, seamEdges: candMesh.seamEdges)

            unwrapIslands(mesh: &candMesh, islands: islands, fastPreview: fastPreview)
            UVPacker.pack(mesh: &candMesh, islands: islands, equalTexelDensity: true, marginUV: 0.004)

            let report = DistortionAnalyzer.analyze(mesh: candMesh)
            let normDist = min(1.0, report.overallScorePercent / 35.0)
            let seamRatio = Float(candMesh.seamEdges.count) / Float(max(1, topology.edgeToTriangles.count))
            let continuity = 1.0 / Float(max(1, islands.count))
            let densityScore = max(0, 1.0 - Float(report.compressedCount + report.severeCount) / Float(max(1, candMesh.triangleCount)))

            let score =
                weights.distortion * (1.0 - normDist) +
                weights.visibility * (1.0 - min(1.0, seamRatio * 8.0)) +
                weights.continuity * continuity +
                weights.density * densityScore

            let metric = UVCandidateMetric(
                name: candidate.name,
                compositeScore: score,
                distortionPercent: report.overallScorePercent,
                seamCount: candMesh.seamEdges.count,
                islandCount: islands.count
            )
            metrics.append(metric)

            if bestResult == nil || score > bestResult!.winningCandidate.compositeScore {
                bestResult = UVSolveResult(
                    mesh: candMesh,
                    distortion: report,
                    winningCandidate: metric,
                    evaluatedCandidates: metrics
                )
            }
        }

        guard let final = bestResult else {
            throw QuadWrapError.solverFailed("No UV candidate succeeded.")
        }
        return UVSolveResult(
            mesh: final.mesh,
            distortion: final.distortion,
            winningCandidate: final.winningCandidate,
            evaluatedCandidates: metrics
        )
    }

    /// Unwraps only a specified subset of islands (used for fast speculative seam previews).
    public static func unwrapIslands(
        mesh: inout MeshData,
        islands: [UVIsland],
        fastPreview: Bool = false
    ) {
        for island in islands {
            for tIdx in island.triangleIndices {
                mesh.islandIDs[tIdx] = island.id
            }
            let localUVs = solveSingleIsland(mesh: mesh, island: island, fastPreview: fastPreview)
            for (localTriIdx, globalTriIdx) in island.triangleIndices.enumerated() {
                let lt = island.localTriangles[localTriIdx]
                mesh.cornerUVs[globalTriIdx * 3 + 0] = localUVs[Int(lt.x)]
                mesh.cornerUVs[globalTriIdx * 3 + 1] = localUVs[Int(lt.y)]
                mesh.cornerUVs[globalTriIdx * 3 + 2] = localUVs[Int(lt.z)]
            }
        }
    }

    private static func solveSingleIsland(
        mesh: MeshData,
        island: UVIsland,
        fastPreview: Bool
    ) -> [SIMD2<Float>] {
        let vCount = island.vertexCount
        let tCount = island.triangleCount
        guard vCount >= 3, tCount >= 1 else {
            return Array(repeating: .zero, count: vCount)
        }

        // Handle single-triangle islands analytically
        if tCount == 1 {
            let t = island.localTriangles[0]
            let p0 = mesh.positions[Int(island.localToGlobalVertex[Int(t.x)])]
            let p1 = mesh.positions[Int(island.localToGlobalVertex[Int(t.y)])]
            let p2 = mesh.positions[Int(island.localToGlobalVertex[Int(t.z)])]
            var out = Array(repeating: SIMD2<Float>.zero, count: vCount)
            let e1 = p1 - p0, e2 = p2 - p0
            let l1 = max(1e-6, simd_length(e1))
            let xA = e1 / l1
            let n = simd_cross(e1, e2)
            let yA = simd_length(n) > 1e-8 ? simd_cross(simd_normalize(n), xA) : SIMD3<Float>(0, 1, 0)
            out[Int(t.x)] = .zero
            out[Int(t.y)] = SIMD2<Float>(l1, 0)
            out[Int(t.z)] = SIMD2<Float>(simd_dot(e2, xA), simd_dot(e2, yA))
            return out
        }

        // Stage 1: ABF++ optimal angle projection
        let targetAngles = runABFPlusPlus(mesh: mesh, island: island, iterations: fastPreview ? 4 : 8)

        // Stage 2: LSCM sparse linear solve with farthest boundary pins
        var uvs = runLSCM(mesh: mesh, island: island, targetAngles: targetAngles)

        // Stage 3: Sander L2 stretch minimization & iterative anti-foldover relaxation
        let relaxIters = fastPreview ? 6 : (tCount > 12_000 ? 10 : 18)
        runStretchMinimizationAndRelaxation(mesh: mesh, island: island, uvs: &uvs, iterations: relaxIters)

        return uvs
    }

    /// Stage 1: ABF++ angle-based flattening target interior angles per triangle corner.
    private static func runABFPlusPlus(
        mesh: MeshData,
        island: UVIsland,
        iterations: Int
    ) -> [SIMD3<Double>] {
        let tCount = island.triangleCount
        let vCount = island.vertexCount
        var angles = Array(repeating: SIMD3<Double>(repeating: .pi / 3.0), count: tCount)

        // Initial 3D interior angles
        for (ti, tri) in island.localTriangles.enumerated() {
            let p0 = SIMD3<Double>(mesh.positions[Int(island.localToGlobalVertex[Int(tri.x)])])
            let p1 = SIMD3<Double>(mesh.positions[Int(island.localToGlobalVertex[Int(tri.y)])])
            let p2 = SIMD3<Double>(mesh.positions[Int(island.localToGlobalVertex[Int(tri.z)])])

            func angleAt(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ c: SIMD3<Double>) -> Double {
                let u = b - a, v = c - a
                let lu = simd_length(u), lv = simd_length(v)
                guard lu > 1e-10, lv > 1e-10 else { return .pi / 3.0 }
                return max(0.05, acos(simd_clamp(simd_dot(u / lu, v / lv), -0.9995, 0.9995)))
            }

            let a0 = angleAt(p0, p1, p2)
            let a1 = angleAt(p1, p2, p0)
            let a2 = max(0.05, .pi - a0 - a1)
            let sum = a0 + a1 + a2
            angles[ti] = SIMD3<Double>(a0, a1, a2) * (.pi / sum)
        }

        // Identify interior vertices (not on island boundary)
        var isBoundary = Array(repeating: false, count: vCount)
        for e in island.boundaryEdges {
            isBoundary[Int(e.v0)] = true
            isBoundary[Int(e.v1)] = true
        }

        var vertCorners = Array(repeating: [(tri: Int, corner: Int)](), count: vCount)
        for (ti, tri) in island.localTriangles.enumerated() {
            vertCorners[Int(tri.x)].append((ti, 0))
            vertCorners[Int(tri.y)].append((ti, 1))
            vertCorners[Int(tri.z)].append((ti, 2))
        }

        // Alternate wheel projection (sum = 2*pi around interior verts) and triangle projection (sum = pi)
        for _ in 0..<iterations {
            for v in 0..<vCount where !isBoundary[v] && !vertCorners[v].isEmpty {
                var sum = 0.0
                for (ti, c) in vertCorners[v] { sum += angles[ti][c] }
                if sum > 1e-8 {
                    let scale = (2.0 * .pi) / sum
                    for (ti, c) in vertCorners[v] {
                        angles[ti][c] = min(2.8, max(0.05, angles[ti][c] * scale))
                    }
                }
            }
            for ti in 0..<tCount {
                let s = angles[ti].x + angles[ti].y + angles[ti].z
                if s > 1e-8 {
                    angles[ti] *= (.pi / s)
                }
            }
        }
        return angles
    }

    /// Stage 2: Least Squares Conformal Maps (LSCM) with ABF++ angle-derived cotangent weights.
    private static func runLSCM(
        mesh: MeshData,
        island: UVIsland,
        targetAngles: [SIMD3<Double>]
    ) -> [SIMD2<Float>] {
        let vCount = island.vertexCount
        // Pick two farthest boundary vertices (or farthest overall if closed island) as pins
        var candidates: [UInt32] = []
        var bSet = Set<UInt32>()
        for e in island.boundaryEdges {
            bSet.insert(e.v0); bSet.insert(e.v1)
        }
        candidates = bSet.isEmpty ? Array(0..<UInt32(vCount)) : Array(bSet)

        let pSeed = mesh.positions[Int(island.localToGlobalVertex[Int(candidates[0])])]
        var pinA = candidates[0]
        var maxDistA: Float = -1
        for c in candidates {
            let d = simd_length_squared(mesh.positions[Int(island.localToGlobalVertex[Int(c)])] - pSeed)
            if d > maxDistA { maxDistA = d; pinA = c }
        }
        let posA = mesh.positions[Int(island.localToGlobalVertex[Int(pinA)])]
        var pinB = candidates.first(where: { $0 != pinA }) ?? pinA
        var maxDistB: Float = -1
        for c in candidates where c != pinA {
            let d = simd_length_squared(mesh.positions[Int(island.localToGlobalVertex[Int(c)])] - posA)
            if d > maxDistB { maxDistB = d; pinB = c }
        }

        // Map free vertices to 2 * freeCount variables (u, v)
        var freeIndex = Array(repeating: -1, count: vCount)
        var freeCount = 0
        for v in 0..<vCount where v != Int(pinA) && v != Int(pinB) {
            freeIndex[v] = freeCount
            freeCount += 1
        }
        if freeCount == 0 {
            var out = Array(repeating: SIMD2<Float>.zero, count: vCount)
            out[Int(pinB)] = SIMD2<Float>(1, 0)
            return out
        }

        let pinUV: [Int: SIMD2<Double>] = [
            Int(pinA): SIMD2<Double>(0, 0),
            Int(pinB): SIMD2<Double>(1, 0)
        ]

        let sysSize = freeCount * 2
        var builder = SparseMatrixBuilder(size: sysSize)
        var rhs = Array(repeating: 0.0, count: sysSize)

        for (ti, tri) in island.localTriangles.enumerated() {
            let idx = [Int(tri.x), Int(tri.y), Int(tri.z)]
            let p0 = SIMD3<Double>(mesh.positions[Int(island.localToGlobalVertex[idx[0]])])
            let p1 = SIMD3<Double>(mesh.positions[Int(island.localToGlobalVertex[idx[1]])])
            let p2 = SIMD3<Double>(mesh.positions[Int(island.localToGlobalVertex[idx[2]])])

            let e01 = p1 - p0
            let l01 = simd_length(e01)
            let e02 = p2 - p0
            let l02 = simd_length(e02)
            let area = 0.5 * simd_length(simd_cross(e01, e02))
            guard l01 > 1e-10, l02 > 1e-10, area > 1e-12 else { continue }

            // Reconstruct planar triangle using ABF++ target angle at corner 0 for reduced distortion
            let ang0 = targetAngles[ti].x
            let x0 = 0.0, y0 = 0.0
            let x1 = l01, y1 = 0.0
            let x2 = l02 * cos(ang0), y2 = l02 * sin(ang0)
            let denom = sqrt(max(1e-12, abs((x1 - x0) * (y2 - y0) - (x2 - x0) * (y1 - y0))))

            // Conformal matrix coefficients (Levy et al. LSCM): real & imag parts per vertex
            let wr = [(x2 - x1) / denom, (x0 - x2) / denom, (x1 - x0) / denom]
            let wi = [(y2 - y1) / denom, (y0 - y2) / denom, (y1 - y0) / denom]

            // Two complex linear equations (real & imag parts of conformal residual = 0)
            // Eq 0 (real): sum(wr * u - wi * v) = 0
            // Eq 1 (imag): sum(wi * u + wr * v) = 0
            for eq in 0..<2 {
                var rowCoeffs: [(varIdx: Int, coeff: Double)] = []
                var constTerm = 0.0

                for k in 0..<3 {
                    let v = idx[k]
                    let cu = eq == 0 ? wr[k] : wi[k]
                    let cv = eq == 0 ? -wi[k] : wr[k]

                    if let pinned = pinUV[v] {
                        constTerm += cu * pinned.x + cv * pinned.y
                    } else {
                        let f = freeIndex[v]
                        rowCoeffs.append((f * 2, cu))
                        rowCoeffs.append((f * 2 + 1, cv))
                    }
                }

                // Accumulate normal equations A^T * A and -A^T * b
                for (iVar, ci) in rowCoeffs {
                    rhs[iVar] -= ci * constTerm
                    for (jVar, cj) in rowCoeffs {
                        builder.add(iVar, jVar, ci * cj)
                    }
                }
            }
        }

        // Tiny Tikhonov stabilizer prevents rank deficiency on degenerate triangles
        for i in 0..<sysSize { builder.add(i, i, 1e-9) }

        let sol = builder.solvePCG(rhs: rhs, maxIterations: 500, tolerance: 1e-6)
        var result = Array(repeating: SIMD2<Float>.zero, count: vCount)
        result[Int(pinA)] = SIMD2<Float>(0, 0)
        result[Int(pinB)] = SIMD2<Float>(1, 0)
        for v in 0..<vCount where freeIndex[v] >= 0 {
            let f = freeIndex[v]
            result[v] = SIMD2<Float>(Float(sol[f * 2]), Float(sol[f * 2 + 1]))
        }
        return result
    }

    /// Stage 3: Sander L2 stretch-weighted iterative relaxation with anti-foldover guard.
    private static func runStretchMinimizationAndRelaxation(
        mesh: MeshData,
        island: UVIsland,
        uvs: inout [SIMD2<Float>],
        iterations: Int
    ) {
        let vCount = island.vertexCount
        var isBoundary = Array(repeating: false, count: vCount)
        for e in island.boundaryEdges {
            isBoundary[Int(e.v0)] = true
            isBoundary[Int(e.v1)] = true
        }

        var adjTris = Array(repeating: [Int](), count: vCount)
        var neighbors = Array(repeating: Set<Int>(), count: vCount)
        for (ti, tri) in island.localTriangles.enumerated() {
            let a = Int(tri.x), b = Int(tri.y), c = Int(tri.z)
            adjTris[a].append(ti); adjTris[b].append(ti); adjTris[c].append(ti)
            neighbors[a].insert(b); neighbors[a].insert(c)
            neighbors[b].insert(a); neighbors[b].insert(c)
            neighbors[c].insert(a); neighbors[c].insert(b)
        }

        // Precompute 3D edge weights (inverse square-root stretch target)
        for _ in 0..<iterations {
            // Per-triangle L2 stretch factor
            var triWeight = Array(repeating: Float(1.0), count: island.triangleCount)
            for (ti, tri) in island.localTriangles.enumerated() {
                let p0 = mesh.positions[Int(island.localToGlobalVertex[Int(tri.x)])]
                let p1 = mesh.positions[Int(island.localToGlobalVertex[Int(tri.y)])]
                let p2 = mesh.positions[Int(island.localToGlobalVertex[Int(tri.z)])]
                let area3D = max(1e-7, 0.5 * simd_length(simd_cross(p1 - p0, p2 - p0)))

                let u0 = uvs[Int(tri.x)], u1 = uvs[Int(tri.y)], u2 = uvs[Int(tri.z)]
                let d1 = u1 - u0, d2 = u2 - u0
                let area2D = max(1e-8, 0.5 * abs(d1.x * d2.y - d1.y * d2.x))
                let ratio = area3D / area2D
                triWeight[ti] = simd_clamp(sqrt(ratio), 0.35, 3.0)
            }

            let prevUVs = uvs
            for v in 0..<vCount where !isBoundary[v] && !neighbors[v].isEmpty {
                var accum = SIMD2<Float>.zero
                var wSum: Float = 0
                let pV = mesh.positions[Int(island.localToGlobalVertex[v])]

                // Weight each neighbor by 1 / 3D distance scaled by adjacent stretch
                for nb in neighbors[v] {
                    let pNb = mesh.positions[Int(island.localToGlobalVertex[nb])]
                    let dist3D = max(1e-5, simd_length(pNb - pV))
                    var localStretch: Float = 0
                    var count = 0
                    for ti in adjTris[v] {
                        let t = island.localTriangles[ti]
                        if Int(t.x) == nb || Int(t.y) == nb || Int(t.z) == nb {
                            localStretch += triWeight[ti]
                            count += 1
                        }
                    }
                    let w = (count > 0 ? localStretch / Float(count) : 1.0) / dist3D
                    accum += prevUVs[nb] * w
                    wSum += w
                }
                guard wSum > 1e-8 else { continue }
                let candidate = simd_mix(prevUVs[v], accum / wSum, SIMD2<Float>(repeating: 0.65))

                // Anti-foldover check: verify no incident triangle flips orientation
                var valid = true
                for ti in adjTris[v] {
                    let t = island.localTriangles[ti]
                    let a = Int(t.x) == v ? candidate : prevUVs[Int(t.x)]
                    let b = Int(t.y) == v ? candidate : prevUVs[Int(t.y)]
                    let c = Int(t.z) == v ? candidate : prevUVs[Int(t.z)]
                    let signedArea = (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
                    if signedArea <= 1e-10 {
                        valid = false
                        break
                    }
                }
                if valid {
                    uvs[v] = candidate
                }
            }
        }
    }
}

private extension SIMD3<Double> {
    init(_ f: SIMD3<Float>) {
        self.init(Double(f.x), Double(f.y), Double(f.z))
    }
}
