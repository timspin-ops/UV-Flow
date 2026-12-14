import SwiftUI
import QuadWrapCore

#if os(iOS) && canImport(UIKit)
import UniformTypeIdentifiers

public struct MainWorkspaceView: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @StateObject private var vm = WorkspaceViewModel()
    @State private var activeTool: ViewportGestureTool = .orbit
    @State private var showModelImporter = false
    @State private var showTextureImporter = false
    @State private var showPNGExportSheet = false
    @State private var showCompactTools = false
    @State private var showCompactOverlays = false
    @State private var exportedShareURL: URL?

    private var isCompact: Bool { horizontalSizeClass == .compact }

    public init() {}

    public var body: some View {
        ZStack {
            MetalViewportView(viewModel: vm, activeTool: $activeTool)
                .ignoresSafeArea()
                .onChange(of: vm.overlays) { _ in vm.syncRenderer(resetCamera: false) }

            VStack(spacing: isCompact ? 8 : 12) {
                topBar
                if !isCompact {
                    HStack(alignment: .top) {
                        leftDock
                        Spacer()
                        rightDock
                    }
                }
                Spacer()
                bottomDock
            }
            .padding(isCompact ? 8 : 16)

            if vm.isBusy {
                ProgressView(vm.statusMessage)
                    .padding(20)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .preferredColorScheme(.dark)
        .fileImporter(
            isPresented: $showModelImporter,
            allowedContentTypes: [.data, UTType(filenameExtension: "obj") ?? .data, UTType(filenameExtension: "glb") ?? .data]
        ) { result in
            if case .success(let url) = result, url.startAccessingSecurityScopedResource() {
                Task {
                    await vm.importModel(from: url)
                    url.stopAccessingSecurityScopedResource()
                }
            }
        }
        .fileImporter(
            isPresented: $showTextureImporter,
            allowedContentTypes: [.png]
        ) { result in
            if case .success(let url) = result, url.startAccessingSecurityScopedResource() {
                vm.importPaintedTexture(from: url)
                url.stopAccessingSecurityScopedResource()
            }
        }
        .sheet(isPresented: $showPNGExportSheet) {
            PNGExportSheet(vm: vm)
        }
        .sheet(isPresented: $showCompactTools) {
            NavigationView {
                ScrollView { leftDock.frame(maxWidth: .infinity).padding() }
                    .navigationTitle("Seam & Surface Tools")
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { showCompactTools = false } } }
            }
        }
        .sheet(isPresented: $showCompactOverlays) {
            NavigationView {
                ScrollView { rightDock.frame(maxWidth: .infinity).padding() }
                    .navigationTitle("Overlays & Quality")
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { showCompactOverlays = false } } }
            }
        }
        .sheet(isPresented: Binding(get: { exportedShareURL != nil }, set: { if !$0 { exportedShareURL = nil } })) {
            if let url = exportedShareURL {
                ActivityShareSheet(activityItems: [url])
            }
        }
        .alert("QuadWrap", isPresented: Binding(get: { vm.errorBanner != nil }, set: { if !$0 { vm.errorBanner = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(vm.errorBanner ?? "")
        }
    }

    private var topBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: isCompact ? 8 : 12) {
                Button { showModelImporter = true } label: {
                    Label(isCompact ? "Import" : "Import OBJ/GLB", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .tint(.indigo)

                if isCompact {
                    Button { showCompactTools = true } label: {
                        Label("Tools", systemImage: "scissors")
                    }
                    .buttonStyle(.bordered)

                    Button { showCompactOverlays = true } label: {
                        Label("View", systemImage: "eye")
                    }
                    .buttonStyle(.bordered)
                } else {
                    Text(vm.mesh?.name ?? "QuadWrap")
                        .font(.headline)

                    Picker("Stage", selection: $vm.stage) {
                        ForEach(WorkflowStage.allCases, id: \.self) { s in
                            Text(s.rawValue).tag(s)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 380)
                }

                Button { vm.toggleUVLock() } label: {
                    Label(
                        vm.mesh?.uvLockState.isLocked == true ? "Locked" : "Lock",
                        systemImage: vm.mesh?.uvLockState.isLocked == true ? "lock.shield.fill" : "lock.open"
                    )
                }
                .buttonStyle(.bordered)
                .tint(vm.mesh?.uvLockState.isLocked == true ? .green : .orange)

                Button { Task { await vm.undoSeam() } } label: { Image(systemName: "arrow.uturn.backward") }
                    .buttonStyle(.bordered)
                Button { Task { await vm.redoSeam() } } label: { Image(systemName: "arrow.uturn.forward") }
                    .buttonStyle(.bordered)

                Button("PNG") { showPNGExportSheet = true }
                    .buttonStyle(.borderedProminent)
                    .tint(.teal)

                Button("Paint") { showTextureImporter = true }
                    .buttonStyle(.bordered)

                Button("Export GLB") {
                    if let data = try? vm.exportFinalGLB() {
                        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("\(vm.mesh?.name ?? "model")_quadwrap.glb")
                        try? data.write(to: tmp)
                        exportedShareURL = tmp
                        vm.statusMessage = "Exported GLB (\(data.count / 1024) KB) with locked UVs"
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private var leftDock: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("SURFACE MODE").font(.caption2).foregroundStyle(.secondary)
            ForEach(SurfaceMode.allCases) { mode in
                Button {
                    vm.surfaceMode = mode
                    Task { await vm.runFullUVSolve() }
                } label: {
                    HStack {
                        Text(mode.rawValue).font(.subheadline.weight(.medium))
                        Spacer()
                        if vm.surfaceMode == mode { Image(systemName: "checkmark") }
                    }
                }
                .buttonStyle(.plain)
                .padding(.vertical, 4)
                .foregroundStyle(vm.surfaceMode == mode ? .teal : .primary)
            }

            Divider()
            Text("SEAM TOOLS").font(.caption2).foregroundStyle(.secondary)
            ForEach(ViewportGestureTool.allCases) { tool in
                Button { activeTool = tool } label: {
                    HStack {
                        Text(tool.rawValue).font(.subheadline)
                        Spacer()
                        if activeTool == tool { Circle().fill(.orange).frame(width: 8, height: 8) }
                    }
                }
                .buttonStyle(.plain)
                .padding(.vertical, 3)
            }
        }
        .frame(width: 175)
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private var rightDock: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("OVERLAYS").font(.caption2).foregroundStyle(.secondary)
            Toggle("Distortion Heatmap", isOn: $vm.overlays.showDistortionHeatmap)
            Toggle("UV Seams", isOn: $vm.overlays.showSeams)
            Toggle("Wireframe", isOn: $vm.overlays.showWireframe)
            Toggle("Quad Flow", isOn: $vm.overlays.showQuadFlowSuggestions)
            Toggle("Texture Preview", isOn: $vm.overlays.showTexturePreview)
            Toggle("Validate Texture", isOn: $vm.overlays.validationMode)

            Divider()
            Text("PRIORITY REGION").font(.caption2).foregroundStyle(.secondary)
            HStack {
                ForEach([PriorityScale.x2, .x4, .x8]) { sc in
                    Button(sc.label) {
                        Task { await vm.setPriorityForLargestIsland(category: .face, scale: sc) }
                    }
                    .buttonStyle(.bordered)
                }
            }

            if let val = vm.textureValidation {
                Divider()
                Text("VALIDATION").font(.caption2).foregroundStyle(.secondary)
                Text(String(format: "Stretch Risk: %.1f%%", val.stretchRiskPercent)).font(.caption)
                Text(String(format: "Density Spread: %.2fx", val.densitySpreadRatio)).font(.caption)
                Text("Seam Risks: \(val.visibleSeamRiskEdges.count)").font(.caption)
            }
        }
        .font(.subheadline)
        .frame(width: 225)
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private var bottomDock: some View {
        VStack(spacing: 8) {
            if let preview = vm.pendingPreview {
                HStack(spacing: 16) {
                    Text(String(format: "Current: %.1f%%", preview.currentScorePercent))
                        .foregroundStyle(.orange)
                    Image(systemName: "arrow.right")
                    Text(String(format: "After seam: %.1f%% (%.0f%% better)", preview.projectedScorePercent, preview.improvementPercent))
                        .bold()
                        .foregroundStyle(.green)
                    Spacer()
                    Button("Cancel", role: .cancel) { vm.cancelPendingPreview() }
                        .buttonStyle(.bordered)
                    Button("Apply Seam") { Task { await vm.applyPendingPreview() } }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                }
                .padding(12)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
            }

            if !vm.quadFlowSuggestions.isEmpty && vm.overlays.showQuadFlowSuggestions {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(vm.quadFlowSuggestions) { sug in
                            Button {
                                Task { await vm.previewQuadFlowSuggestion(sug) }
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(sug.label).font(.caption.bold())
                                    Text(String(format: "Conf %.0f%% • ~%.0f%% less stretch", sug.confidence * 100, sug.expectedDistortionImprovementPercent))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.cyan.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }
}

private struct PNGExportSheet: View {
    @ObservedObject var vm: WorkspaceViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var lockOnExport = true
    @State private var lastExportMessage = ""

    var body: some View {
        NavigationView {
            Form {
                Section("Resolution (Tiled Low-RAM Render)") {
                    Picker("Resolution", selection: $vm.pngConfig.resolution) {
                        ForEach(PNGResolution.allCases) { r in
                            Text(r.label).tag(r)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                Section("Background") {
                    Picker("Background", selection: $vm.pngConfig.background) {
                        ForEach(PNGBackgroundStyle.allCases) { bg in
                            Text(bg.rawValue).tag(bg)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                Section("Guide Options") {
                    Toggle("UV Wireframe", isOn: $vm.pngConfig.includeWireframe)
                    Toggle("Island Labels", isOn: $vm.pngConfig.includeIslandLabels)
                    Stepper("Margin Padding: \(vm.pngConfig.marginPixels) px", value: $vm.pngConfig.marginPixels, in: 0...64, step: 4)
                    Toggle("Lock UVs on Export (Recommended)", isOn: $lockOnExport)
                }
                Section {
                    Button("Generate Procreate PNG Guide") {
                        if let png = vm.exportPNGGuide(lockOnExport: lockOnExport) {
                            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(vm.mesh?.name ?? "uv")_guide_\(vm.pngConfig.resolution.rawValue).png")
                            try? png.write(to: url)
                            lastExportMessage = "Saved \(png.count / 1024) KB PNG to \(url.lastPathComponent)"
                        }
                    }
                    if !lastExportMessage.isEmpty {
                        Text(lastExportMessage).font(.caption).foregroundStyle(.green)
                    }
                }
            }
            .navigationTitle("Procreate UV Guide")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
#endif
