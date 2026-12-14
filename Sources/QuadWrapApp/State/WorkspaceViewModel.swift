import Foundation
import simd
import QuadWrapCore

#if os(iOS) && canImport(UIKit)
import UIKit
import CoreGraphics

/// Central @MainActor coordinator driving QuadWrap's 10-step Nomad -> Procreate -> Export pipeline.
@MainActor
public final class WorkspaceViewModel: ObservableObject {
    @Published public var mesh: MeshData?
    @Published public var topology: HalfEdgeTopology?
    @Published public var distortionReport: DistortionReport = .empty
    @Published public var quadFlowSuggestions: [SeamSuggestion] = []
    @Published public var pendingPreview: SeamPreviewResult?
    @Published public var textureValidation: TextureValidationReport?

    @Published public var stage: WorkflowStage = .unwrap
    @Published public var surfaceMode: SurfaceMode = .balanced
    @Published public var overlays = OverlaySettings()
    @Published public var pngConfig = PNGExportConfig()

    @Published public var isBusy = false
    @Published public var statusMessage = "Import an OBJ or GLB from Nomad Sculpt"
    @Published public var errorBanner: String?

    private let seamEditor = SeamEditorEngine()
    private weak var renderer: MetalViewportController?
    private var paintedImageBytes: (rgba: [UInt8], width: Int, height: Int, pngData: Data)?

