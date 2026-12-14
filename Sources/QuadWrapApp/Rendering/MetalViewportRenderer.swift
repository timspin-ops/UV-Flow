import Foundation
import simd
import QuadWrapCore

#if os(iOS) && canImport(MetalKit) && canImport(SwiftUI)
import MetalKit
import SwiftUI
import UIKit

public enum ViewportGestureTool: String, CaseIterable, Identifiable {
    case orbit = "Orbit"
    case pencilSeam = "Pencil"
    case loopTap = "Loop"
    case flowSwipe = "Flow"
    case eraseSeam = "Erase"

    public var id: String { rawValue }
}

private struct FrameUniforms {
    var mvp: simd_float4x4
    var modelView: simd_float4x4
    var lightDir: SIMD3<Float>
    var time: Float
    var flags: UInt32
    var morphProgress: Float = 0.0
    var flatScale: Float = 3.2
    var _pad2: Float = 0
}

private struct GPUMeshVertex {
    var position: SIMD3<Float>
    var normal: SIMD3<Float>
    var uv: SIMD2<Float>
    var barycentric: SIMD3<Float>
    var distortionCls: Float
    var stretchMetric: Float
    var flatPosition: SIMD3<Float>
    var flatNormal: SIMD3<Float>
    var triIslandID: SIMD2<Float>
}

public struct GPUUVPickHit: Sendable {
    public let uv: SIMD2<Float>
    public let triangleIndex: Int
    public let islandID: Int32
}

private struct GPUSeamVertex {
    var position: SIMD3<Float>
    var color: SIMD4<Float>
}

/// High-efficiency single-pass Metal viewport renderer tuned for iPad 6th Gen (Apple A10 TBDR).
public final class MetalViewportController: NSObject, MTKViewDelegate {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let meshPipeline: MTLRenderPipelineState
    private let uvIdPipeline: MTLRenderPipelineState
    private let seamPipeline: MTLRenderPipelineState
    private let depthState: MTLDepthStencilState
    private let sampler: MTLSamplerState

    private var vertexBuffer: MTLBuffer?
    private var vertexCount: Int = 0
    private var seamBuffer: MTLBuffer?
    private var seamVertexCount: Int = 0
    private var paintedTexture: MTLTexture?
    private var uvIdTexture: MTLTexture?
    private var uvIdDepthTexture: MTLTexture?

    /// Wrap <-> Unwrap progress (0.0 = 3D Wrapped, 1.0 = Flat 2D Unwrap). Live painting works at any stop!
    public var morphProgress: Float = 0.0

    // Camera state
    public var yaw: Float = 0.35
    public var pitch: Float = 0.18
    public var distance: Float = 2.8
    public var target: SIMD3<Float> = .zero
    private var modelCenter: SIMD3<Float> = .zero
    private var modelRadius: Float = 1.0
    private var startTime = CACurrentMediaTime()

    public var overlays = OverlaySettings()
    private var currentMesh: MeshData?

