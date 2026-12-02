import Foundation
import simd

/// Priority-aware UV Packer supporting Equal Texel Density and 2x/4x/8x Priority Regions.
public enum UVPacker {

    private struct IslandBox {
        let island: UVIsland
        var uvs: [SIMD2<Float>]
        var width: Float
        var height: Float
        var minUV: SIMD2<Float>
    }

    public static func pack(
        mesh: inout MeshData,
        islands: [UVIsland],
        equalTexelDensity: Bool = true,
        marginUV: Float = 0.005
    ) {
        guard !islands.isEmpty else { return }

        let unlockedIslands = islands.filter { !(mesh.islandTransforms[$0.id]?.isLocked ?? false) }
        guard !unlockedIslands.isEmpty else { return }

        var boxes: [IslandBox] = []
        boxes.reserveCapacity(unlockedIslands.count)

        for island in unlockedIslands {
            let transform = mesh.islandTransforms[island.id] ?? IslandTransform()
            // Gather local vertex UVs from mesh.cornerUVs
            var localUVs = Array(repeating: SIMD2<Float>.zero, count: island.vertexCount)
            var area3D: Float = 0
            var area2D: Float = 0

            for (li, gTriIdx) in island.triangleIndices.enumerated() {
                let lt = island.localTriangles[li]
                let gt = mesh.triangles[gTriIdx]
                let u0 = mesh.cornerUVs[gTriIdx * 3 + 0]
                let u1 = mesh.cornerUVs[gTriIdx * 3 + 1]
                let u2 = mesh.cornerUVs[gTriIdx * 3 + 2]
                localUVs[Int(lt.x)] = u0
                localUVs[Int(lt.y)] = u1
                localUVs[Int(lt.z)] = u2

                let p0 = mesh.positions[Int(gt.x)], p1 = mesh.positions[Int(gt.y)], p2 = mesh.positions[Int(gt.z)]
                area3D += 0.5 * simd_length(simd_cross(p1 - p0, p2 - p0))
                let d1 = u1 - u0, d2 = u2 - u0
                area2D += 0.5 * abs(d1.x * d2.y - d1.y * d2.x)
            }

            // Equal texel density normalization + 2x/4x/8x priority scale + manual island scale
            let priority = mesh.islandPriorities[island.id] ?? IslandPriority()
            let userScale = max(0.25, min(4.0, transform.scale))
            let priorityFactor = priority.scale.linearFactor * userScale
            if equalTexelDensity, area2D > 1e-9, area3D > 1e-9 {
                let scale = sqrt(area3D / area2D) * priorityFactor
                for i in 0..<localUVs.count { localUVs[i] *= scale }
            } else {
                for i in 0..<localUVs.count { localUVs[i] *= priorityFactor }
            }

            // Apply explicit user rotation if set; otherwise choose 0/90/180/270 minimizing shelf height
            var bestUVs = localUVs
            var bestBounds = bounds(of: localUVs)
            if abs(transform.rotationRadians) > 1e-4 {
                let ca = cos(transform.rotationRadians), sa = sin(transform.rotationRadians)
                bestUVs = localUVs.map { u in SIMD2<Float>(u.x * ca - u.y * sa, u.x * sa + u.y * ca) }
                bestBounds = bounds(of: bestUVs)
            } else {
                for rotIdx in 1..<4 {
                    let rotated = rotate90(localUVs, steps: rotIdx)
                    let b = bounds(of: rotated)
                    if b.size.y < bestBounds.size.y || (abs(b.size.y - bestBounds.size.y) < 1e-4 && b.size.x < bestBounds.size.x) {
                        bestUVs = rotated
                        bestBounds = b
                    }
                }
            }

            boxes.append(
                IslandBox(
                    island: island,
                    uvs: bestUVs,
                    width: max(1e-4, bestBounds.size.x),
                    height: max(1e-4, bestBounds.size.y),
                    minUV: bestBounds.min
                )
            )
        }

        // Sort tallest islands first for skyline/shelf packing
        boxes.sort { $0.height > $1.height }

        let totalArea = boxes.reduce(Float(0)) { $0 + $1.width * $1.height }
        let targetSpan = max(1e-3, sqrt(totalArea) * 1.15)
        let pad = marginUV * targetSpan

        var cursorX: Float = 0
        var cursorY: Float = 0
        var shelfHeight: Float = 0
        var usedWidth: Float = 0
        var placements = Array(repeating: SIMD2<Float>.zero, count: boxes.count)

        for i in 0..<boxes.count {
            let bw = boxes[i].width + pad
            let bh = boxes[i].height + pad
            if cursorX > 0 && cursorX + bw > targetSpan {
                cursorX = 0
                cursorY += shelfHeight
                shelfHeight = 0
            }
            placements[i] = SIMD2<Float>(cursorX, cursorY)
            cursorX += bw
            shelfHeight = max(shelfHeight, bh)
            usedWidth = max(usedWidth, cursorX)
        }
        let usedHeight = cursorY + shelfHeight
        let maxDim = max(1e-5, max(usedWidth, usedHeight))
        let usableSpan = max(0.1, 1.0 - marginUV * 2.0)
        let globalScale = usableSpan / maxDim

        // Write normalized [marginUV, 1 - marginUV] UVs back to mesh.cornerUVs
        for (idx, box) in boxes.enumerated() {
            let offset = placements[idx]
            let shifted: [SIMD2<Float>] = box.uvs.map { uv in
                let local = uv - box.minUV
                return (local + offset) * globalScale + SIMD2<Float>(repeating: marginUV)
            }
            for (li, gTriIdx) in box.island.triangleIndices.enumerated() {
                let lt = box.island.localTriangles[li]
                mesh.cornerUVs[gTriIdx * 3 + 0] = shifted[Int(lt.x)]
                mesh.cornerUVs[gTriIdx * 3 + 1] = shifted[Int(lt.y)]
                mesh.cornerUVs[gTriIdx * 3 + 2] = shifted[Int(lt.z)]
            }
        }
    }

    private static func bounds(of uvs: [SIMD2<Float>]) -> (min: SIMD2<Float>, size: SIMD2<Float>) {
        guard let first = uvs.first else { return (.zero, .zero) }
        var lo = first, hi = first
        for u in uvs {
            lo = simd_min(lo, u)
            hi = simd_max(hi, u)
        }
        return (lo, hi - lo)
    }

    private static func rotate90(_ uvs: [SIMD2<Float>], steps: Int) -> [SIMD2<Float>] {
        uvs.map { u in
            switch steps & 3 {
            case 1: return SIMD2<Float>(-u.y, u.x)
            case 2: return SIMD2<Float>(-u.x, -u.y)
            case 3: return SIMD2<Float>(u.y, -u.x)
            default: return u
            }
        }
    }
}
