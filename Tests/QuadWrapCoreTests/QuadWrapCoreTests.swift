import XCTest
import simd
@testable import QuadWrapCore

final class QuadWrapCoreTests: XCTestCase {

    private func makeOpenBoxMesh() -> MeshData {
        // 5-face open cube (bottom + 4 walls) with 8 vertices, 10 triangles
        let positions: [SIMD3<Float>] = [
            SIMD3(-1, 0, -1), SIMD3(1, 0, -1), SIMD3(1, 0, 1), SIMD3(-1, 0, 1),
            SIMD3(-1, 2, -1), SIMD3(1, 2, -1), SIMD3(1, 2, 1), SIMD3(-1, 2, 1)
        ]
        let triangles: [SIMD3<UInt32>] = [
            SIMD3(0, 1, 2), SIMD3(0, 2, 3), // bottom
            SIMD3(0, 1, 5), SIMD3(0, 5, 4), // back
            SIMD3(1, 2, 6), SIMD3(1, 6, 5), // right
            SIMD3(2, 3, 7), SIMD3(2, 7, 6), // front
            SIMD3(3, 0, 4), SIMD3(3, 4, 7)  // left
        ]
        let quads: [SIMD4<UInt32>] = [
            SIMD4(0, 1, 2, 3),
            SIMD4(0, 1, 5, 4),
            SIMD4(1, 2, 6, 5),
            SIMD4(2, 3, 7, 6),
            SIMD4(3, 0, 4, 7)
        ]
        return MeshData(name: "OpenBox", positions: positions, triangles: triangles, quads: quads)
    }

    func testDistortionClassification() {
        let positions: [SIMD3<Float>] = [
            SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(1, 1, 0), SIMD3(0, 1, 0)
        ]
        let tris: [SIMD3<UInt32>] = [SIMD3(0, 1, 2), SIMD3(0, 2, 3)]

        // Identity UVs -> Good (Green)
        let goodUVs: [SIMD2<Float>] = [
            SIMD2(0, 0), SIMD2(1, 0), SIMD2(1, 1),
            SIMD2(0, 0), SIMD2(1, 1), SIMD2(0, 1)
        ]
        let goodMesh = MeshData(positions: positions, cornerUVs: goodUVs, triangles: tris)
        let goodReport = DistortionAnalyzer.analyze(mesh: goodMesh)
        XCTAssertEqual(goodReport.goodCount, 2)
        XCTAssertLessThan(goodReport.overallScorePercent, 0.5)

        // Anisotropically stretched UVs (3x in U, 1x in V) -> Severe Stretch (Red)
        let stretchUVs: [SIMD2<Float>] = [
            SIMD2(0, 0), SIMD2(3, 0), SIMD2(3, 1),
            SIMD2(0, 0), SIMD2(3, 1), SIMD2(0, 1)
        ]
        let stretchMesh = MeshData(positions: positions, cornerUVs: stretchUVs, triangles: tris)
        let stretchReport = DistortionAnalyzer.analyze(mesh: stretchMesh)
        XCTAssertEqual(stretchReport.severeCount, 2)
        XCTAssertGreaterThan(stretchReport.overallScorePercent, 20.0)
    }

    func testMultiCandidateUVSolveAndPacking() throws {
        let mesh = makeOpenBoxMesh()
        let result = try UVSolver.generateUVs(mesh: mesh, mode: .balanced)
        XCTAssertGreaterThanOrEqual(result.evaluatedCandidates.count, 1)
        XCTAssertEqual(result.mesh.cornerUVs.count, mesh.triangleCount * 3)
        for uv in result.mesh.cornerUVs {
            XCTAssertFalse(uv.x.isNaN || uv.y.isNaN)
            XCTAssertGreaterThanOrEqual(uv.x, 0.0)
            XCTAssertLessThanOrEqual(uv.x, 1.0)
            XCTAssertGreaterThanOrEqual(uv.y, 0.0)
            XCTAssertLessThanOrEqual(uv.y, 1.0)
        }
    }