    public init?(mtkView: MTKView) {
        guard let dev = mtkView.device ?? MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue(),
              let library = dev.makeDefaultLibrary() else {
            return nil
        }
        self.device = dev
        self.commandQueue = queue

        mtkView.device = dev
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.depthStencilPixelFormat = .depth32Float
        mtkView.sampleCount = 2 // 2x MSAA fits A10 tile memory cleanly
        mtkView.clearColor = MTLClearColor(red: 0.11, green: 0.12, blue: 0.14, alpha: 1.0)

        let meshDesc = MTLVertexDescriptor()
        let stride = MemoryLayout<GPUMeshVertex>.stride
        meshDesc.attributes[0].format = .float3; meshDesc.attributes[0].offset = MemoryLayout<GPUMeshVertex>.offset(of: \.position)!;      meshDesc.attributes[0].bufferIndex = 0
        meshDesc.attributes[1].format = .float3; meshDesc.attributes[1].offset = MemoryLayout<GPUMeshVertex>.offset(of: \.normal)!;        meshDesc.attributes[1].bufferIndex = 0
        meshDesc.attributes[2].format = .float2; meshDesc.attributes[2].offset = MemoryLayout<GPUMeshVertex>.offset(of: \.uv)!;            meshDesc.attributes[2].bufferIndex = 0
        meshDesc.attributes[3].format = .float3; meshDesc.attributes[3].offset = MemoryLayout<GPUMeshVertex>.offset(of: \.barycentric)!;   meshDesc.attributes[3].bufferIndex = 0
        meshDesc.attributes[4].format = .float;  meshDesc.attributes[4].offset = MemoryLayout<GPUMeshVertex>.offset(of: \.distortionCls)!; meshDesc.attributes[4].bufferIndex = 0
        meshDesc.attributes[5].format = .float;  meshDesc.attributes[5].offset = MemoryLayout<GPUMeshVertex>.offset(of: \.stretchMetric)!; meshDesc.attributes[5].bufferIndex = 0
        meshDesc.attributes[6].format = .float3; meshDesc.attributes[6].offset = MemoryLayout<GPUMeshVertex>.offset(of: \.flatPosition)!;  meshDesc.attributes[6].bufferIndex = 0
        meshDesc.attributes[7].format = .float3; meshDesc.attributes[7].offset = MemoryLayout<GPUMeshVertex>.offset(of: \.flatNormal)!;    meshDesc.attributes[7].bufferIndex = 0
        meshDesc.attributes[8].format = .float2; meshDesc.attributes[8].offset = MemoryLayout<GPUMeshVertex>.offset(of: \.triIslandID)!;   meshDesc.attributes[8].bufferIndex = 0
        meshDesc.layouts[0].stride = stride

        let pDesc = MTLRenderPipelineDescriptor()
        pDesc.vertexFunction = library.makeFunction(name: "meshVertex")
        pDesc.fragmentFunction = library.makeFunction(name: "meshFragment")
        pDesc.vertexDescriptor = meshDesc
        pDesc.colorAttachments[0].pixelFormat = mtkView.colorPixelFormat
        pDesc.depthAttachmentPixelFormat = mtkView.depthStencilPixelFormat
        pDesc.rasterSampleCount = mtkView.sampleCount

        let uvIdDesc = MTLRenderPipelineDescriptor()
        uvIdDesc.vertexFunction = library.makeFunction(name: "meshVertex")
        uvIdDesc.fragmentFunction = library.makeFunction(name: "uvIdFragment")
        uvIdDesc.vertexDescriptor = meshDesc
        uvIdDesc.colorAttachments[0].pixelFormat = .rgba32Float
        uvIdDesc.depthAttachmentPixelFormat = .depth32Float
        uvIdDesc.rasterSampleCount = 1

        let seamDesc = MTLVertexDescriptor()
        seamDesc.attributes[0].format = .float3; seamDesc.attributes[0].offset = MemoryLayout<GPUSeamVertex>.offset(of: \.position)!; seamDesc.attributes[0].bufferIndex = 0
        seamDesc.attributes[1].format = .float4; seamDesc.attributes[1].offset = MemoryLayout<GPUSeamVertex>.offset(of: \.color)!;    seamDesc.attributes[1].bufferIndex = 0
        seamDesc.layouts[0].stride = MemoryLayout<GPUSeamVertex>.stride

        let spDesc = MTLRenderPipelineDescriptor()
        spDesc.vertexFunction = library.makeFunction(name: "seamVertex")
        spDesc.fragmentFunction = library.makeFunction(name: "seamFragment")
        spDesc.vertexDescriptor = seamDesc
        spDesc.colorAttachments[0].pixelFormat = mtkView.colorPixelFormat
        spDesc.depthAttachmentPixelFormat = mtkView.depthStencilPixelFormat
        spDesc.rasterSampleCount = mtkView.sampleCount

        let dsDesc = MTLDepthStencilDescriptor()
        dsDesc.depthCompareFunction = .lessEqual
        dsDesc.isDepthWriteEnabled = true

        let sampDesc = MTLSamplerDescriptor()
        sampDesc.minFilter = .linear
        sampDesc.magFilter = .linear
        sampDesc.mipFilter = .linear
        sampDesc.sAddressMode = .clampToEdge
        sampDesc.tAddressMode = .clampToEdge

        do {
            self.meshPipeline = try dev.makeRenderPipelineState(descriptor: pDesc)
            self.uvIdPipeline = try dev.makeRenderPipelineState(descriptor: uvIdDesc)
            self.seamPipeline = try dev.makeRenderPipelineState(descriptor: spDesc)
            guard let ds = dev.makeDepthStencilState(descriptor: dsDesc),
                  let sm = dev.makeSamplerState(descriptor: sampDesc) else { return nil }
            self.depthState = ds
            self.sampler = sm
        } catch {
            return nil
        }
        super.init()
        uploadPlaceholderTexture()
    }

