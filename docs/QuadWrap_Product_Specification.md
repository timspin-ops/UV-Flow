# QuadWrap — Product & Technical Specification

**Target Platform:** iPadOS 15.0+ (Minimum Hardware: **iPad 6th Gen, Apple A10 Fusion, 2 GB RAM**)
**Pipeline Position:** Nomad Sculpt $\rightarrow$ **QuadWrap** $\rightarrow$ Procreate $\rightarrow$ Final 3D Asset (OBJ / GLB / PNG)
**Constraints:** Offline-only, zero AI/ML, zero cloud, $\le 100\text{k}$ triangles, $<15\text{ min}$ end-to-end artist completion.

---

## 1. Product Overview & Core Principles

QuadWrap is a single-purpose UV mapping and texture-painting preparation tool for digital sculptors and illustrators. It eliminates Nomad Sculpt's seam/stretch pain around **ears, fingers, noses, and hard-surface bevels** without forcing artists into Blender's node/window complexity.

### Design Principles
1. **Simplicity first** — Four linear stages (`Import -> Unwrap & Seams -> Procreate Guide -> Validate & Export`).
2. **Direct manipulation** — Draw, tap, double-tap, and swipe seams directly on the 3D surface with Apple Pencil.
3. **Touch-first UX** — Fullscreen 3D canvas, floating Nomad/Procreate-inspired docks, zero tiny sliders or traditional 2D UV vertex wrestling.
4. **Distortion visualization first** — Green/Yellow/Red/Blue distortion heatmap directly on the 3D mesh is the primary feedback loop.
5. **UVs feel visual, not mathematical** — Artists make decisions from `Current: 11.2% -> After seam: 4.8%` and visual color bands.

### Non-Goals
- No sculpting, retopology, rigging, animation, or 3D brush painting engine.
- No AI/ML seam prediction or cloud processing.

---

## 2. Screen Layouts (iPad 9.7" 4:3 Landscape)

### 2.1 Main 3D Workspace + Distortion Heatmap + Seam Editor
```text
+--------------------------------------------------------------------------------------------------+
| [< Files]  Goblin_Bust.glb   [1.Unwrap | 2.Seams* | 3.Paint | 4.Export]  [Lock UVs] [Undo] [Redo]|
+--------------------------------------------------------------------------------------------------+
| +-------------+                                                                   +------------+ |
| | SURFACE     |                                                                   | OVERLAYS   | |
| | [ ] Single  |                                                                   | [x] Heat   | |
| | [x] Balance |                                                                   | [x] Seams  | |
| | [ ] Paint   |                          ( 3D MODEL )                             | [ ] Wire   | |
| | [ ] Game    |                     Green / Yellow / Red / Blue                   | [ ] Tex    | |
| | [ ] Manual  |                     Distortion Heatmap on Mesh                    | [x] Q-Flow | |
| +-------------+                                                                   +------------+ |
| | SEAM TOOLS  |                   --- Orange: Committed Seam                      | PRIORITY   | |
| | [x] Pencil  |                   - - Cyan:   Quad Flow Suggestion                | [2x] Face  | |
| | [ ] Loop    |                   ~~~ Teal:   Speculative Preview                 | [2x] Hands | |
| | [ ] Flow    |                                                                   | [4x] Decal | |
| | [ ] Erase   |                                                                   +------------+ |
| +-------------+                                                                                  |
|                                                                                                  |
|   +------------------------------------------------------------------------------------------+   |
|   | QUAD FLOW SUGGESTIONS:  [ Behind ear (91% conf • -38% dist) ]  [ Under chin (-22%) ]      |   |
|   | PREVIEW: Current 11.2%  -->  After seam 4.8%  (-57% stretch)        [Cancel]   [ Apply ] |   |
|   +------------------------------------------------------------------------------------------+   |
+--------------------------------------------------------------------------------------------------+
```