    func testSpeculativeSeamPreviewAndUVLock() throws {
        var mesh = makeOpenBoxMesh()
        let solve = try UVSolver.generateUVs(mesh: mesh, mode: .singleSurface)
        mesh = solve.mesh
        let topo = HalfEdgeTopology(mesh: mesh)
        let editor = SeamEditorEngine()

        let verticalCut = Set([EdgeKey(0, 4), EdgeKey(1, 5)])
        let preview = try editor.previewSeamChange(mesh: mesh, topology: topo, addEdges: verticalCut)
        XCTAssertEqual(preview.proposedAdded, verticalCut)
        try editor.commitSeamChange(currentMesh: &mesh, preview: preview)

        // Lock UVs and verify mutation is blocked while UV checksum stays immutable
        mesh.lockUVs()
        let lockedChecksum = mesh.computeUVChecksum()
        XCTAssertThrowsError(try editor.previewSeamChange(mesh: mesh, topology: topo, addEdges: [EdgeKey(2, 6)]))
        XCTAssertEqual(mesh.computeUVChecksum(), lockedChecksum)
    }

    func testPriorityPackerScaling() {
        var mesh = makeOpenBoxMesh()
        mesh.seamEdges = [EdgeKey(0, 1), EdgeKey(1, 2), EdgeKey(2, 3), EdgeKey(3, 0)]
        let topo = HalfEdgeTopology(mesh: mesh)
        let islands = topo.extractIslands(mesh: mesh, seamEdges: mesh.seamEdges)
        UVSolver.unwrapIslands(mesh: &mesh, islands: islands)
        mesh.islandPriorities[0] = IslandPriority(category: .face, scale: .x4)
        UVPacker.pack(mesh: &mesh, islands: islands, equalTexelDensity: true)
        for uv in mesh.cornerUVs {
            XCTAssertGreaterThanOrEqual(uv.x, 0.0)
            XCTAssertLessThanOrEqual(uv.x, 1.0)
        }
    }

    func testOBJAndGLBRoundTripPreservesApprovedUVs() throws {
        let solved = try UVSolver.generateUVs(mesh: makeOpenBoxMesh(), mode: .balanced).mesh
        let objText = OBJCodec.exportString(mesh: solved)
        let reparsedOBJ = try OBJCodec.parse(objString: objText)
        XCTAssertEqual(reparsedOBJ.triangleCount, solved.triangleCount)
        XCTAssertEqual(reparsedOBJ.cornerUVs.count, solved.cornerUVs.count)
        for i in 0..<solved.cornerUVs.count {
            XCTAssertEqual(reparsedOBJ.cornerUVs[i].x, solved.cornerUVs[i].x, accuracy: 1e-4)
            XCTAssertEqual(reparsedOBJ.cornerUVs[i].y, solved.cornerUVs[i].y, accuracy: 1e-4)
        }

        let glbData = try GLBCodec.exportData(mesh: solved)
        let reparsedGLB = try GLBCodec.parse(glbData: glbData)
        XCTAssertEqual(reparsedGLB.triangleCount, solved.triangleCount)
        for i in 0..<solved.cornerUVs.count {
            XCTAssertEqual(reparsedGLB.cornerUVs[i].x, solved.cornerUVs[i].x, accuracy: 1e-4)
            XCTAssertEqual(reparsedGLB.cornerUVs[i].y, solved.cornerUVs[i].y, accuracy: 1e-4)
        }
    }

    func testTiledPNGGuideHeader() throws {
        let solved = try UVSolver.generateUVs(mesh: makeOpenBoxMesh(), mode: .balanced).mesh
        let cfg = PNGExportConfig(resolution: .r2048, background: .white, includeWireframe: true, includeIslandLabels: true, marginPixels: 16)
        let png = PNGGuideExporter.exportPNGData(mesh: solved, config: cfg)
        // PNG Magic Signature: 89 50 4E 47 0D 0A 1A 0A
        XCTAssertGreaterThan(png.count, 64)
        XCTAssertEqual(Array(png.prefix(8)), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    }
}