    public func updateGeometry(
        mesh: MeshData,
        distortion: DistortionReport,
        suggestions: [SeamSuggestion],
        previewEdges: Set<EdgeKey>,
        seamRiskEdges: [EdgeKey],
        resetCamera: Bool
    ) {
        self.currentMesh = mesh
        let bounds = mesh.boundingBox()
        modelCenter = (bounds.min + bounds.max) * 0.5
        modelRadius = max(0.01, simd_length(bounds.max - bounds.min) * 0.5)
        if resetCamera {
            target = modelCenter
            distance = modelRadius * 2.5
        }

        let bary = [
            SIMD3<Float>(1, 0, 0),
            SIMD3<Float>(0, 1, 0),
            SIMD3<Float>(0, 0, 1)
        ]
        var verts: [GPUMeshVertex] = []
        verts.reserveCapacity(mesh.triangleCount * 3)

        let flatScale = max(0.5, modelRadius * 2.4)
        for (ti, tri) in mesh.triangles.enumerated() {
            let td = ti < distortion.perTriangle.count ? distortion.perTriangle[ti] : nil
            let cls = Float(td?.classification.rawValue ?? 0)
            let stretch = td?.stretchMagnitude ?? 0
            let islandID = ti < mesh.islandIDs.count ? mesh.islandIDs[ti] : 0
            let indices = [tri.x, tri.y, tri.z]
            for c in 0..<3 {
                let vi = Int(indices[c])
                let p = mesh.positions[vi]
                let n = vi < mesh.normals.count ? mesh.normals[vi] : SIMD3<Float>(0, 1, 0)
                let uv = mesh.cornerUVs[ti * 3 + c]
                let flatPos = modelCenter + SIMD3<Float>((uv.x - 0.5) * flatScale, (uv.y - 0.5) * flatScale, 0)
                verts.append(
                    GPUMeshVertex(
                        position: p,
                        normal: n,
                        uv: uv,
                        barycentric: bary[c],
                        distortionCls: cls,
                        stretchMetric: stretch,
                        flatPosition: flatPos,
                        flatNormal: SIMD3<Float>(0, 0, 1),
                        triIslandID: SIMD2<Float>(Float(ti + 1), Float(islandID + 1))
                    )
                )
            }
        }
        vertexCount = verts.count
        if !verts.isEmpty {
            vertexBuffer = device.makeBuffer(bytes: verts, length: verts.count * MemoryLayout<GPUMeshVertex>.stride, options: .storageModeShared)
        }

        // Build seam overlay line buffer (orange committed, cyan Quad Flow, teal preview, red seam-risk)
        var sVerts: [GPUSeamVertex] = []
        func appendEdges<S: Sequence>(_ edges: S, color: SIMD4<Float>) where S.Element == EdgeKey {
            for e in edges {
                let p0 = mesh.positions[Int(e.v0)]
                let p1 = mesh.positions[Int(e.v1)]
                sVerts.append(GPUSeamVertex(position: p0, color: color))
                sVerts.append(GPUSeamVertex(position: p1, color: color))
            }
        }

        if overlays.showSeams {
            appendEdges(mesh.seamEdges, color: SIMD4<Float>(1.0, 0.45, 0.12, 1.0))
        }
        if overlays.showQuadFlowSuggestions {
            for s in suggestions {
                appendEdges(s.edges, color: SIMD4<Float>(0.15, 0.85, 0.98, 0.95))
            }
        }
        if !previewEdges.isEmpty {
            appendEdges(previewEdges, color: SIMD4<Float>(0.20, 0.98, 0.72, 1.0))
        }
        if overlays.validationMode && !seamRiskEdges.isEmpty {
            appendEdges(seamRiskEdges, color: SIMD4<Float>(1.0, 0.15, 0.25, 1.0))
        }

        seamVertexCount = sVerts.count
        seamBuffer = sVerts.isEmpty
            ? nil
            : device.makeBuffer(bytes: sVerts, length: sVerts.count * MemoryLayout<GPUSeamVertex>.stride, options: .storageModeShared)
    }

    /// Updates ONLY the GPU texture image from Procreate PNG without touching UVs or geometry buffers.
    public func updateTextureOnly(cgImage: CGImage) {
        let loader = MTKTextureLoader(device: device)
        let options: [MTKTextureLoader.Option: Any] = [
            .generateMipmaps: true,
            .SRGB: false
        ]
        if let tex = try? loader.newTexture(cgImage: cgImage, options: options) {
            self.paintedTexture = tex
        }
    }

