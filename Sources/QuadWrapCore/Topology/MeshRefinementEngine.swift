import Foundation
import simd

/// Target mesh resolution presets for post-reconstruction density control (Phase 5).
public enum MeshResolutionPreset: Int, CaseIterable, Codable, Sendable {
    case v10k  = 10_000
    case v25k  = 25_000
    case v50k  = 50_000
    case v100k = 100_000
    case v250k = 250_000
    case v500k = 500_000
    case v1M   = 1_000_000

    public var label: String {
        rawValue >= 1_000_000 ? "1M vertices" : "\(rawValue / 1000)k vertices"
    }
}

/// Watertight Loop subdivision, manifold-safe edge-collapse decimation, Taubin smoothing,
/// and interactive Add/Remove Vertex-Node editing (Phase 5).
public enum MeshRefinementEngine {

    /// Volume-preserving Taubin smoothing (`lambda = 0.45`, `mu = -0.47`).
    public static func smoothTaubin(mesh: MeshData, iterations: Int = 4) -> MeshData {
        var pos = mesh.positions
        var adj = Array(repeating: Set<Int>(), count: pos.count)
        for tri in mesh.triangles {
            let a = Int(tri.x), b = Int(tri.y), c = Int(tri.z)
            adj[a].insert(b); adj[a].insert(c)
            adj[b].insert(a); adj[b].insert(c)
            adj[c].insert(a); adj[c].insert(b)
        }
        for step in 0..<max(0, iterations) {
            let lam: Float = (step % 2 == 0) ? 0.45 : -0.47
            var next = pos
            for vi in 0..<pos.count {
                let nbs = adj[vi]
                guard !nbs.isEmpty else { continue }
                var sum = SIMD3<Float>(repeating: 0)
                for nb in nbs { sum += pos[nb] }
                let avg = sum / Float(nbs.count)
                next[vi] = pos[vi] + (avg - pos[vi]) * lam
            }
            pos = next
        }
        var out = mesh
        out.positions = pos
        out.computeVertexNormals()
        return out
    }

