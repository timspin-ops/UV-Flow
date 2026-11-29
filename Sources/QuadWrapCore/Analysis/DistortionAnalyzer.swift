import Foundation
import simd

/// Exact 2x2 Jacobian SVD UV distortion analyzer & pre-export texture validator.
public enum DistortionAnalyzer {

    public static func analyze(mesh: MeshData) -> DistortionReport {
        let triCount = mesh.triangleCount
        guard triCount > 0, mesh.cornerUVs.count == triCount * 3 else {
            return .empty
        }

        // Compute total 3D and 2D areas first so uniform island scale doesn't trigger false compression.
        var total3DArea: Double = 0
        var total2DArea: Double = 0

        for i in 0..<triCount {
            let tri = mesh.triangles[i]
            let p0 = mesh.positions[Int(tri.x)]
            let p1 = mesh.positions[Int(tri.y)]
            let p2 = mesh.positions[Int(tri.z)]
            total3DArea += Double(0.5 * simd_length(simd_cross(p1 - p0, p2 - p0)))

            let u0 = mesh.cornerUVs[i * 3]
            let u1 = mesh.cornerUVs[i * 3 + 1]
            let u2 = mesh.cornerUVs[i * 3 + 2]
            let d1 = u1 - u0, d2 = u2 - u0
            total2DArea += Double(0.5 * abs(d1.x * d2.y - d1.y * d2.x))
        }

        let uvScale: Float
        if total2DArea > 1e-12 && total3DArea > 1e-12 {
            uvScale = Float(sqrt(total3DArea / total2DArea))
        } else {
            uvScale = 1.0
        }

        var perTri: [TriangleDistortion] = []
        perTri.reserveCapacity(triCount)

        var weightedErrorSum: Double = 0
        var goodCount = 0, moderateCount = 0, severeCount = 0, compressedCount = 0, flippedCount = 0

        for i in 0..<triCount {
            let tri = mesh.triangles[i]
            let p0 = mesh.positions[Int(tri.x)]
            let p1 = mesh.positions[Int(tri.y)]
            let p2 = mesh.positions[Int(tri.z)]

            let e1 = p1 - p0
            let e2 = p2 - p0
            let len1 = simd_length(e1)
            let area3D = 0.5 * simd_length(simd_cross(e1, e2))

            if len1 < 1e-7 || area3D < 1e-10 {
                let td = TriangleDistortion(
                    sigma1: 1, sigma2: 1, areaRatio: 1,
                    stretchMagnitude: 0, classification: .good, flipped: false
                )
                perTri.append(td)
                goodCount += 1
                continue
            }

            // Orthonormal 2D frame on 3D triangle
            let xAxis = e1 / len1
            let n = simd_normalize(simd_cross(e1, e2))
            let yAxis = simd_cross(n, xAxis)

            let q1 = SIMD2<Float>(len1, 0)
            let q2 = SIMD2<Float>(simd_dot(e2, xAxis), simd_dot(e2, yAxis))

            let u0 = mesh.cornerUVs[i * 3] * uvScale
            let u1 = mesh.cornerUVs[i * 3 + 1] * uvScale
            let u2 = mesh.cornerUVs[i * 3 + 2] * uvScale

            let du1 = u1 - u0
            let du2 = u2 - u0

            // Invert 2x2 matrix [q1, q2] = [[q1.x, q2.x], [0, q2.y]]
            let detQ = q1.x * q2.y
            guard abs(detQ) > 1e-9 else {
                perTri.append(TriangleDistortion(sigma1: 2, sigma2: 0.5, areaRatio: 1, stretchMagnitude: 1, classification: .severeStretch, flipped: false))
                severeCount += 1
                continue
            }

            // J = [du1, du2] * inv([q1, q2])
            let inv00 = 1.0 / q1.x
            let inv01 = -q2.x / detQ
            let inv11 = 1.0 / q2.y

            let j00 = du1.x * inv00
            let j01 = du1.x * inv01 + du2.x * inv11
            let j10 = du1.y * inv00
            let j11 = du1.y * inv01 + du2.y * inv11

            let detJ = j00 * j11 - j01 * j10
            let flipped = detJ <= 0

            // Closed-form 2x2 SVD via J^T * J eigenvalues
            let a = j00 * j00 + j10 * j10
            let b = j00 * j01 + j10 * j11
            let c = j01 * j01 + j11 * j11
            let trace = a + c
            let diff = a - c
            let disc = sqrt(max(0, diff * diff + 4 * b * b))
            let lam1 = max(0, 0.5 * (trace + disc))
            let lam2 = max(0, 0.5 * (trace - disc))

            let s1 = sqrt(lam1)
            let s2 = sqrt(lam2)
            let stretchMag = max(abs(s1 - 1.0), abs(1.0 - s2))

            let cls: DistortionClass
            if flipped || s1 > 1.18 {
                cls = .severeStretch
                severeCount += 1
            } else if s1 > 1.06 {
                cls = .moderateStretch
                moderateCount += 1
            } else if s2 < 0.85 {
                cls = .compression
                compressedCount += 1
            } else {
                cls = .good
                goodCount += 1
            }
            if flipped { flippedCount += 1 }

            weightedErrorSum += Double(area3D) * Double(min(stretchMag, 2.0))
            perTri.append(
                TriangleDistortion(
                    sigma1: s1,
                    sigma2: s2,
                    areaRatio: abs(detJ),
                    stretchMagnitude: stretchMag,
                    classification: cls,
                    flipped: flipped
                )
            )
        }

        let scorePct: Float = total3DArea > 1e-12
            ? Float(min(100.0, (weightedErrorSum / total3DArea) * 100.0))
            : 0

        return DistortionReport(
            overallScorePercent: scorePct,
            perTriangle: perTri,
            goodCount: goodCount,
            moderateCount: moderateCount,
            severeCount: severeCount,
            compressedCount: compressedCount,
            flippedCount: flippedCount
        )
    }