    public func releaseCachedResourcesOnMemoryWarning() {
        uploadPlaceholderTexture()
    }

    /// O(1) GPU UV-ID Hit Buffer readout at any `morphProgress` (0%–100%) for live Apple Pencil painting.
    public func pickUVAt(screenPoint: CGPoint, viewportSize: CGSize) -> GPUUVPickHit? {
        guard let vb = vertexBuffer, vertexCount > 0, viewportSize.width > 0, viewportSize.height > 0 else { return nil }
        let texW = max(1, Int(viewportSize.width * 0.5))
        let texH = max(1, Int(viewportSize.height * 0.5))
        if uvIdTexture == nil || uvIdTexture!.width != texW || uvIdTexture!.height != texH {
            let cDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: texW, height: texH, mipmapped: false)
            cDesc.usage = [.renderTarget, .shaderRead]
            cDesc.storageMode = .shared
            let dDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: texW, height: texH, mipmapped: false)
            dDesc.usage = .renderTarget
            dDesc.storageMode = .private
            uvIdTexture = device.makeTexture(descriptor: cDesc)
            uvIdDepthTexture = device.makeTexture(descriptor: dDesc)
        }
        guard let colorTex = uvIdTexture, let depthTex = uvIdDepthTexture,
              let cmd = commandQueue.makeCommandBuffer() else { return nil }

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = colorTex
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        rpd.depthAttachment.texture = depthTex
        rpd.depthAttachment.loadAction = .clear
        rpd.depthAttachment.storeAction = .dontCare
        rpd.depthAttachment.clearDepth = 1.0

        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return nil }
        let aspect = Float(viewportSize.width / viewportSize.height)
        var uniforms = FrameUniforms(
            mvp: currentMVP(aspect: aspect),
            modelView: currentViewMatrix(),
            lightDir: SIMD3<Float>(0.45, 0.72, 0.65),
            time: 0,
            flags: 0,
            morphProgress: morphProgress,
            flatScale: max(0.5, modelRadius * 2.4)
        )
        enc.setDepthStencilState(depthState)
        enc.setRenderPipelineState(uvIdPipeline)
        enc.setVertexBuffer(vb, offset: 0, index: 0)
        enc.setVertexBytes(&uniforms, length: MemoryLayout<FrameUniforms>.stride, index: 1)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertexCount)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()

        let px = max(0, min(texW - 1, Int((screenPoint.x / viewportSize.width) * CGFloat(texW))))
        let py = max(0, min(texH - 1, Int((screenPoint.y / viewportSize.height) * CGFloat(texH))))
        var pixel = SIMD4<Float>(repeating: 0)
        colorTex.getBytes(&pixel, bytesPerRow: texW * MemoryLayout<SIMD4<Float>>.stride, from: MTLRegionMake2D(px, py, 1, 1), mipmapLevel: 0)
        let triPlusOne = Int(round(pixel.z))
        guard triPlusOne > 0 else { return nil }
        return GPUUVPickHit(
            uv: SIMD2<Float>(pixel.x, pixel.y),
            triangleIndex: triPlusOne - 1,
            islandID: Int32(max(0, Int(round(pixel.w)) - 1))
        )
    }

    /// Projects a screen point onto the closest mesh vertex for Apple Pencil seam gestures.
    public func pickNearestVertex(screenPoint: CGPoint, viewportSize: CGSize) -> UInt32? {
        guard let mesh = currentMesh, viewportSize.width > 0, viewportSize.height > 0 else { return nil }
        let mvp = currentMVP(aspect: Float(viewportSize.width / viewportSize.height))
        var bestVert: UInt32?
        var bestDist2: Float = 900.0 // 30pt capture radius
        var bestDepth: Float = .infinity

        for (idx, pos) in mesh.positions.enumerated() {
            let clip = mvp * SIMD4<Float>(pos, 1.0)
            guard clip.w > 0.001 else { continue }
            let ndc = SIMD3<Float>(clip.x, clip.y, clip.z) / clip.w
            guard ndc.z >= 0 && ndc.z <= 1 else { continue }
            let sx = (ndc.x * 0.5 + 0.5) * Float(viewportSize.width)
            let sy = (1.0 - (ndc.y * 0.5 + 0.5)) * Float(viewportSize.height)
            let dx = sx - Float(screenPoint.x)
            let dy = sy - Float(screenPoint.y)
            let d2 = dx * dx + dy * dy
            if d2 < bestDist2 && ndc.z < bestDepth + 0.02 {
                bestDist2 = d2
                bestDepth = ndc.z
                bestVert = UInt32(idx)
            }
        }
        return bestVert
    }

    private func uploadPlaceholderTexture() {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 2, height: 2, mipmapped: false)
        guard let tex = device.makeTexture(descriptor: desc) else { return }
        let px: [UInt8] = [210, 214, 222, 255, 195, 200, 210, 255, 195, 200, 210, 255, 210, 214, 222, 255]
        tex.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, withBytes: px, bytesPerRow: 8)
        self.paintedTexture = tex
    }

    private func currentViewMatrix() -> simd_float4x4 {
        let cy = cos(yaw), sy = sin(yaw)
        let cp = cos(pitch), sp = sin(pitch)
        let eye = target + SIMD3<Float>(cp * sy, sp, cp * cy) * distance
        return lookAt(eye: eye, center: target, up: SIMD3<Float>(0, 1, 0))
    }

    private func currentMVP(aspect: Float) -> simd_float4x4 {
        let proj = perspective(fovYRadians: 42.0 * .pi / 180.0, aspect: aspect, nearZ: modelRadius * 0.02, farZ: modelRadius * 20.0)
        return proj * currentViewMatrix()
    }

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    public func draw(in view: MTKView) {
        guard let rpd = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let cmd = commandQueue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return }

        let aspect = Float(max(1.0, view.drawableSize.width) / max(1.0, view.drawableSize.height))
        let mv = currentViewMatrix()
        let mvp = currentMVP(aspect: aspect)

        var flags: UInt32 = 0
        if overlays.showDistortionHeatmap { flags |= 1 }
        if overlays.showWireframe { flags |= 2 }
        if overlays.showTexturePreview { flags |= 4 }
        if overlays.validationMode { flags |= 8 }

        var uniforms = FrameUniforms(
            mvp: mvp,
            modelView: mv,
            lightDir: SIMD3<Float>(0.45, 0.72, 0.65),
            time: Float(CACurrentMediaTime() - startTime),
            flags: flags,
            morphProgress: morphProgress,
            flatScale: max(0.5, modelRadius * 2.4)
        )

        enc.setDepthStencilState(depthState)
        if let vb = vertexBuffer, vertexCount > 0 {
            enc.setRenderPipelineState(meshPipeline)
            enc.setVertexBuffer(vb, offset: 0, index: 0)
            enc.setVertexBytes(&uniforms, length: MemoryLayout<FrameUniforms>.stride, index: 1)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<FrameUniforms>.stride, index: 1)
            enc.setFragmentTexture(paintedTexture, index: 0)
            enc.setFragmentSamplerState(sampler, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertexCount)
        }

        if let sb = seamBuffer, seamVertexCount > 0 {
            enc.setRenderPipelineState(seamPipeline)
            enc.setVertexBuffer(sb, offset: 0, index: 0)
            enc.setVertexBytes(&uniforms, length: MemoryLayout<FrameUniforms>.stride, index: 1)
            enc.drawPrimitives(type: .line, vertexStart: 0, vertexCount: seamVertexCount)
        }

        enc.endEncoding()
        cmd.present(drawable)
        cmd.commit()
    }
}

