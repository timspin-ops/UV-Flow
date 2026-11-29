import Foundation
import simd

/// Compact UV island sub-mesh with local vertex mapping for independent solving.
public struct UVIsland: Sendable {
    public let id: Int32
    /// Indices into `MeshData.triangles`
    public let triangleIndices: [Int]
    /// Unique original 3D vertex indices present in this island (localIndex -> globalVertexIndex)
    public let localToGlobalVertex: [UInt32]
    /// Local triangles referencing `0 ..< localToGlobalVertex.count`
    public let localTriangles: [SIMD3<UInt32>]
    /// Boundary edges in local vertex indices
    public let boundaryEdges: [EdgeKey]

    public var vertexCount: Int { localToGlobalVertex.count }
    public var triangleCount: Int { localTriangles.count }
}

/// Memory-efficient indexed adjacency and quad-loop topology table.
public struct HalfEdgeTopology: Sendable {
    /// Edge -> adjacent triangle indices (1 for boundary, 2 for manifold interior, >2 non-manifold)
    public let edgeToTriangles: [EdgeKey: [Int]]
    /// Vertex -> incident edge keys
    public let vertexToEdges: [[EdgeKey]]
    /// Boundary edges (only 1 incident triangle)
    public let boundaryEdges: Set<EdgeKey>
    /// Quad-pair opposite edge mapping when quads are present or reconstructed
    public let oppositeEdgeInQuad: [EdgeKey: [EdgeKey]]
    /// Vertex valence count
    public let vertexValence: [Int]

    public init(mesh: MeshData) {
        var e2t: [EdgeKey: [Int]] = [:]
        e2t.reserveCapacity(mesh.triangleCount * 3 / 2)
        var v2eSet = Array(repeating: Set<EdgeKey>(), count: mesh.vertexCount)

        for (triIdx, tri) in mesh.triangles.enumerated() {
            let edges = [
                EdgeKey(tri.x, tri.y),
                EdgeKey(tri.y, tri.z),
                EdgeKey(tri.z, tri.x)
            ]
            for e in edges {
                e2t[e, default: []].append(triIdx)
                let a = Int(e.v0), b = Int(e.v1)
                if a < v2eSet.count { v2eSet[a].insert(e) }
                if b < v2eSet.count { v2eSet[b].insert(e) }
            }
        }

        var boundaries = Set<EdgeKey>()
        for (edge, tris) in e2t where tris.count == 1 {
            boundaries.insert(edge)
        }

        var v2e = Array(repeating: [EdgeKey](), count: mesh.vertexCount)
        var valence = Array(repeating: 0, count: mesh.vertexCount)
        for v in 0..<mesh.vertexCount {
            let arr = Array(v2eSet[v])
            v2e[v] = arr
            valence[v] = arr.count
        }

        var oppositeMap: [EdgeKey: [EdgeKey]] = [:]
        for q in mesh.quads {
            let e0 = EdgeKey(q.x, q.y)
            let e1 = EdgeKey(q.y, q.z)
            let e2 = EdgeKey(q.z, q.w)
            let e3 = EdgeKey(q.w, q.x)
            oppositeMap[e0, default: []].append(e2)
            oppositeMap[e2, default: []].append(e0)
            oppositeMap[e1, default: []].append(e3)
            oppositeMap[e3, default: []].append(e1)
        }

        self.edgeToTriangles = e2t
        self.vertexToEdges = v2e
        self.boundaryEdges = boundaries
        self.oppositeEdgeInQuad = oppositeMap
        self.vertexValence = valence
    }

    /// Splits the mesh into connected UV islands across all `seamEdges`.
    public func extractIslands(mesh: MeshData, seamEdges: Set<EdgeKey>) -> [UVIsland] {
        let triCount = mesh.triangleCount
        guard triCount > 0 else { return [] }

        var visited = Array(repeating: false, count: triCount)
        var islands: [UVIsland] = []
        var nextID: Int32 = 0
        var queue: [Int] = []
        queue.reserveCapacity(1024)

        for startTri in 0..<triCount where !visited[startTri] {
            visited[startTri] = true
            queue.removeAll(keepingCapacity: true)
            queue.append(startTri)
            var head = 0
            var islandTris: [Int] = []

            while head < queue.count {
                let t = queue[head]
                head += 1
                islandTris.append(t)

                let tri = mesh.triangles[t]
                let edges = [
                    EdgeKey(tri.x, tri.y),
                    EdgeKey(tri.y, tri.z),
                    EdgeKey(tri.z, tri.x)
                ]
                for e in edges where !seamEdges.contains(e) {
                    if let neighbors = edgeToTriangles[e] {
                        for n in neighbors where !visited[n] {
                            visited[n] = true
                            queue.append(n)
                        }
                    }
                }
            }

            var globalToLocal: [UInt32: UInt32] = [:]
            var localToGlobal: [UInt32] = []
            var localTris: [SIMD3<UInt32>] = []
            localTris.reserveCapacity(islandTris.count)
            var localEdgeCounts: [EdgeKey: Int] = [:]

            func localVertex(_ g: UInt32) -> UInt32 {
                if let existing = globalToLocal[g] { return existing }
                let idx = UInt32(localToGlobal.count)
                globalToLocal[g] = idx
                localToGlobal.append(g)
                return idx
            }

            for tIdx in islandTris {
                let tri = mesh.triangles[tIdx]
                let l0 = localVertex(tri.x)
                let l1 = localVertex(tri.y)
                let l2 = localVertex(tri.z)
                localTris.append(SIMD3<UInt32>(l0, l1, l2))
                localEdgeCounts[EdgeKey(l0, l1), default: 0] += 1
                localEdgeCounts[EdgeKey(l1, l2), default: 0] += 1
                localEdgeCounts[EdgeKey(l2, l0), default: 0] += 1
            }

            let islandBoundaries = localEdgeCounts.compactMap { $0.value == 1 ? $0.key : nil }
            islands.append(
                UVIsland(
                    id: nextID,
                    triangleIndices: islandTris,
                    localToGlobalVertex: localToGlobal,
                    localTriangles: localTris,
                    boundaryEdges: islandBoundaries
                )
            )
            nextID += 1
        }
        return islands
    }