    /// Watertight 1-to-4 Loop subdivision preserving UVs, seams, and island IDs.
    public static func subdivideLoop(mesh: MeshData) -> MeshData {
        var positions = mesh.positions
        var edgeOpp: [EdgeKey: [Int]] = [:]
        var adj = Array(repeating: Set<Int>(), count: positions.count)

        for tri in mesh.triangles {
            let a = Int(tri.x), b = Int(tri.y), c = Int(tri.z)
            adj[a].insert(b); adj[a].insert(c)
            adj[b].insert(a); adj[b].insert(c)
            adj[c].insert(a); adj[c].insert(b)
            edgeOpp[EdgeKey(tri.x, tri.y), default: []].append(c)
            edgeOpp[EdgeKey(tri.y, tri.z), default: []].append(a)
            edgeOpp[EdgeKey(tri.z, tri.x), default: []].append(b)
        }

        // Loop vertex relaxation for existing vertices
        for vi in 0..<mesh.positions.count {
            let nbs = adj[vi]
            let n = nbs.count
            guard n >= 3 else { continue }
            let beta: Float = (n == 3) ? (3.0 / 16.0) : (3.0 / (8.0 * Float(n)))
            var sum = SIMD3<Float>(repeating: 0)
            for nb in nbs { sum += mesh.positions[nb] }
            positions[vi] = mesh.positions[vi] * (1.0 - Float(n) * beta) + sum * beta
        }

        var edgeMid: [EdgeKey: UInt32] = [:]
        func midpoint(_ u: UInt32, _ v: UInt32) -> UInt32 {
            let ek = EdgeKey(u, v)
            if let existing = edgeMid[ek] { return existing }
            let pu = mesh.positions[Int(u)], pv = mesh.positions[Int(v)]
            let opps = edgeOpp[ek] ?? []
            let p: SIMD3<Float>
            if opps.count == 2 {
                p = 0.375 * (pu + pv) + 0.125 * (mesh.positions[opps[0]] + mesh.positions[opps[1]])
            } else {
                p = 0.5 * (pu + pv)
            }
            let id = UInt32(positions.count)
            positions.append(p)
            edgeMid[ek] = id
            return id
        }

        var newTris: [SIMD3<UInt32>] = []
        var newUVs: [SIMD2<Float>] = []
        var newIslands: [Int32] = []
        var newSeams = Set<EdgeKey>()
        newTris.reserveCapacity(mesh.triangleCount * 4)
        newUVs.reserveCapacity(mesh.triangleCount * 12)
        newIslands.reserveCapacity(mesh.triangleCount * 4)

        for (ti, tri) in mesh.triangles.enumerated() {
            let a = tri.x, b = tri.y, c = tri.z
            let ab = midpoint(a, b), bc = midpoint(b, c), ca = midpoint(c, a)
            let ua = mesh.cornerUVs[ti * 3 + 0]
            let ub = mesh.cornerUVs[ti * 3 + 1]
            let uc = mesh.cornerUVs[ti * 3 + 2]
            let uab = 0.5 * (ua + ub), ubc = 0.5 * (ub + uc), uca = 0.5 * (uc + ua)
            let isl = ti < mesh.islandIDs.count ? mesh.islandIDs[ti] : 0

            newTris.append(contentsOf: [
                SIMD3<UInt32>(a, ab, ca),
                SIMD3<UInt32>(ab, b, bc),
                SIMD3<UInt32>(ca, bc, c),
                SIMD3<UInt32>(ab, bc, ca)
            ])
            newUVs.append(contentsOf: [ua, uab, uca, uab, ub, ubc, uca, ubc, uc, uab, ubc, uca])
            newIslands.append(contentsOf: [isl, isl, isl, isl])

            if mesh.seamEdges.contains(EdgeKey(a, b)) { newSeams.insert(EdgeKey(a, ab)); newSeams.insert(EdgeKey(ab, b)) }
            if mesh.seamEdges.contains(EdgeKey(b, c)) { newSeams.insert(EdgeKey(b, bc)); newSeams.insert(EdgeKey(bc, c)) }
            if mesh.seamEdges.contains(EdgeKey(c, a)) { newSeams.insert(EdgeKey(c, ca)); newSeams.insert(EdgeKey(ca, a)) }
        }

        return MeshData(
            name: mesh.name,
            positions: positions,
            cornerUVs: newUVs,
            triangles: newTris,
            seamEdges: newSeams,
            islandIDs: newIslands,
            islandPriorities: mesh.islandPriorities,
            islandTransforms: mesh.islandTransforms
        )
    }

    /// Inserts a new vertex/node inside `triangleIndex` via watertight 1-to-3 face poke.
    public static func addVertex(
        to mesh: MeshData,
        triangleIndex: Int,
        position: SIMD3<Float>,
        barycentric: SIMD3<Float>
    ) -> MeshData? {
        guard triangleIndex >= 0 && triangleIndex < mesh.triangleCount else { return nil }
        var positions = mesh.positions
        let newV = UInt32(positions.count)
        positions.append(position)

        let tri = mesh.triangles[triangleIndex]
        let ua = mesh.cornerUVs[triangleIndex * 3 + 0]
        let ub = mesh.cornerUVs[triangleIndex * 3 + 1]
        let uc = mesh.cornerUVs[triangleIndex * 3 + 2]
        let w = simd_max(barycentric, SIMD3<Float>(repeating: 0.01))
        let wSum = max(1e-6, w.x + w.y + w.z)
        let unew = (ua * w.x + ub * w.y + uc * w.z) / wSum

        var newTris: [SIMD3<UInt32>] = []
        var newUVs: [SIMD2<Float>] = []
        var newIslands: [Int32] = []
        newTris.reserveCapacity(mesh.triangleCount + 2)
        newUVs.reserveCapacity((mesh.triangleCount + 2) * 3)
        newIslands.reserveCapacity(mesh.triangleCount + 2)

        for (ti, t) in mesh.triangles.enumerated() {
            let isl = ti < mesh.islandIDs.count ? mesh.islandIDs[ti] : 0
            if ti != triangleIndex {
                newTris.append(t)
                newUVs.append(mesh.cornerUVs[ti * 3 + 0])
                newUVs.append(mesh.cornerUVs[ti * 3 + 1])
                newUVs.append(mesh.cornerUVs[ti * 3 + 2])
                newIslands.append(isl)
            } else {
                newTris.append(SIMD3<UInt32>(tri.x, tri.y, newV))
                newTris.append(SIMD3<UInt32>(tri.y, tri.z, newV))
                newTris.append(SIMD3<UInt32>(tri.z, tri.x, newV))
                newUVs.append(contentsOf: [ua, ub, unew, ub, uc, unew, uc, ua, unew])
                newIslands.append(contentsOf: [isl, isl, isl])
            }
        }

        return MeshData(
            name: mesh.name,
            positions: positions,
            cornerUVs: newUVs,
            triangles: newTris,
            seamEdges: mesh.seamEdges,
            islandIDs: newIslands,
            islandPriorities: mesh.islandPriorities,
            islandTransforms: mesh.islandTransforms
        )
    }