### 2.2 PNG UV Guide Export Sheet (Procreate Handoff)
```text
+-------------------------------------------------------+
|  Export UV Guide for Procreate                [Close] |
+-------------------------------------------------------+
|  Resolution:    ( 2048 )   ( *4096* )   ( 8192 )      |
|  Background:    ( Transparent ) ( *White* ) ( Black ) |
|  Overlays:      [x] UV Wireframe                      |
|                 [x] Island Labels (I1, FACE, HAND)    |
|  Margin Pad:    [====o---------]  16 px               |
|  UV Lock:       [x] Lock UVs on Export (Recommended)  |
|                                                       |
|  Est. Peak RAM: 8 MB (Tiled Band Render)              |
|                 [ Save to Files / Share to Procreate ]|
+-------------------------------------------------------+
```

### 2.3 Texture Validation & Final Export HUD
```text
+--------------------------------------------------------------------------------------------------+
|  Goblin_Bust.glb   [UVs LOCKED • SHA: 9F4C..A2]   [Validate Mode: ON]              [Export OBJ/GLB]|
+--------------------------------------------------------------------------------------------------+
| +-----------------------------+                                                                  |
| | TEXTURE VALIDATION          |     * Red Pulse: 2 stretched UV faces on left ear               |
| | Stretch Risk:   LOW (3.1%)  |     * Amber Edge: Cross-seam color jump (>18% delta)             |
| | Density Spread: 1.04x       |     * Density:    18.4 px/unit (Face 2.0x = 36.8 px/unit)        |
| | Seam Risk:      2 edges     |                                                                  |
| |                             |     [Fix Bleed Margin (+8px)]   [Hide Wireframe / Texture Only]  |
| +-----------------------------+                                                                  |
+--------------------------------------------------------------------------------------------------+
```

---

## 3. User Flows

### 3.1 End-to-End 15-Minute Pipeline
```mermaid
flowchart LR
    A[Nomad Sculpt\nExport OBJ/GLB] --> B[QuadWrap Import\nReconstruct Quads & Normals]
    B --> C[Select Surface Mode\nAuto Multi-Candidate UV Solve]
    C --> D[Inspect Distortion Heatmap\nGreen/Yellow/Red/Blue]
    D --> E{Stretch > Target?}
    E -- Yes --> F[Quad Flow Suggestions\nor Apple Pencil Seam Edit]
    F --> G[Live Speculative Preview\nCurrent % vs Projected %]
    G --> D
    E -- No --> H[Assign Priority Regions\n2x/4x/8x & Pack]
    H --> I[Lock UVs + Export\n2048/4096/8192 PNG Guide]
    I --> J[Paint in Procreate\nImport Painted PNG]
    J --> K[Texture Validation Mode\nVerify Without Re-Unwrapping]
    K --> L[Export OBJ/GLB + PNG]
```

### 3.2 Direct 3D Seam Edit & Speculative Preview
```mermaid
sequenceDiagram
    actor Artist as Artist (Apple Pencil)
    participant UI as Metal Viewport
    participant Seam as SeamEditorEngine
    participant Solver as Island Incremental Solver

    Artist->>UI: Stroke / Double-Tap Loop / Tap Quad Flow
    UI->>Seam: Hit-test edge path on 3D mesh
    Seam->>Solver: Extract affected island(s) only
    Solver-->>Seam: Local ABF++/LSCM + Jacobian Distortion
    Seam-->>UI: Preview UVs + "Current 11.2% -> After 4.8%"
    alt Artist taps Apply
        Seam->>Seam: Commit seam + Push Undo Command
    else Artist taps Cancel
        Seam->>UI: Discard preview buffer (0 allocations kept)
    end
```

### 3.3 UV Lock Guarantee (Procreate Round-Trip)
```mermaid
flowchart TD
    A[Approve UVs] --> B[Compute UV Checksum & Set UVLockState.locked]
    B --> C[Export PNG Guide to Procreate]
    C --> D[Import Painted PNG]
    D --> E{Is UVLockState == locked?}
    E -- Yes --> F[Upload RGBA to Metal Texture ONLY\nUV Buffer & Checksum Untouched]
    F --> G[Run Texture Validation Pass]
    G --> H[Export OBJ/GLB with Exact Approved UVs]
```

---

## 4. System Architecture