public struct MetalViewportView: UIViewRepresentable {
    @ObservedObject var viewModel: WorkspaceViewModel
    @Binding var activeTool: ViewportGestureTool

    public init(viewModel: WorkspaceViewModel, activeTool: Binding<ViewportGestureTool>) {
        self.viewModel = viewModel
        self._activeTool = activeTool
    }

    public func makeCoordinator() -> Coordinator { Coordinator(viewModel: viewModel, activeTool: $activeTool) }

    public func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        let controller = MetalViewportController(mtkView: view)
        view.delegate = controller
        context.coordinator.controller = controller
        viewModel.attachRenderer(controller)

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        view.addGestureRecognizer(pan)

        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePinch(_:)))
        view.addGestureRecognizer(pinch)

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        view.addGestureRecognizer(tap)

        let dblTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        dblTap.numberOfTapsRequired = 2
        tap.require(toFail: dblTap)
        view.addGestureRecognizer(dblTap)

        return view
    }

    public func updateUIView(_ uiView: MTKView, context: Context) {
        context.coordinator.controller?.overlays = viewModel.overlays
    }

    public final class Coordinator: NSObject {
        let viewModel: WorkspaceViewModel
        @Binding var activeTool: ViewportGestureTool
        var controller: MetalViewportController?
        private var strokeVertices: [UInt32] = []
        private var lastDistance: Float = 2.8

        init(viewModel: WorkspaceViewModel, activeTool: Binding<ViewportGestureTool>) {
            self.viewModel = viewModel
            self._activeTool = activeTool
        }

        @objc func handlePan(_ gr: UIPanGestureRecognizer) {
            guard let view = gr.view, let ctrl = controller else { return }
            let loc = gr.location(in: view)

            if activeTool == .orbit {
                let delta = gr.translation(in: view)
                gr.setTranslation(.zero, in: view)
                ctrl.yaw -= Float(delta.x) * 0.008
                ctrl.pitch = simd_clamp(ctrl.pitch + Float(delta.y) * 0.008, -1.45, 1.45)
                return
            }

            if activeTool == .pencilSeam || activeTool == .eraseSeam {
                if gr.state == .began { strokeVertices.removeAll() }
                if let v = ctrl.pickNearestVertex(screenPoint: loc, viewportSize: view.bounds.size),
                   strokeVertices.last != v {
                    strokeVertices.append(v)
                }
                if gr.state == .ended, strokeVertices.count >= 2 {
                    let captured = strokeVertices
                    let erase = (activeTool == .eraseSeam)
                    Task { @MainActor in
                        await viewModel.previewPencilStroke(vertices: captured, erase: erase)
                    }
                }
            } else if activeTool == .flowSwipe, gr.state == .ended {
                if let v = ctrl.pickNearestVertex(screenPoint: loc, viewportSize: view.bounds.size) {
                    let vel = gr.velocity(in: view)
                    let dir = SIMD3<Float>(Float(vel.x), Float(-vel.y), 0)
                    Task { @MainActor in
                        await viewModel.previewDirectionalFlow(from: v, direction: dir)
                    }
                }
            }
        }

        @objc func handlePinch(_ gr: UIPinchGestureRecognizer) {
            guard let ctrl = controller else { return }
            if gr.state == .began { lastDistance = ctrl.distance }
            ctrl.distance = max(0.2, lastDistance / Float(gr.scale))
        }

        @objc func handleTap(_ gr: UITapGestureRecognizer) {
            guard activeTool != .orbit, let view = gr.view, let ctrl = controller else { return }
            if let v = ctrl.pickNearestVertex(screenPoint: gr.location(in: view), viewportSize: view.bounds.size) {
                Task { @MainActor in await viewModel.previewSingleEdgeAt(vertex: v) }
            }
        }

        @objc func handleDoubleTap(_ gr: UITapGestureRecognizer) {
            guard let view = gr.view, let ctrl = controller else { return }
            if let v = ctrl.pickNearestVertex(screenPoint: gr.location(in: view), viewportSize: view.bounds.size) {
                Task { @MainActor in await viewModel.previewQuadLoopAt(vertex: v) }
            }
        }
    }
}