    /// Dijkstra shortest edge path between two vertices for crisp Apple Pencil seam snapping.
    public func shortestEdgePath(
        from start: UInt32,
        to goal: UInt32,
        mesh: MeshData,
        maxVisited: Int = 6000
    ) -> [EdgeKey] {
        if start == goal { return [] }
        let n = mesh.vertexCount
        guard Int(start) < n, Int(goal) < n else { return [] }

        var dist: [UInt32: Float] = [start: 0]
        var prevEdge: [UInt32: (parent: UInt32, edge: EdgeKey)] = [:]
        var visited = Set<UInt32>()
        var frontier: [(v: UInt32, cost: Float)] = [(start, 0)]

        while !frontier.isEmpty && visited.count < maxVisited {
            // Simple linear pop-min keeps zero heap boilerplate and stays tiny for local pencil strokes.
            var bestIdx = 0
            for i in 1..<frontier.count where frontier[i].cost < frontier[bestIdx].cost {
                bestIdx = i
            }
            let current = frontier.swapRemove(at: bestIdx)
            if current.v == goal { break }
            if visited.contains(current.v) { continue }
            visited.insert(current.v)

            let pCur = mesh.positions[Int(current.v)]
            for edge in vertexToEdges[Int(current.v)] {
                let nb = edge.v0 == current.v ? edge.v1 : edge.v0
                if visited.contains(nb) { continue }
                let len = simd_length(mesh.positions[Int(nb)] - pCur)
                // Slight preference for quad-flow edges (edges present in quad opposite map)
                let quadBonus: Float = oppositeEdgeInQuad[edge] != nil ? 0.88 : 1.0
                let cand = current.cost + max(len, 1e-5) * quadBonus
                if cand < (dist[nb] ?? .infinity) {
                    dist[nb] = cand
                    prevEdge[nb] = (current.v, edge)
                    frontier.append((nb, cand))
                }
            }
        }

        guard prevEdge[goal] != nil else { return [] }
        var path: [EdgeKey] = []
        var cur = goal
        while let step = prevEdge[cur] {
            path.append(step.edge)
            cur = step.parent
            if cur == start { break }
        }
        return path.reversed()
    }

    /// Walks across opposite quad edges for double-tap seam loops.
    public func traceQuadEdgeLoop(startingAt seed: EdgeKey, maxSteps: Int = 512) -> [EdgeKey] {
        var result: [EdgeKey] = [seed]
        var visited: Set<EdgeKey> = [seed]

        func walk(from start: EdgeKey) {
            var current = start
            for _ in 0..<maxSteps {
                guard let candidates = oppositeEdgeInQuad[current] else { break }
                guard let next = candidates.first(where: { !visited.contains($0) }) else { break }
                visited.insert(next)
                result.append(next)
                current = next
            }
        }

        // Walk both directions from seed edge
        if let pair = oppositeEdgeInQuad[seed] {
            if let firstDir = pair.first, !visited.contains(firstDir) {
                visited.insert(firstDir)
                result.append(firstDir)
                walk(from: firstDir)
            }
            if pair.count > 1 {
                let secondDir = pair[1]
                if !visited.contains(secondDir) {
                    visited.insert(secondDir)
                    result.insert(secondDir, at: 0)
                    walk(from: secondDir)
                }
            }
        }
        return result
    }

    /// Traces edges along a 3D swipe direction from a starting vertex.
    public func traceDirectionalFlow(
        from startVertex: UInt32,
        direction: SIMD3<Float>,
        mesh: MeshData,
        steps: Int = 12
    ) -> [EdgeKey] {
        let dirNorm = simd_length(direction) > 1e-6 ? simd_normalize(direction) : SIMD3<Float>(1, 0, 0)
        var currentV = startVertex
        var currentDir = dirNorm
        var visitedEdges = Set<EdgeKey>()
        var path: [EdgeKey] = []

        for _ in 0..<steps {
            guard Int(currentV) < vertexToEdges.count else { break }
            let p0 = mesh.positions[Int(currentV)]
            var bestEdge: EdgeKey?
            var bestNextV: UInt32 = currentV
            var bestDot: Float = 0.35

            for e in vertexToEdges[Int(currentV)] where !visitedEdges.contains(e) {
                let nb = e.v0 == currentV ? e.v1 : e.v0
                let v = mesh.positions[Int(nb)] - p0
                let len = simd_length(v)
                guard len > 1e-6 else { continue }
                let d = simd_dot(v / len, currentDir)
                if d > bestDot {
                    bestDot = d
                    bestEdge = e
                    bestNextV = nb
                }
            }

            guard let chosen = bestEdge else { break }
            visitedEdges.insert(chosen)
            path.append(chosen)
            let stepVec = mesh.positions[Int(bestNextV)] - p0
            if simd_length(stepVec) > 1e-6 {
                currentDir = simd_normalize(stepVec)
            }
            currentV = bestNextV
        }
        return path
    }
}

private extension Array {
    mutating func swapRemove(at index: Int) -> Element {
        let item = self[index]
        if index != count - 1 {
            self[index] = self[count - 1]
        }
        removeLast()
        return item
    }
}