```text
+-------------------------------------------------------------------+
| SwiftUI Layer (Sources/QuadWrapApp/UI)                            |
|   MainWorkspaceView • SeamPreviewBar • PNGExportSheet • Validation|
+-------------------------------------------------------------------+
          | @MainActor Unidirectional State (WorkspaceViewModel)
          v
+-------------------------------+-----------------------------------+
| Metal Viewport                | Background Actors (Swift Concurrency)|
| (MetalViewportRenderer)       |  - MeshIO (OBJ / GLB streaming)   |
|  - Single-pass A10 TBDR       |  - QuadFlowAnalyzer               |
|  - Barycentric Wireframe      |  - UVSolver (Multi-Candidate)     |
|  - Heatmap & Validation       |  - UVPacker (Priority Regions)    |
|  - Pencil Ray-Edge Picker     |  - PNGGuideExporter (Tiled 256px) |
+-------------------------------+-----------------------------------+
          | Pure Value / SoA Geometry Engine (Sources/QuadWrapCore)
          v
+-------------------------------------------------------------------+
| QuadWrapCore (Platform-independent Swift + SIMD)                  |
|  MeshData • HalfEdgeTopology • DistortionAnalyzer • SeamEditor    |
+-------------------------------------------------------------------+
```

---

## 5. Data Structures & Memory Budget (iPad 6th Gen: 2 GB RAM)

iPadOS Jetsam terminates foreground apps on 2 GB devices around **~1.1–1.25 GB** footprint. QuadWrap enforces a strict **< 160 MB** peak working set for a **100,000-triangle** mesh.

### Core SoA Data Layout (`MeshData`)
- `positions: [SIMD3<Float>]` (`12 B/v`)
- `normals: [SIMD3<Float>]` (`12 B/v`)
- `uvs: [SIMD2<Float>]` (`8 B/uv`, indexed per-corner or split vertex on seams)
- `triangles: [SIMD3<UInt32>]` (`12 B/tri`)
- `quads: [SIMD4<UInt32>]` (`16 B/quad`, optional reconstructed quad table)
- `seamEdges: Set<EdgeKey>` (packed `UInt64` `(min(v0,v1) << 32) | max(v0,v1)`)
- `islandIDs: [Int32]` (`4 B/tri`)
- `uvLockState: UVLockState` (stores immutable 64-bit FNV-1a/SHA checksum of UVs + seams)

### 100k-Triangle Memory Budget
| Subsystem | Calculation (50k verts, 100k tris, 150k edges) | Memory |
|---|---|---|
| `MeshData` CPU SoA (positions, normals, UVs, tris, quads) | `50k*32 + 100k*12 + 50k*16` | **3.6 MB** |
| `HalfEdgeTopology` (edge map, vertex adjacency, quad pairs) | `150k*24 + 50k*16` | **4.4 MB** |
| Metal Vertex + Index + Distortion + Seam GPU Buffers | `300k corner verts * 40B` | **12.0 MB** |
| Sparse Solver Workspace (largest single island ~35k verts) | CSR matrix + PCG vectors | **14.0 MB** |
| Painted Texture on GPU (4096×4096 RGBA8 mipmapped, or ASTC/downsampled preview) | `4096*4096*4 * 1.33` | **85.3 MB** (or **21.3 MB** at 2048 preview) |
| Tiled PNG Exporter (8192×8192 rendered in 256px bands) | `8192 * 256 * 4` | **8.0 MB** |
| SwiftUI + Metal Framebuffers (MSAA 2x @ 2048×1536) | 2× drawable + depth | **24.0 MB** |
| **Total Active Working Set** | | **~151 MB** (with 4K tex) / **~87 MB** (preview) |

---

## 6. Metal Rendering Strategy (A10 TBDR Optimization)

