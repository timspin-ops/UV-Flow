import Foundation
import simd

/// Elevation rings for guided 360° object photogrammetry capture (Phase 4).
public enum CaptureRing: String, Codable, CaseIterable, Sendable {
    case bottom   // ~15°–25° low orbit
    case middle   // ~40°–55° object center orbit
    case top      // ~70°–85° downward orbit
    case closeUp  // Optional detail shots

    public var targetSlotCount: Int {
        switch self {
        case .bottom: return 16
        case .middle: return 16
        case .top: return 10
        case .closeUp: return 0
        }
    }

    public var targetElevationDegrees: Float {
        switch self {
        case .bottom: return 20
        case .middle: return 45
        case .top: return 75
        case .closeUp: return 35
        }
    }
}

public enum CoverageStatus: String, Codable, Sendable {
    case green   // Sufficient sharp coverage
    case yellow  // Weak coverage or QA warning
    case red     // Missing data
}

/// Industry-standard reconstruction quality presets + target vertex density controls.
public enum ReconstructionQuality: String, Codable, CaseIterable, Sendable {
    case draft     // Fast TSDF / preview (~10k–25k verts)
    case standard  // Balanced Screened Poisson (~50k–100k verts)
    case high      // High density MVS + Poisson (~250k verts)
    case ultra     // Maximum mesh detail (~500k–1M verts)

    public var defaultTargetVertices: Int {
        switch self {
        case .draft: return 25_000
        case .standard: return 100_000
        case .high: return 250_000
        case .ultra: return 1_000_000
        }
    }
}

public struct PhotoQAResult: Sendable {
    public let sharpnessVariance: Float
    public let clippedExposurePercent: Float
    public let overlapScore: Float
    public let warnings: [String]

    public var isAcceptable: Bool { warnings.isEmpty }
}

public struct CapturedFrameRecord: Identifiable, Sendable {
    public let id: UUID
    public let imageURL: URL
    public let ring: CaptureRing
    public let azimuthDegrees: Float
    public let elevationDegrees: Float
    public let cameraTransform: simd_float4x4
    public let qa: PhotoQAResult

    public init(
        id: UUID = UUID(),
        imageURL: URL,
        ring: CaptureRing,
        azimuthDegrees: Float,
        elevationDegrees: Float,
        cameraTransform: simd_float4x4 = matrix_identity_float4x4,
        qa: PhotoQAResult
    ) {
        self.id = id
        self.imageURL = imageURL
        self.ring = ring
        self.azimuthDegrees = azimuthDegrees
        self.elevationDegrees = elevationDegrees
        self.cameraTransform = cameraTransform
        self.qa = qa
    }
}

public struct CaptureSlotState: Sendable {
    public let ring: CaptureRing
    public let azimuthDegrees: Float
    public let status: CoverageStatus
}

/// Pre-accept on-device photo validator (motion blur / focus, exposure clipping, and frame overlap).
public enum CapturePhotoQA {
    public static func validate(
        luma: [UInt8],
        width: Int,
        height: Int,
        previousLuma: [UInt8]? = nil
    ) -> PhotoQAResult {
        let count = max(1, width * height)
        var clipped = 0
        var histA = [Float](repeating: 0, count: 16)
        var histB = [Float](repeating: 0, count: 16)

        for i in 0..<min(luma.count, count) {
            let y = luma[i]
            if y < 6 || y > 249 { clipped += 1 }
            histA[min(15, Int(y) / 16)] += 1
            if let prev = previousLuma, i < prev.count {
                histB[min(15, Int(prev[i]) / 16)] += 1
            }
        }

        let x0 = max(1, Int(Float(width) * 0.15))
        let x1 = min(width - 2, Int(Float(width) * 0.85))
        let y0 = max(1, Int(Float(height) * 0.15))
        let y1 = min(height - 2, Int(Float(height) * 0.85))
        var sum: Float = 0, sum2: Float = 0, samples = 0
        if x0 <= x1 && y0 <= y1 {
            for y in y0...y1 {
                for x in x0...x1 {
                    let idx = y * width + x
                    let lap = -4 * Float(luma[idx])
                        + Float(luma[idx - 1]) + Float(luma[idx + 1])
                        + Float(luma[idx - width]) + Float(luma[idx + width])
                    sum += lap
                    sum2 += lap * lap
                    samples += 1
                }
            }
        }
        let mean = samples > 0 ? sum / Float(samples) : 0
        let variance = samples > 0 ? max(0, sum2 / Float(samples) - mean * mean) : 0
        let clippedPct = (Float(clipped) / Float(count)) * 100.0

        var overlap: Float = 1.0
        if previousLuma != nil {
            var dot: Float = 0, normA: Float = 0, normB: Float = 0
            for b in 0..<16 {
                dot += histA[b] * histB[b]
                normA += histA[b] * histA[b]
                normB += histB[b] * histB[b]
            }
            overlap = (normA > 0 && normB > 0) ? dot / sqrt(normA * normB) : 0
        }

        var warnings: [String] = []
        if variance < 35 { warnings.append("Motion blur / out of focus") }
        if clippedPct > 18 { warnings.append("Exposure clipped (\(Int(clippedPct))%)") }
        if previousLuma != nil && overlap < 0.45 { warnings.append("Low overlap with previous frame") }
        return PhotoQAResult(
            sharpnessVariance: variance,
            clippedExposurePercent: clippedPct,
            overlapScore: overlap,
            warnings: warnings
        )
    }
}

/// Manages the 3-Ring Guided Capture dome, coverage scoring, and recommended next camera position.
public struct GuidedCaptureCoordinator: Sendable {
    public private(set) var frames: [CapturedFrameRecord] = []
    public var quality: ReconstructionQuality = .standard
    public var targetVertexCount: Int = 100_000

    public init() {}

    public mutating func addFrame(_ record: CapturedFrameRecord) {
        frames.append(record)
    }

    public func evaluateCoverage() -> (slots: [CaptureSlotState], coveragePercent: Int, recommendedNext: CaptureSlotState?) {
        var allSlots: [CaptureSlotState] = []
        var greenCount = 0
        var nextRecommended: CaptureSlotState?

        for ring in [CaptureRing.bottom, .middle, .top] {
            let count = ring.targetSlotCount
            let step = 360.0 / Float(count)
            for s in 0..<count {
                let targetAz = Float(s) * step
                let matching = frames.filter { f in
                    guard f.ring == ring else { return false }
                    let diff = abs(((f.azimuthDegrees - targetAz + 540).truncatingRemainder(dividingBy: 360)) - 180)
                    return diff <= step * 0.65
                }
                let good = matching.contains { $0.qa.isAcceptable }
                let status: CoverageStatus = good ? .green : (matching.isEmpty ? .red : .yellow)
                let slot = CaptureSlotState(ring: ring, azimuthDegrees: targetAz, status: status)
                allSlots.append(slot)
                if status == .green {
                    greenCount += 1
                } else if nextRecommended == nil {
                    nextRecommended = slot
                }
            }
        }
        let pct = allSlots.isEmpty ? 0 : Int((Float(greenCount) / Float(allSlots.count)) * 100.0)
        return (allSlots, pct, nextRecommended)
    }
}