    /// Evaluates painted PNG texture quality (stretch risk, texel density variance, cross-seam pixel jumps).
    public static func validateTexture(
        mesh: MeshData,
        topology: HalfEdgeTopology,
        distortion: DistortionReport,
        rgbaPixels: [UInt8],
        width: Int,
        height: Int
    ) -> TextureValidationReport {
        var densities: [Float] = []
        densities.reserveCapacity(mesh.triangleCount)

        for i in 0..<mesh.triangleCount {
            let tri = mesh.triangles[i]
            let e1 = mesh.positions[Int(tri.y)] - mesh.positions[Int(tri.x)]
            let e2 = mesh.positions[Int(tri.z)] - mesh.positions[Int(tri.x)]
            let area3D = max(1e-8, 0.5 * simd_length(simd_cross(e1, e2)))

            let u0 = mesh.cornerUVs[i * 3]
            let u1 = mesh.cornerUVs[i * 3 + 1]
            let u2 = mesh.cornerUVs[i * 3 + 2]
            let du1 = (u1 - u0) * SIMD2<Float>(Float(width), Float(height))
            let du2 = (u2 - u0) * SIMD2<Float>(Float(width), Float(height))
            let areaPx = 0.5 * abs(du1.x * du2.y - du1.y * du2.x)
            densities.append(sqrt(areaPx / area3D))
        }

        let minD = densities.min() ?? 0
        let maxD = densities.max() ?? 0
        let meanD = densities.isEmpty ? 0 : densities.reduce(0, +) / Float(densities.count)

        @inline(__always)
        func sampleRGB(_ uv: SIMD2<Float>) -> SIMD3<Float> {
            guard width > 0, height > 0, rgbaPixels.count >= width * height * 4 else { return .zero }
            let x = max(0, min(width - 1, Int(uv.x * Float(width))))
            let y = max(0, min(height - 1, Int((1.0 - uv.y) * Float(height))))
            let idx = (y * width + x) * 4
            return SIMD3<Float>(Float(rgbaPixels[idx]), Float(rgbaPixels[idx + 1]), Float(rgbaPixels[idx + 2])) / 255.0
        }

        // Map each seam edge to midpoint UV on both adjacent triangles and check color discontinuity
        var seamRiskEdges: [EdgeKey] = []
        for edge in mesh.seamEdges {
            guard let tris = topology.edgeToTriangles[edge], tris.count == 2 else { continue }
            let tA = tris[0], tB = tris[1]
            func midUV(_ triIdx: Int) -> SIMD2<Float>? {
                let t = mesh.triangles[triIdx]
                let corners = [t.x, t.y, t.z]
                guard let c0 = corners.firstIndex(of: edge.v0),
                      let c1 = corners.firstIndex(of: edge.v1) else { return nil }
                return (mesh.cornerUVs[triIdx * 3 + c0] + mesh.cornerUVs[triIdx * 3 + c1]) * 0.5
            }
            if let uvA = midUV(tA), let uvB = midUV(tB) {
                let delta = simd_length(sampleRGB(uvA) - sampleRGB(uvB))
                if delta > 0.22 {
                    seamRiskEdges.append(edge)
                }
            }
        }

        let stretchRisk = distortion.overallScorePercent
        let seamRiskPct = mesh.seamEdges.isEmpty ? 0 : (Float(seamRiskEdges.count) / Float(mesh.seamEdges.count)) * 100.0
        var warnings: [String] = []
        if distortion.severeCount > 0 {
            warnings.append("\(distortion.severeCount) faces show severe stretch (>18%).")
        }
        if !seamRiskEdges.isEmpty {
            warnings.append("\(seamRiskEdges.count) seam edges have visible cross-seam color jumps.")
        }
        if minD > 0 && (maxD / minD) > 3.0 {
            warnings.append("Large texel density spread (\(String(format: "%.1fx", maxD / minD))) outside priority islands.")
        }

        return TextureValidationReport(
            stretchRiskPercent: stretchRisk,
            minTexelDensity: minD,
            maxTexelDensity: maxD,
            meanTexelDensity: meanD,
            visibleSeamRiskEdges: seamRiskEdges,
            seamRiskScorePercent: seamRiskPct,
            warnings: warnings
        )
    }
}