The Apple A10 Fusion uses a **Tile-Based Deferred Renderer (TBDR)** with limited memory bandwidth:
1. **Single-Pass Uber-Surface Shader (`meshFragment`)**: Evaluates studio matcap/hemisphere lighting, distortion heatmap ramp, painted texture sample, texture validation warnings, and **`fwidth` barycentric wireframe** in one fragment pass — avoiding extra G-buffer memory or wireframe line draw calls.
2. **Non-Interleaved / Corner-Expanded Vertex Stream**: Corner-indexed UV splits are packed into `VertexIn { float3 pos; float3 normal; float2 uv; float3 barycentric; float distortionVal; float texelDensity; }` (`48 bytes/corner`) only when topology/UVs change.
3. **Overlay Seam Pass**: Draws committed seams (solid orange), Quad Flow candidates (cyan), and speculative preview seams (animated dashed teal) with a slight depth bias (`-0.0005`) to prevent z-fighting.
4. **Texture Memory Guard**: Automatically downsamples imported 8K Procreate PNGs to a 4K (or 2K on memory warning) `MTLTexture` for live 3D preview while keeping the full-res file path/data on disk for final GLB/PNG export.
5. **Interactive Proxy Rendering**: During fast orbit/Apple Pencil strokes on >60k tri meshes, optional progressive LOD skips sub-pixel wireframe anti-aliasing to lock **60 FPS**.

---

## 7. UV Algorithms

### 7.1 Four-Stage Island Unwrap Pipeline
For each UV island extracted across `seamEdges`:
1. **Quadification (`QuadFlowAnalyzer.reconstructQuads`)**: If an imported GLB/OBJ is pre-triangulated, pairs adjacent triangles sharing a diagonal with dihedral angle $< 25^\circ$ and near-rectangular aspect ratio into virtual quads.
2. **ABF++ (Angle-Based Flattening++)**: Computes optimal interior triangle angles $\alpha_{i}$ satisfying vertex wheel sums ($\sum \alpha = 2\pi$) and triangle sums ($\sum \alpha = \pi$) via projected Newton/Gauss-Newton steps, eliminating foldovers before coordinates are solved.
3. **LSCM (Least Squares Conformal Maps)**: Solves the sparse linear system minimizing conformal energy $\int \|\nabla u - \nabla v^\perp\|^2 dA$ using `SparseCSRMatrix` + Jacobi-preconditioned Conjugate Gradient (`solvePCG`), pinning the two topologically/geodesically farthest boundary vertices on the island.
4. **Stretch Minimization & Iterative Relaxation**: Runs Sander $L^2$ stretch-weighted local-global relaxation (`runStretchMinimizationAndRelaxation`) with signed-area foldover rejection so extreme curvature around noses, fingers, and ears relaxes smoothly without overlapping triangles.

### 7.2 Multi-Candidate Tournament & Surface Organization Modes
QuadWrap never runs a single blind pass. It generates **3–4 distinct candidate seam graphs**, unwraps each, and picks the highest-scoring candidate under the active mode:

$$\text{Score} = w_d \cdot (1 - \bar{D}) + w_v \cdot (1 - \bar{V}_{\text{seam}}) + w_c \cdot C_{\text{island}} + w_t \cdot (1 - \sigma_{\text{density}})$$

| Mode | $w_d$ (Distortion) | $w_v$ (Seam Visibility) | $w_c$ (Island Continuity) | $w_t$ (Texel Consistency) | Candidate Strategy |
|---|---|---|---|---|---|
| **1. Single Surface** | 0.25 | 0.30 | **0.40** | 0.05 | Minimal spanning cut tree; keeps 1–2 continuous islands |
| **2. Balanced** | **0.40** | 0.25 | 0.20 | 0.15 | Quad-flow cuts on occluded loops; low stretch, moderate seams |
| **3. Painting** | 0.25 | **0.35** | 0.30 | 0.10 | Pushes seams behind head/under arms for uninterrupted Procreate brushes |
| **4. Game Asset** | **0.35** | 0.10 | 0.15 | **0.40** | Axis-aligned islands, hard-surface angle splits, uniform texel packing |
| **5. Manual Hybrid** | 0.45 | 0.20 | 0.20 | 0.15 | Locks all artist seams; evaluates optional helper cuts only if foldover occurs |

### 7.3 UV Packer & Priority Regions
1. **Equal Texel Density**: Scales every island $k$ by $\sqrt{A_{3D,k} / A_{2D,k}}$ before packing.
2. **Priority Regions (`2x`, `4x`, `8x`)**: Artists tag islands (`Face`, `Hands`, `Logos`, `Decals`) to multiply their linear texel scale (`2x`, `4x`, or `8x` area/linear budget depending on mode), giving facial features crisp Procreate brushwork.
3. **Orientation & Skyline Packing**: Tests $0^\circ, 90^\circ, 180^\circ, 270^\circ$ rotations (plus PCA bounding-box alignment), sorts by height descending, and packs with exact pixel-derived UV margin padding into $[m, 1-m]^2$.