    public init() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleMemoryWarning()
            }
        }
    }

    public func attachRenderer(_ controller: MetalViewportController?) {
        self.renderer = controller
        syncRenderer(resetCamera: true)
    }

    /// Imports OBJ or GLB from Nomad Sculpt and runs the initial multi-candidate UV solve.
    public func importModel(from url: URL) async {
        isBusy = true
        statusMessage = "Loading \(url.lastPathComponent)..."
        defer { isBusy = false }

        do {
            let ext = url.pathExtension.lowercased()
            let loaded: MeshData
            if ext == "glb" {
                loaded = try await Task.detached(priority: .userInitiated) {
                    try GLBCodec.load(from: url)
                }.value
            } else {
                loaded = try await Task.detached(priority: .userInitiated) {
                    try OBJCodec.load(from: url)
                }.value
            }

            let topo = await Task.detached(priority: .userInitiated) {
                HalfEdgeTopology(mesh: loaded)
            }.value

            self.mesh = loaded
            self.topology = topo
            self.paintedImageBytes = nil
            self.textureValidation = nil
            await runFullUVSolve(resetCamera: true)
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    /// Runs the multi-candidate ABF++ -> LSCM -> Stretch Minimization pipeline on a background thread.
    public func runFullUVSolve(resetCamera: Bool = false) async {
        guard let currentMesh = mesh else { return }
        if currentMesh.uvLockState.isLocked {
            errorBanner = "Unlock UVs before regenerating UV layout."
            return
        }

        isBusy = true
        statusMessage = "Evaluating \(surfaceMode.rawValue) UV candidates..."
        defer { isBusy = false }

        let topo = topology
        let mode = surfaceMode
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try UVSolver.generateUVs(mesh: currentMesh, mode: mode, topology: topo)
            }.value

            let updatedTopo = HalfEdgeTopology(mesh: result.mesh)
            let suggestions = await Task.detached(priority: .utility) {
                QuadFlowAnalyzer.analyzeAndSuggestSeamCandidates(
                    mesh: result.mesh,
                    topology: updatedTopo,
                    currentDistortion: result.distortion
                )
            }.value

            self.mesh = result.mesh
            self.topology = updatedTopo
            self.distortionReport = result.distortion
            self.quadFlowSuggestions = suggestions
            self.pendingPreview = nil
            self.statusMessage = String(format: "%@ • Distortion: %.1f%%", result.winningCandidate.name, result.distortion.overallScorePercent)
            syncRenderer(resetCamera: resetCamera)
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    // MARK: - Speculative Seam Previews

    public func previewPencilStroke(vertices: [UInt32], erase: Bool) async {
        guard let mesh, let topology else { return }
        let path = seamEditor.buildStrokeSeam(vertexSequence: vertices, mesh: mesh, topology: topology)
        guard !path.isEmpty else { return }
        await runSpeculativePreview(add: erase ? [] : Set(path), remove: erase ? Set(path) : [])
    }

    public func previewQuadLoopAt(vertex: UInt32) async {
        guard let mesh, let topology, Int(vertex) < topology.vertexToEdges.count,
              let seed = topology.vertexToEdges[Int(vertex)].first else { return }
        let loop = Set(topology.traceQuadEdgeLoop(startingAt: seed))
        let isAlreadySeam = loop.allSatisfy { mesh.seamEdges.contains($0) }
        await runSpeculativePreview(add: isAlreadySeam ? [] : loop, remove: isAlreadySeam ? loop : [])
    }

    public func previewSingleEdgeAt(vertex: UInt32) async {
        guard let mesh, let topology, Int(vertex) < topology.vertexToEdges.count,
              let edge = topology.vertexToEdges[Int(vertex)].first else { return }
        let remove = mesh.seamEdges.contains(edge)
        await runSpeculativePreview(add: remove ? [] : [edge], remove: remove ? [edge] : [])
    }

    public func previewDirectionalFlow(from vertex: UInt32, direction: SIMD3<Float>) async {
        guard let mesh, let topology else { return }
        let edges = Set(topology.traceDirectionalFlow(from: vertex, direction: direction, mesh: mesh))
        await runSpeculativePreview(add: edges, remove: [])
    }

    public func previewQuadFlowSuggestion(_ suggestion: SeamSuggestion) async {
        await runSpeculativePreview(add: Set(suggestion.edges), remove: [])
    }

    private func runSpeculativePreview(add: Set<EdgeKey>, remove: Set<EdgeKey>) async {
        guard let mesh, let topology else { return }
        do {
            let preview = try await Task.detached(priority: .userInitiated) {
                try SeamEditorEngine().previewSeamChange(mesh: mesh, topology: topology, addEdges: add, removeEdges: remove)
            }.value
            self.pendingPreview = preview
            renderer?.updateGeometry(
                mesh: preview.previewMesh,
                distortion: preview.previewReport,
                suggestions: quadFlowSuggestions,
                previewEdges: preview.proposedAdded,
                seamRiskEdges: [],
                resetCamera: false
            )
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    public func applyPendingPreview() async {
        guard var current = mesh, let preview = pendingPreview else { return }
        do {
            try seamEditor.commitSeamChange(currentMesh: &current, preview: preview)
            self.mesh = current
            self.distortionReport = preview.previewReport
            self.pendingPreview = nil
            if let topo = topology {
                self.quadFlowSuggestions = QuadFlowAnalyzer.analyzeAndSuggestSeamCandidates(
                    mesh: current,
                    topology: topo,
                    currentDistortion: preview.previewReport
                )
            }
            statusMessage = String(format: "Seam applied • Distortion: %.1f%%", preview.projectedScorePercent)
            syncRenderer(resetCamera: false)
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    public func cancelPendingPreview() {
        pendingPreview = nil
        syncRenderer(resetCamera: false)
    }

    public func undoSeam() async {
        guard var current = mesh, let topo = topology else { return }
        do {
            if let res = try seamEditor.undo(mesh: &current, topology: topo, mode: surfaceMode) {
                self.mesh = res.mesh
                self.distortionReport = res.distortion
                syncRenderer(resetCamera: false)
            }
        } catch { errorBanner = error.localizedDescription }
    }

    public func redoSeam() async {
        guard var current = mesh, let topo = topology else { return }
        do {
            if let res = try seamEditor.redo(mesh: &current, topology: topo, mode: surfaceMode) {
                self.mesh = res.mesh
                self.distortionReport = res.distortion
                syncRenderer(resetCamera: false)
            }
        } catch { errorBanner = error.localizedDescription }
    }

    // MARK: - Priority Regions & UV Lock

    public func setPriorityForLargestIsland(category: PriorityCategory, scale: PriorityScale) async {
        guard var current = mesh, !current.islandIDs.isEmpty else { return }
        guard !current.uvLockState.isLocked else {
            errorBanner = "Unlock UVs before changing priority texel density."
            return
        }
        // Assign priority to island 0 (primary/face island) and re-pack without regenerating seams
        current.islandPriorities[0] = IslandPriority(category: category, scale: scale)
        if let topo = topology {
            let islands = topo.extractIslands(mesh: current, seamEdges: current.seamEdges)
            UVPacker.pack(mesh: &current, islands: islands, equalTexelDensity: true)
            self.mesh = current
            self.distortionReport = DistortionAnalyzer.analyze(mesh: current)
            syncRenderer(resetCamera: false)
        }
    }

    public func toggleUVLock() {
        guard var current = mesh else { return }
        if current.uvLockState.isLocked {
            current.unlockUVs()
            statusMessage = "UVs unlocked for editing"
        } else {
            current.lockUVs()
            statusMessage = "UVs locked — safe for Procreate round-trip"
        }
        self.mesh = current
    }

    // MARK: - Procreate Guide Export & Painted PNG Re-import

    public func exportPNGGuide(lockOnExport: Bool = true) -> Data? {
        guard var current = mesh else { return nil }
        if lockOnExport && !current.uvLockState.isLocked {
            current.lockUVs()
            self.mesh = current
        }
        return PNGGuideExporter.exportPNGData(mesh: current, config: pngConfig)
    }

    /// CRITICAL REQUIREMENT: Importing painted PNG from Procreate NEVER touches UVs or seams.
    public func importPaintedTexture(from url: URL) {
        guard let data = try? Data(contentsOf: url),
              let uiImage = UIImage(data: data),
              let cgImage = uiImage.cgImage,
              let current = mesh,
              let topo = topology else {
            errorBanner = "Could not decode painted PNG image."
            return
        }

        // Verify UV checksum remains untouched
        let preChecksum = current.computeUVChecksum()

        // Extract RGBA bytes for Texture Validation Mode
        let w = cgImage.width, h = cgImage.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        if let ctx = CGContext(
            data: &rgba,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) {
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            self.paintedImageBytes = (rgba, w, h, data)
            self.textureValidation = DistortionAnalyzer.validateTexture(
                mesh: current,
                topology: topo,
                distortion: distortionReport,
                rgbaPixels: rgba,
                width: w,
                height: h
            )
        }

        renderer?.updateTextureOnly(cgImage: cgImage)
        overlays.showTexturePreview = true
        overlays.showDistortionHeatmap = false
        overlays.showWireframe = false
        stage = .validateExport

        let postChecksum = current.computeUVChecksum()
        assert(preChecksum == postChecksum, "UV Lock invariant violated!")
        statusMessage = "Texture updated • UVs untouched (\(preChecksum.prefix(8)))"
    }

    public func exportFinalGLB() throws -> Data {
        guard let current = mesh else {
            throw QuadWrapError.invalidMesh("No mesh loaded.")
        }
        return try GLBCodec.exportData(mesh: current, texturePNGData: paintedImageBytes?.pngData)
    }

    public func exportFinalOBJ(to url: URL) throws {
        guard let current = mesh else {
            throw QuadWrapError.invalidMesh("No mesh loaded.")
        }
        try OBJCodec.write(mesh: current, to: url, texturePNGData: paintedImageBytes?.pngData)
    }

    public func syncRenderer(resetCamera: Bool) {
        guard let mesh else { return }
        renderer?.overlays = overlays
        renderer?.updateGeometry(
            mesh: mesh,
            distortion: distortionReport,
            suggestions: quadFlowSuggestions,
            previewEdges: pendingPreview?.proposedAdded ?? [],
            seamRiskEdges: textureValidation?.visibleSeamRiskEdges ?? [],
            resetCamera: resetCamera
        )
    }

    private func handleMemoryWarning() {
        seamEditor.trimHistoryForMemoryWarning()
        if paintedImageBytes != nil {
            // Keep pngData on disk/compact or drop uncompressed CPU scratch if needed
            paintedImageBytes?.rgba.removeAll(keepingCapacity: false)
        }
    }
}
#endif
