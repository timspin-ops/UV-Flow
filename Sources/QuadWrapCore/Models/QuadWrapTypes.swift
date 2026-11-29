import Foundation
import simd

/// Surface organization strategies controlling multi-candidate UV scoring and seam cuts.
public enum SurfaceMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case singleSurface = "Single Surface"
    case balanced = "Balanced"
    case painting = "Painting"
    case gameAsset = "Game Asset"
    case manualHybrid = "Manual Hybrid"

    public var id: String { rawValue }

    public var subtitle: String {
        switch self {
        case .singleSurface: return "Fewest seams"
        case .balanced: return "Low stretch & clean seams"
        case .painting: return "Large paintable regions"
        case .gameAsset: return "Tight packing & uniform density"
        case .manualHybrid: return "Artist-controlled seams"
        }
    }

    /// Weights: (distortion, seamVisibility, islandContinuity, densityConsistency)
    public var weights: (distortion: Float, visibility: Float, continuity: Float, density: Float) {
        switch self {
        case .singleSurface: return (0.25, 0.30, 0.40, 0.05)
        case .balanced:      return (0.40, 0.25, 0.20, 0.15)
        case .painting:      return (0.25, 0.35, 0.30, 0.10)
        case .gameAsset:     return (0.35, 0.10, 0.15, 0.40)
        case .manualHybrid:  return (0.45, 0.20, 0.20, 0.15)
        }
    }
}

public enum PriorityCategory: String, CaseIterable, Codable, Sendable, Identifiable {
    case standard = "Standard"
    case face = "Face"
    case hands = "Hands"
    case logos = "Logos"
    case decals = "Decals"

    public var id: String { rawValue }
}

public enum PriorityScale: Int, CaseIterable, Codable, Sendable, Identifiable {
    case x1 = 1
    case x2 = 2
    case x4 = 4
    case x8 = 8

    public var id: Int { rawValue }
    public var label: String { "\(rawValue)x" }
    public var linearFactor: Float { sqrt(Float(rawValue)) }
}

public enum DistortionClass: UInt8, Codable, Sendable {
    case good = 0
    case moderateStretch = 1
    case severeStretch = 2
    case compression = 3
}

public struct TriangleDistortion: Sendable {
    public let sigma1: Float
    public let sigma2: Float
    public let areaRatio: Float
    public let stretchMagnitude: Float
    public let classification: DistortionClass
    public let flipped: Bool

    public init(
        sigma1: Float,
        sigma2: Float,
        areaRatio: Float,
        stretchMagnitude: Float,
        classification: DistortionClass,
        flipped: Bool
    ) {
        self.sigma1 = sigma1
        self.sigma2 = sigma2
        self.areaRatio = areaRatio
        self.stretchMagnitude = stretchMagnitude
        self.classification = classification
        self.flipped = flipped
    }
}

public struct DistortionReport: Sendable {
    public let overallScorePercent: Float
    public let perTriangle: [TriangleDistortion]
    public let goodCount: Int
    public let moderateCount: Int
    public let severeCount: Int
    public let compressedCount: Int
    public let flippedCount: Int

    public static let empty = DistortionReport(
        overallScorePercent: 0,
        perTriangle: [],
        goodCount: 0,
        moderateCount: 0,
        severeCount: 0,
        compressedCount: 0,
        flippedCount: 0
    )

    public init(
        overallScorePercent: Float,
        perTriangle: [TriangleDistortion],
        goodCount: Int,
        moderateCount: Int,
        severeCount: Int,
        compressedCount: Int,
        flippedCount: Int
    ) {
        self.overallScorePercent = overallScorePercent
        self.perTriangle = perTriangle
        self.goodCount = goodCount
        self.moderateCount = moderateCount
        self.severeCount = severeCount
        self.compressedCount = compressedCount
        self.flippedCount = flippedCount
    }
}

public enum SeamFlowCategory: String, Codable, Sendable {
    case faceLoop = "Face Loop"
    case clothLoop = "Cloth Loop"
    case limbLoop = "Limb Loop"
    case hardSurfacePanel = "Hard Surface Panel"
    case userDrawn = "User Seam"
}