---

## 8. Seam Editing System & Quad Flow Mode

### Direct 3D Gestures
- **Apple Pencil Draw**: Samples screen ray hits on mesh triangles and connects consecutive vertices via **edge-length + quad-alignment Dijkstra** (`shortestEdgePath`), snapping cleanly to mesh edges.
- **Tap Edge**: Toggles a single edge seam.
- **Double-Tap Edge Loop**: Calls `traceQuadEdgeLoop` across valence-4 opposite quad edges to toggle an entire anatomical/hard-surface loop in one tap.
- **Swipe Along Flow**: Traces $N$ edges along the swipe tangent vector (`traceDirectionalFlow`).

### Quad Flow Analyzer
- Detects **Face loops**, **Cloth loops**, **Limb loops**, and **Hard-surface panel boundaries** (dihedral angle $> 35^\circ$).
- Scores visibility (back-facing normal $-Z$, concave crease, or hidden under-surface).
- Presents ranked suggestions (`"Behind ear • 91% confidence • ~38% improvement"`) as glowing cyan loops on the mesh.

### Speculative Preview (Zero-Risk Editing)
Before committing a seam edit, `SeamEditorEngine.previewSeamChange` re-solves **only the affected island(s)** in the background and computes:
- `Current distortion score` (e.g., `11.2%`)
- `Projected distortion score` (e.g., `4.8%`)
- Temporary 3D heatmap overlay so the artist taps **Apply** or **Cancel** with total certainty.

---

## 9. Distortion Analysis & Texture Validation

### Exact $2\times 2$ Jacobian SVD
For every triangle $(p_0, p_1, p_2) \in \mathbb{R}^3$ and UV $(u_0, u_1, u_2) \in \mathbb{R}^2$:
1. Construct local orthonormal 2D basis $(e_1, e_2)$ in the triangle plane.
2. Normalize UVs by global scale factor $s = \sqrt{\sum A_{3D} / \sum A_{2D}}$.
3. Compute Jacobian $J = [s\Delta u_1, s\Delta u_2] \cdot [p_{\text{2D},1}, p_{\text{2D},2}]^{-1} \in \mathbb{R}^{2\times 2}$.
4. Closed-form singular values $\sigma_1 \ge \sigma_2 \ge 0$ classify each triangle:
   - **Green (Good):** $\sigma_1 \le 1.06$ and $\sigma_2 \ge 0.85$
   - **Yellow (Moderate Stretch):** $1.06 < \sigma_1 \le 1.18$
   - **Red (Severe Stretch):** $\sigma_1 > 1.18$ (or flipped Jacobian $\det J \le 0$)
   - **Blue (Compression):** $\sigma_2 < 0.85$

### Texture Validation Mode (Pre-Export)
- **Stretch Risk:** Flags textured faces where Jacobian stretch exceeds `1.15`.
- **Resolution Density:** Reports min/mean/max `px / 3D-unit` across islands (detecting blurry hands or oversized background shells).
- **Visible Seam Risk:** Samples imported Procreate PNG pixels on both UV sides of every seam edge; flags color deltas $> 18\%$ or unpadded margin bleed.

---

## 10. File Formats

| Format | Import | Export | Notes |
|---|---|---|---|
| **OBJ (+ MTL)** | Streaming line parser (`v`, `vt`, `vn`, `f` tri/quad/ngon) | Preserves original quads & exact locked `vt` + `.mtl` map_Kd | Zero re-triangulation of quad meshes when quad list is intact |
| **GLB (glTF 2.0)** | Binary chunk parser (`JSON` + `BIN`) | 4-byte aligned `JSON` + `BIN` with embedded PNG texture | Exports exact locked `TEXCOORD_0` and PBR `baseColorTexture` |
| **PNG UV Guide** | Painted PNG via `CGImage` / `ImageIO` | **2048 / 4096 / 8192** RGBA PNG | Tiled 256px-band rasterizer (`< 8 MB` RAM), Transparent/White/Black, wireframe, island labels, margin padding |
| **`.quadwrap`** | Native project bundle | JSON manifest + binary `MeshData` + `painted.png` | Stores `uvLockState` checksum to guarantee Procreate round-trip stability |