    /// Removes `vertexIndex` via shortest manifold-safe incident edge collapse (link condition `shared == 2`).
    public static func removeVertex(from mesh: MeshData, vertexIndex: Int) -> MeshData? {
        guard vertexIndex >= 0 && vertexIndex < mesh.vertexCount && mesh.triangleCount > 12 else { return nil }
        var adj = Array(repeating: Set<Int>(), count: mesh.vertexCount)
        var edgeCount: [EdgeKey: Int] = [:]
        for t in mesh.triangles {
            let a = Int(t.x), b = Int(t.y), c = Int(t.z)
            adj[a].insert(b); adj[a].insert(c)
            adj[b].insert(a); adj[b].insert(c)
            adj[c].insert(a); adj[c].insert(b)
            edgeCount[EdgeKey(t.x, t.y), default: 0] += 1
            edgeCount[EdgeKey(t.y, t.z), default: 0] += 1
            edgeCount[EdgeKey(t.z, t.x), default: 0] += 1
        }
        var bestTarget = -1
        var bestDist = Float.greatestFiniteMagnitude
        for nb in adj[vertexIndex] {
            guard edgeCount[EdgeKey(UInt32(vertexIndex), UInt32(nb))] == 2 else { continue }
            guard adj[vertexIndex].intersection(adj[nb]).count == 2 else { continue }
            let d = simd_length(mesh.positions[vertexIndex] - mesh.positions[nb])
            if d < bestDist { bestDist = d; bestTarget = nb }
        }
        guard bestTarget >= 0 else { return nil }

        var pos = mesh.positions
        pos[bestTarget] = 0.5 * (pos[vertexIndex] + pos[bestTarget])
        var remap = Array(repeating: Int32(-1), count: pos.count)
        var newPos: [SIMD3<Float>] = []
        newPos.reserveCapacity(pos.count - 1)
        for i in 0..<pos.count where i != vertexIndex {
            remap[i] = Int32(newPos.count)
            newPos.append(pos[i])
        }
        let targetMapped = UInt32(remap[bestTarget])
        var newTris: [SIMD3<UInt32>] = []
        var newUVs: [SIMD2<Float>] = []
        var newIslands: [Int32] = []
        for (ti, t) in mesh.triangles.enumerated() {
            let r0 = Int(t.x) == vertexIndex ? targetMapped : UInt32(remap[Int(t.x)])
            let r1 = Int(t.y) == vertexIndex ? targetMapped : UInt32(remap[Int(t.y)])
            let r2 = Int(t.z) == vertexIndex ? targetMapped : UInt32(remap[Int(t.z)])
            if r0 == r1 || r1 == r2 || r2 == r0 { continue }
            newTris.append(SIMD3<UInt32>(r0, r1, r2))
            newUVs.append(contentsOf: [mesh.cornerUVs[ti * 3 + 0], mesh.cornerUVs[ti * 3 + 1], mesh.cornerUVs[ti * 3 + 2]])
            newIslands.append(ti < mesh.islandIDs.count ? mesh.islandIDs[ti] : 0)
        }
        guard newTris.count >= 4 else { return nil }
        return MeshData(
            name: mesh.name,
            positions: newPos,
            cornerUVs: newUVs,
            triangles: newTris,
            islandIDs: newIslands,
            islandPriorities: mesh.islandPriorities,
            islandTransforms: mesh.islandTransforms
        )
    }