private func perspective(fovYRadians: Float, aspect: Float, nearZ: Float, farZ: Float) -> simd_float4x4 {
    let yScale = 1 / tan(fovYRadians * 0.5)
    let xScale = yScale / aspect
    let zRange = farZ - nearZ
    let zScale = -(farZ + nearZ) / zRange
    let wzScale = -2 * farZ * nearZ / zRange
    return simd_float4x4(columns: (
        SIMD4<Float>(xScale, 0, 0, 0),
        SIMD4<Float>(0, yScale, 0, 0),
        SIMD4<Float>(0, 0, zScale, -1),
        SIMD4<Float>(0, 0, wzScale, 0)
    ))
}

private func lookAt(eye: SIMD3<Float>, center: SIMD3<Float>, up: SIMD3<Float>) -> simd_float4x4 {
    let z = simd_normalize(eye - center)
    let x = simd_normalize(simd_cross(up, z))
    let y = simd_cross(z, x)
    return simd_float4x4(columns: (
        SIMD4<Float>(x.x, y.x, z.x, 0),
        SIMD4<Float>(x.y, y.y, z.y, 0),
        SIMD4<Float>(x.z, y.z, z.z, 0),
        SIMD4<Float>(-simd_dot(x, eye), -simd_dot(y, eye), -simd_dot(z, eye), 1)
    ))
}
#endif