---

## 11. Performance Strategy for iPad 6th Gen (A10 / 2 GB RAM)

1. **Fast Startup (< 1.5s):** Lazy-initialize Metal pipelines and defer texture/solver allocations until mesh import.
2. **Coarse-to-Fine Interactive Solve:** Islands $> 8,000$ triangles run a simplified/capped-iteration proxy preview (`< 120 ms`) during Pencil drags, followed by full-resolution refinement on background `Task.detached(priority: .userInitiated)`.
3. **Tiled 8192×8192 PNG Export:** Never allocate a 256 MB full-frame RGBA array; rasterize and Deflate-compress in 256-row horizontal stripes (`8 MB` peak).
4. **Memory Warning Eviction:** Listen to `UIApplication.didReceiveMemoryWarningNotification` to drop CPU-side full-res painted texture cache and undo snapshots beyond the last 5 states.
5. **Zero Copy / Value Types:** `MeshData` uses flat contiguous ContiguousArrays/Arrays with minimal heap object overhead.

---

## 12. MVP Roadmap

- **Milestone 1 (Weeks 1–3): Foundation & Viewport** — `MeshData`, `HalfEdgeTopology`, OBJ/GLB import, Metal single-pass matcap + wireframe renderer, touch orbit/pinch.
- **Milestone 2 (Weeks 4–7): UV Solver, Heatmap & Seam Editor** — ABF++, LSCM (`SparseCSRMatrix` + PCG), Sander stretch relaxation, SVD Distortion Heatmap, Apple Pencil seam stroke/loop/flow + speculative preview HUD, Quad Flow analyzer.
- **Milestone 3 (Weeks 8–10): Packing, PNG Guide & UV Lock** — Priority Region packer (`2x/4x/8x`), tiled 2048/4096/8192 PNG guide exporter, Procreate PNG re-import, immutable `UVLockState` checksum.
- **Milestone 4 (Weeks 11–12): Validation, Export & A10 Profiling** — Texture Validation Mode (stretch/density/seam-risk), bleed margin dilation, OBJ/GLB+PNG export, Instruments/Jetsam profiling on physical iPad 6th Gen at 100k tris.

---

## 13. Future Roadmap & Implementation Map

### Post-MVP Roadmap
- **Mirror / Symmetry Seam Painting:** Automatic X-axis topological mirroring for character sculpts.
- **Procreate Helper Layers:** Optional baked Ambient Occlusion & Curvature cavity guides exported alongside the UV wireframe PNG.
- **UDIM Tile Support (v1.5):** Multi-tile 4K packing for hero characters while still fitting A10 memory via single-tile streaming.
- **iPadOS Drag & Drop + Side-by-Side:** Drag PNG directly into Procreate Split View and drop painted PNG back into QuadWrap.

### Implementation Map
- `Sources/QuadWrapCore/Models/` — `QuadWrapTypes.swift`, `MeshData.swift`
- `Sources/QuadWrapCore/Topology/` — `HalfEdgeTopology.swift`
- `Sources/QuadWrapCore/Analysis/` — `QuadFlowAnalyzer.swift`, `DistortionAnalyzer.swift`
- `Sources/QuadWrapCore/UV/` — `UVSolver.swift`, `UVPacker.swift`
- `Sources/QuadWrapCore/Seam/` — `SeamEditorEngine.swift`
- `Sources/QuadWrapCore/IO/` — `MeshIO.swift`, `PNGGuideExporter.swift`
- `Sources/QuadWrapApp/Rendering/` — `Shaders.metal`, `MetalViewportRenderer.swift`
- `Sources/QuadWrapApp/State/` — `WorkspaceViewModel.swift`
- `Sources/QuadWrapApp/UI/` — `MainWorkspaceView.swift`, `QuadWrapApp.swift`
- `Tests/QuadWrapCoreTests/` — `QuadWrapCoreTests.swift`
