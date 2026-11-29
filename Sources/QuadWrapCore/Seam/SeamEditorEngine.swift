import Foundation
import simd

/// Manages direct 3D seam gestures, undo/redo stack, UV Lock enforcement, and fast localized speculative previews.
public final class SeamEditorEngine {
    public private(set) var undoStack: [Set<EdgeKey>] = []
    public private(set) var redoStack: [Set<EdgeKey>] = []
    private let maxUndoDepth = 15

    public init() {}

    /// Builds edge path from Apple Pencil 3D vertex stroke using geodesic edge-snapping.
    public func buildStrokeSeam(
        vertexSequence: [UInt32],
        mesh: MeshData,
        topology: HalfEdgeTopology
    ) -> [EdgeKey] {
        guard vertexSequence.count >= 2 else { return [] }
        var edges: [EdgeKey] = []
        for i in 0..<(vertexSequence.count - 1) {
            let segment = topology.shortestEdgePath(
                from: vertexSequence[i],
                to: vertexSequence[i + 1],
                mesh: mesh
            )
            edges.append(contentsOf: segment)
        }
        return edges
    }

    /// Computes a localized speculative seam preview BEFORE applying changes to the mesh.
    /// Only re-solves islands touched by the proposed seam delta for instant feedback on iPad 6th Gen.
    public func previewSeamChange(
        mesh: MeshData,
        topology: HalfEdgeTopology,
        addEdges: Set<EdgeKey> = [],
        removeEdges: Set<EdgeKey> = []
    ) throws -> SeamPreviewResult {
        try mesh.assertUnlocked(for: "preview seam changes")

        let currentReport = DistortionAnalyzer.analyze(mesh: mesh)
        var previewMesh = mesh
        previewMesh.seamEdges.formUnion(addEdges)
        previewMesh.seamEdges.subtract(removeEdges)

        // Identify affected triangles & islands
        var touchedTris = Set<Int>()
        for edge in addEdges.union(removeEdges) {
            if let tris = topology.edgeToTriangles[edge] {
                touchedTris.formUnion(tris)
            }
        }
        let touchedOldIslands = Set(touchedTris.compactMap { $0 < mesh.islandIDs.count ? mesh.islandIDs[$0] : nil })

        let newIslands = topology.extractIslands(mesh: previewMesh, seamEdges: previewMesh.seamEdges)
        let affectedNewIslands = newIslands.filter { island in
            island.triangleIndices.contains { triIdx in
                touchedTris.contains(triIdx) ||
                (triIdx < mesh.islandIDs.count && touchedOldIslands.contains(mesh.islandIDs[triIdx]))
            }
        }

        // Only solve affected islands (fallback to all if nothing matched)
        let islandsToSolve = affectedNewIslands.isEmpty ? newIslands : affectedNewIslands
        UVSolver.unwrapIslands(mesh: &previewMesh, islands: islandsToSolve, fastPreview: true)
        UVPacker.pack(mesh: &previewMesh, islands: newIslands, equalTexelDensity: true)

        let projectedReport = DistortionAnalyzer.analyze(mesh: previewMesh)
        return SeamPreviewResult(
            proposedAdded: addEdges,
            proposedRemoved: removeEdges,
            currentScorePercent: currentReport.overallScorePercent,
            projectedScorePercent: projectedReport.overallScorePercent,
            affectedIslandIDs: Set(islandsToSolve.map(\.id)),
            previewMesh: previewMesh,
            previewReport: projectedReport
        )
    }

    /// Commits a previewed seam change and records an undo snapshot.
    public func commitSeamChange(
        currentMesh: inout MeshData,
        preview: SeamPreviewResult
    ) throws {
        try currentMesh.assertUnlocked(for: "commit seam changes")
        pushUndo(currentMesh.seamEdges)
        redoStack.removeAll()
        currentMesh = preview.previewMesh
    }

    public func undo(mesh: inout MeshData, topology: HalfEdgeTopology, mode: SurfaceMode) throws -> UVSolveResult? {
        try mesh.assertUnlocked(for: "undo seams")
        guard let prevSeams = undoStack.popLast() else { return nil }
        redoStack.append(mesh.seamEdges)
        return try UVSolver.generateUVs(mesh: mesh, mode: mode, topology: topology, existingSeamEdges: prevSeams)
    }

    public func redo(mesh: inout MeshData, topology: HalfEdgeTopology, mode: SurfaceMode) throws -> UVSolveResult? {
        try mesh.assertUnlocked(for: "redo seams")
        guard let nextSeams = redoStack.popLast() else { return nil }
        pushUndo(mesh.seamEdges)
        return try UVSolver.generateUVs(mesh: mesh, mode: mode, topology: topology, existingSeamEdges: nextSeams)
    }

    public func trimHistoryForMemoryWarning() {
        if undoStack.count > 5 {
            undoStack.removeFirst(undoStack.count - 5)
        }
        if redoStack.count > 3 {
            redoStack.removeFirst(redoStack.count - 3)
        }
    }

    private func pushUndo(_ seams: Set<EdgeKey>) {
        undoStack.append(seams)
        if undoStack.count > maxUndoDepth {
            undoStack.removeFirst()
        }
    }
}