public struct SeamSuggestion: Identifiable, Sendable {
    public let id: UUID
    public let label: String
    public let category: SeamFlowCategory
    public let edges: [EdgeKey]
    public let confidence: Float
    public let expectedDistortionImprovementPercent: Float
    public let visibilityScore: Float

    public init(
        id: UUID = UUID(),
        label: String,
        category: SeamFlowCategory,
        edges: [EdgeKey],
        confidence: Float,
        expectedDistortionImprovementPercent: Float,
        visibilityScore: Float
    ) {
        self.id = id
        self.label = label
        self.category = category
        self.edges = edges
        self.confidence = confidence
        self.expectedDistortionImprovementPercent = expectedDistortionImprovementPercent
        self.visibilityScore = visibilityScore
    }
}

public struct SeamPreviewResult: Sendable {
    public let proposedAdded: Set<EdgeKey>
    public let proposedRemoved: Set<EdgeKey>
    public let currentScorePercent: Float
    public let projectedScorePercent: Float
    public let affectedIslandIDs: Set<Int32>
    public let previewMesh: MeshData
    public let previewReport: DistortionReport

    public var improvementPercent: Float {
        guard currentScorePercent > 0.001 else { return 0 }
        return ((currentScorePercent - projectedScorePercent) / currentScorePercent) * 100.0
    }
}

public enum UVLockState: Equatable, Codable, Sendable {
    case unlocked
    case locked(uvChecksum: String, lockedAt: Date)

    public var isLocked: Bool {
        if case .locked = self { return true }
        return false
    }
}

public enum PNGResolution: Int, CaseIterable, Codable, Sendable, Identifiable {
    case r2048 = 2048
    case r4096 = 4096
    case r8192 = 8192

    public var id: Int { rawValue }
    public var label: String { "\(rawValue)px" }
}

public enum PNGBackgroundStyle: String, CaseIterable, Codable, Sendable, Identifiable {
    case transparent = "Transparent"
    case white = "White"
    case black = "Black"

    public var id: String { rawValue }
}

public struct PNGExportConfig: Codable, Sendable {
    public var resolution: PNGResolution
    public var background: PNGBackgroundStyle
    public var includeWireframe: Bool
    public var includeIslandLabels: Bool
    public var marginPixels: Int

    public init(
        resolution: PNGResolution = .r4096,
        background: PNGBackgroundStyle = .white,
        includeWireframe: Bool = true,
        includeIslandLabels: Bool = true,
        marginPixels: Int = 16
    ) {
        self.resolution = resolution
        self.background = background
        self.includeWireframe = includeWireframe
        self.includeIslandLabels = includeIslandLabels
        self.marginPixels = marginPixels
    }
}

public struct TextureValidationReport: Sendable {
    public let stretchRiskPercent: Float
    public let minTexelDensity: Float
    public let maxTexelDensity: Float
    public let meanTexelDensity: Float
    public let visibleSeamRiskEdges: [EdgeKey]
    public let seamRiskScorePercent: Float
    public let warnings: [String]

    public var densitySpreadRatio: Float {
        guard minTexelDensity > 0.0001 else { return 1.0 }
        return maxTexelDensity / minTexelDensity
    }
}

public struct OverlaySettings: Equatable, Sendable {
    public var showWireframe: Bool = false
    public var showSeams: Bool = true
    public var showDistortionHeatmap: Bool = true
    public var showTexturePreview: Bool = false
    public var showQuadFlowSuggestions: Bool = true
    public var validationMode: Bool = false

    public init() {}
}

public enum WorkflowStage: String, CaseIterable, Sendable {
    case unwrap = "1. Unwrap"
    case seams = "2. Seams"
    case paint = "3. Paint"
    case validateExport = "4. Export"
}

public enum QuadWrapError: Error, LocalizedError, Sendable {
    case uvLocked(reason: String)
    case invalidMesh(String)
    case ioFailure(String)
    case solverFailed(String)

    public var errorDescription: String? {
        switch self {
        case .uvLocked(let reason): return "UVs are locked: \(reason)"
        case .invalidMesh(let msg): return "Invalid mesh: \(msg)"
        case .ioFailure(let msg): return "I/O error: \(msg)"
        case .solverFailed(let msg): return "UV solver error: \(msg)"
        }
    }
}