    /// Batch manifold-safe edge-collapse decimation toward `targetVertices`.
    public static func decimate(mesh: MeshData, targetVertices: Int) -> MeshData {
        var cur = mesh
        let goal = max(12, targetVertices)
        while cur.vertexCount > goal {
            var adj = Array(repeating: Set<Int>(), count: cur.vertexCount)
            var edgeCount: [EdgeKey: Int] = [:]
            for t in cur.triangles {
                let a = Int(t.x), b = Int(t.y), c = Int(t.z)
                adj[a].insert(b); adj[a].insert(c)
                adj[b].insert(a); adj[b].insert(c)
                adj[c].insert(a); adj[c].insert(b)
                edgeCount[EdgeKey(t.x, t.y), default: 0] += 1
                edgeCount[EdgeKey(t.y, t.z), default: 0] += 1
                edgeCount[EdgeKey(t.z, t.x), default: 0] += 1
            }
            var candidates: [(Float, Int, Int)] = []
            for (ek, cnt) in edgeCount where cnt == 2 {
                let u = Int(ek.v0), v = Int(ek.v1)
                if adj[u].intersection(adj[v]).count == 2 {
                    candidates.append((simd_length(cur.positions[u] - cur.positions[v]), u, v))
                }
            }
            if candidates.isEmpty { break }
            candidates.sort { $0.0 < $1.0 }

            var touched = Set<Int>()
            var collapseTo = Array(repeating: -1, count: cur.vertexCount)
            var pos = cur.positions
            var batch = 0
            let needed = cur.vertexCount - goal
            for (_, u, v) in candidates {
                if batch >= needed { break }
                if touched.contains(u) || touched.contains(v) { continue }
                if adj[u].contains(where: { touched.contains($0) }) || adj[v].contains(where: { touched.contains($0) }) { continue }
                touched.insert(u); touched.insert(v)
                touched.formUnion(adj[u]); touched.formUnion(adj[v])
                collapseTo[u] = v
                pos[v] = 0.5 * (pos[u] + pos[v])
                batch += 1
            }
            if batch == 0 { break }

            var remap = Array(repeating: Int32(-1), count: pos.count)
            var newPos: [SIMD3<Float>] = []
            for i in 0..<pos.count where collapseTo[i] < 0 {
                remap[i] = Int32(newPos.count)
                newPos.append(pos[i])
            }
            var newTris: [SIMD3<UInt32>] = []
            var newUVs: [SIMD2<Float>] = []
            var newIslands: [Int32] = []
            for (ti, t) in cur.triangles.enumerated() {
                let a = Int(t.x), b = Int(t.y), c = Int(t.z)
                let m0 = UInt32(collapseTo[a] >= 0 ? remap[collapseTo[a]] : remap[a])
                let m1 = UInt32(collapseTo[b] >= 0 ? remap[collapseTo[b]] : remap[b])
                let m2 = UInt32(collapseTo[c] >= 0 ? remap[collapseTo[c]] : remap[c])
                if m0 == m1 || m1 == m2 || m2 == m0 { continue }
                newTris.append(SIMD3<UInt32>(m0, m1, m2))
                newUVs.append(contentsOf: [cur.cornerUVs[ti * 3 + 0], cur.cornerUVs[ti * 3 + 1], cur.cornerUVs[ti * 3 + 2]])
                newIslands.append(ti < cur.islandIDs.count ? cur.islandIDs[ti] : 0)
            }
            if newTris.count < 4 { break }
            cur = MeshData(
                name: cur.name,
                positions: newPos,
                cornerUVs: newUVs,
                triangles: newTris,
                islandIDs: newIslands,
                islandPriorities: cur.islandPriorities,
                islandTransforms: cur.islandTransforms
            )
        }
        return cur
    }
}
