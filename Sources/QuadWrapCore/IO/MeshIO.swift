import Foundation
import simd

/// Streaming Wavefront OBJ (+MTL) and Binary glTF 2.0 (GLB) importer/exporter.
/// Preserves exact approved UV coordinates during export.
public enum OBJCodec {

    public static func load(from url: URL) throws -> MeshData {
        let text = try String(contentsOf: url, encoding: .utf8)
        return try parse(objString: text, name: url.deletingPathExtension().lastPathComponent)
    }

    public static func parse(objString: String, name: String = "Model") throws -> MeshData {
        var positions: [SIMD3<Float>] = []
        var uvs: [SIMD2<Float>] = []
        var normals: [SIMD3<Float>] = []
        var triangles: [SIMD3<UInt32>] = []
        var quads: [SIMD4<UInt32>] = []
        var cornerUVs: [SIMD2<Float>] = []

        objString.enumerateLines { rawLine, _ in
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { return }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let tag = parts.first else { return }

            switch tag {
            case "v" where parts.count >= 4:
                if let x = Float(parts[1]), let y = Float(parts[2]), let z = Float(parts[3]) {
                    positions.append(SIMD3<Float>(x, y, z))
                }
            case "vt" where parts.count >= 3:
                if let u = Float(parts[1]), let v = Float(parts[2]) {
                    uvs.append(SIMD2<Float>(u, v))
                }
            case "vn" where parts.count >= 4:
                if let x = Float(parts[1]), let y = Float(parts[2]), let z = Float(parts[3]) {
                    normals.append(SIMD3<Float>(x, y, z))
                }
            case "f" where parts.count >= 4:
                var faceV: [UInt32] = []
                var faceVT: [SIMD2<Float>] = []
                for token in parts.dropFirst() {
                    let comps = token.split(separator: "/", omittingEmptySubsequences: false)
                    guard let vRaw = Int(comps[0]) else { continue }
                    let vIdx = vRaw > 0 ? vRaw - 1 : positions.count + vRaw
                    guard vIdx >= 0, vIdx < positions.count else { continue }
                    faceV.append(UInt32(vIdx))

                    if comps.count >= 2, let vtRaw = Int(comps[1]) {
                        let vtIdx = vtRaw > 0 ? vtRaw - 1 : uvs.count + vtRaw
                        faceVT.append((vtIdx >= 0 && vtIdx < uvs.count) ? uvs[vtIdx] : .zero)
                    } else {
                        faceVT.append(.zero)
                    }
                }
                guard faceV.count >= 3 else { return }
                if faceV.count == 4 {
                    quads.append(SIMD4<UInt32>(faceV[0], faceV[1], faceV[2], faceV[3]))
                }
                for k in 1..<(faceV.count - 1) {
                    triangles.append(SIMD3<UInt32>(faceV[0], faceV[k], faceV[k + 1]))
                    cornerUVs.append(faceVT[0])
                    cornerUVs.append(faceVT[k])
                    cornerUVs.append(faceVT[k + 1])
                }
            default:
                break
            }
        }

        guard !positions.isEmpty, !triangles.isEmpty else {
            throw QuadWrapError.invalidMesh("OBJ contains no valid geometry.")
        }

        return MeshData(
            name: name,
            positions: positions,
            normals: normals.count == positions.count ? normals : [],
            cornerUVs: cornerUVs,
            triangles: triangles,
            quads: quads
        )
    }

    /// Exports OBJ + optional MTL referencing `textureFilename`, writing exact approved `vt` coordinates.
    public static func exportString(mesh: MeshData, mtlFilename: String? = nil) -> String {
        var out = "# Exported by QuadWrap (UVs locked: \(mesh.uvLockState.isLocked))\n"
        if let mtl = mtlFilename {
            out += "mtllib \(mtl)\nusemtl QuadWrapMat\n"
        }
        for p in mesh.positions {
            out += String(format: "v %.6f %.6f %.6f\n", p.x, p.y, p.z)
        }
        for n in mesh.normals {
            out += String(format: "vn %.6f %.6f %.6f\n", n.x, n.y, n.z)
        }
        for uv in mesh.cornerUVs {
            out += String(format: "vt %.6f %.6f\n", uv.x, uv.y)
        }
        let hasNormals = mesh.normals.count == mesh.positions.count
        for (ti, tri) in mesh.triangles.enumerated() {
            let v0 = Int(tri.x) + 1, v1 = Int(tri.y) + 1, v2 = Int(tri.z) + 1
            let t0 = ti * 3 + 1, t1 = ti * 3 + 2, t2 = ti * 3 + 3
            if hasNormals {
                out += "f \(v0)/\(t0)/\(v0) \(v1)/\(t1)/\(v1) \(v2)/\(t2)/\(v2)\n"
            } else {
                out += "f \(v0)/\(t0) \(v1)/\(t1) \(v2)/\(t2)\n"
            }
        }
        return out
    }

    public static func write(mesh: MeshData, to objURL: URL, texturePNGData: Data? = nil) throws {
        let baseName = objURL.deletingPathExtension().lastPathComponent
        let dir = objURL.deletingLastPathComponent()
        var mtlName: String? = nil

        if let texData = texturePNGData {
            let texName = "\(baseName)_albedo.png"
            let mtl = "\(baseName).mtl"
            try texData.write(to: dir.appendingPathComponent(texName), options: .atomic)
            let mtlString = """
            newmtl QuadWrapMat
            Ka 0.1 0.1 0.1
            Kd 1.0 1.0 1.0
            Ks 0.05 0.05 0.05
            map_Kd \(texName)
            """
            try mtlString.write(to: dir.appendingPathComponent(mtl), atomically: true, encoding: .utf8)
            mtlName = mtl
        }

        let objString = exportString(mesh: mesh, mtlFilename: mtlName)
        try objString.write(to: objURL, atomically: true, encoding: .utf8)
    }
}

/// Binary glTF 2.0 (GLB) reader & writer with embedded PNG texture and exact approved `TEXCOORD_0`.
public enum GLBCodec {
    private static let glbMagic: UInt32 = 0x4654_6C67 // "glTF"
    private static let jsonChunkType: UInt32 = 0x4E4F_534A // "JSON"
    private static let binChunkType: UInt32 = 0x004E_4942 // "BIN\0"

    public static func load(from url: URL) throws -> MeshData {
        let data = try Data(contentsOf: url)
        return try parse(glbData: data, name: url.deletingPathExtension().lastPathComponent)
    }

    public static func parse(glbData: Data, name: String = "Model") throws -> MeshData {
        guard glbData.count >= 20 else {
            throw QuadWrapError.ioFailure("GLB file too small.")
        }
        let magic = glbData.readUInt32LE(at: 0)
        let version = glbData.readUInt32LE(at: 4)
        guard magic == glbMagic, version == 2 else {
            throw QuadWrapError.ioFailure("Invalid GLB header.")
        }

        var offset = 12
        var jsonChunk: Data?
        var binChunk: Data?

        while offset + 8 <= glbData.count {
            let chunkLen = Int(glbData.readUInt32LE(at: offset))
            let chunkType = glbData.readUInt32LE(at: offset + 4)
            offset += 8
            guard offset + chunkLen <= glbData.count else { break }
            let slice = glbData.subdata(in: offset..<(offset + chunkLen))
            if chunkType == jsonChunkType { jsonChunk = slice }
            else if chunkType == binChunkType { binChunk = slice }
            offset += chunkLen
        }

        guard let jData = jsonChunk,
              let bData = binChunk,
              let root = try JSONSerialization.jsonObject(with: jData) as? [String: Any],
              let meshes = root["meshes"] as? [[String: Any]],
              let prims = meshes.first?["primitives"] as? [[String: Any]],
              let prim = prims.first,
              let attrs = prim["attributes"] as? [String: Int],
              let accessors = root["accessors"] as? [[String: Any]],
              let bufferViews = root["bufferViews"] as? [[String: Any]]
        else {
            throw QuadWrapError.ioFailure("Unsupported or empty GLB scene.")
        }

        func readAccessorBytes(_ accIndex: Int) -> (data: Data, count: Int, componentType: Int, type: String, stride: Int)? {
            guard accIndex < accessors.count else { return nil }
            let acc = accessors[accIndex]
            guard let bvIdx = acc["bufferView"] as? Int, bvIdx < bufferViews.count,
                  let count = acc["count"] as? Int,
                  let compType = acc["componentType"] as? Int,
                  let typeStr = acc["type"] as? String else { return nil }
            let bv = bufferViews[bvIdx]
            let bvOffset = bv["byteOffset"] as? Int ?? 0
            let accOffset = acc["byteOffset"] as? Int ?? 0
            let start = bvOffset + accOffset
            let compCount: Int
            switch typeStr {
            case "VEC2": compCount = 2
            case "VEC3": compCount = 3
            case "VEC4": compCount = 4
            default: compCount = 1
            }
            let compBytes = (compType == 5126 || compType == 5125) ? 4 : (compType == 5123 ? 2 : 1)
            let defaultStride = compCount * compBytes
            let stride = bv["byteStride"] as? Int ?? defaultStride
            let totalLen = (count - 1) * stride + defaultStride
            guard start + totalLen <= bData.count else { return nil }
            return (bData.subdata(in: start..<(start + totalLen)), count, compType, typeStr, stride)
        }

        guard let posAccIdx = attrs["POSITION"],
              let posInfo = readAccessorBytes(posAccIdx) else {
            throw QuadWrapError.invalidMesh("GLB missing POSITION accessor.")
        }

        var positions: [SIMD3<Float>] = []
        positions.reserveCapacity(posInfo.count)
        for i in 0..<posInfo.count {
            let base = i * posInfo.stride
            positions.append(SIMD3<Float>(
                posInfo.data.readFloat32LE(at: base),
                posInfo.data.readFloat32LE(at: base + 4),
                posInfo.data.readFloat32LE(at: base + 8)
            ))
        }

        var rawUVs = Array(repeating: SIMD2<Float>.zero, count: positions.count)
        if let uvAccIdx = attrs["TEXCOORD_0"], let uvInfo = readAccessorBytes(uvAccIdx) {
            for i in 0..<min(uvInfo.count, positions.count) {
                let base = i * uvInfo.stride
                let u = uvInfo.data.readFloat32LE(at: base)
                let v = 1.0 - uvInfo.data.readFloat32LE(at: base + 4) // glTF V=0 top -> QuadWrap V=0 bottom
                rawUVs[i] = SIMD2<Float>(u, v)
            }
        }

        var triangles: [SIMD3<UInt32>] = []
        if let idxAccIdx = prim["indices"] as? Int, let idxInfo = readAccessorBytes(idxAccIdx) {
            var indices: [UInt32] = []
            indices.reserveCapacity(idxInfo.count)
            for i in 0..<idxInfo.count {
                let base = i * idxInfo.stride
                if idxInfo.componentType == 5125 {
                    indices.append(idxInfo.data.readUInt32LE(at: base))
                } else if idxInfo.componentType == 5123 {
                    indices.append(UInt32(idxInfo.data.readUInt16LE(at: base)))
                }
            }
            for i in stride(from: 0, to: indices.count - 2, by: 3) {
                triangles.append(SIMD3<UInt32>(indices[i], indices[i + 1], indices[i + 2]))
            }
        } else {
            for i in stride(from: 0, to: positions.count - 2, by: 3) {
                triangles.append(SIMD3<UInt32>(UInt32(i), UInt32(i + 1), UInt32(i + 2)))
            }
        }

        var cornerUVs: [SIMD2<Float>] = []
        cornerUVs.reserveCapacity(triangles.count * 3)
        for t in triangles {
            cornerUVs.append(rawUVs[Int(t.x)])
            cornerUVs.append(rawUVs[Int(t.y)])
            cornerUVs.append(rawUVs[Int(t.z)])
        }

        return MeshData(name: name, positions: positions, cornerUVs: cornerUVs, triangles: triangles)
    }

    /// Writes a self-contained binary GLB (glTF 2.0) preserving exact approved corner UVs and optional embedded PNG.
    public static func exportData(mesh: MeshData, texturePNGData: Data? = nil) throws -> Data {
        let cornerCount = mesh.triangleCount * 3
        guard cornerCount > 0 else {
            throw QuadWrapError.invalidMesh("Cannot export empty mesh to GLB.")
        }

        let bounds = mesh.boundingBox()
        var bin = Data()
        // Reserve capacity: cornerCount * (12 + 12 + 8 + 4) + texture
        bin.reserveCapacity(cornerCount * 36 + (texturePNGData?.count ?? 0) + 16)

        // 1. Positions (vec3 float32)
        let posOffset = bin.count
        for tri in mesh.triangles {
            for vIdx in [tri.x, tri.y, tri.z] {
                let p = mesh.positions[Int(vIdx)]
                bin.appendFloat32LE(p.x); bin.appendFloat32LE(p.y); bin.appendFloat32LE(p.z)
            }
        }
        let posLen = bin.count - posOffset

        // 2. Normals (vec3 float32)
        let normOffset = bin.count
        for tri in mesh.triangles {
            for vIdx in [tri.x, tri.y, tri.z] {
                let n = Int(vIdx) < mesh.normals.count ? mesh.normals[Int(vIdx)] : SIMD3<Float>(0, 1, 0)
                bin.appendFloat32LE(n.x); bin.appendFloat32LE(n.y); bin.appendFloat32LE(n.z)
            }
        }
        let normLen = bin.count - normOffset

        // 3. Approved UVs (vec2 float32, glTF top-left origin so flip V)
        let uvOffset = bin.count
        for uv in mesh.cornerUVs {
            bin.appendFloat32LE(uv.x)
            bin.appendFloat32LE(1.0 - uv.y)
        }
        let uvLen = bin.count - uvOffset

        // 4. Sequential uint32 indices
        let idxOffset = bin.count
        for i in 0..<UInt32(cornerCount) {
            bin.appendUInt32LE(i)
        }
        let idxLen = bin.count - idxOffset

        var bufferViews: [[String: Any]] = [
            ["buffer": 0, "byteOffset": posOffset, "byteLength": posLen, "target": 34962],
            ["buffer": 0, "byteOffset": normOffset, "byteLength": normLen, "target": 34962],
            ["buffer": 0, "byteOffset": uvOffset, "byteLength": uvLen, "target": 34962],
            ["buffer": 0, "byteOffset": idxOffset, "byteLength": idxLen, "target": 34963]
        ]

        var hasTexture = false
        var imgOffset = 0, imgLen = 0
        if let png = texturePNGData, !png.isEmpty {
            while bin.count % 4 != 0 { bin.append(0) }
            imgOffset = bin.count
            bin.append(png)
            imgLen = png.count
            bufferViews.append(["buffer": 0, "byteOffset": imgOffset, "byteLength": imgLen])
            hasTexture = true
        }
        while bin.count % 4 != 0 { bin.append(0) }

        let accessors: [[String: Any]] = [
            [
                "bufferView": 0, "componentType": 5126, "count": cornerCount, "type": "VEC3",
                "min": [bounds.min.x, bounds.min.y, bounds.min.z],
                "max": [bounds.max.x, bounds.max.y, bounds.max.z]
            ],
            ["bufferView": 1, "componentType": 5126, "count": cornerCount, "type": "VEC3"],
            ["bufferView": 2, "componentType": 5126, "count": cornerCount, "type": "VEC2"],
            ["bufferView": 3, "componentType": 5125, "count": cornerCount, "type": "SCALAR"]
        ]

        var gltf: [String: Any] = [
            "asset": ["version": "2.0", "generator": "QuadWrap iPadOS"],
            "scene": 0,
            "scenes": [["nodes": [0]]],
            "nodes": [["mesh": 0, "name": mesh.name]],
            "meshes": [[
                "name": mesh.name,
                "primitives": [[
                    "attributes": ["POSITION": 0, "NORMAL": 1, "TEXCOORD_0": 2],
                    "indices": 3,
                    "material": 0
                ]]
            ]],
            "buffers": [["byteLength": bin.count]],
            "bufferViews": bufferViews,
            "accessors": accessors
        ]

        if hasTexture {
            gltf["images"] = [["bufferView": 4, "mimeType": "image/png"]]
            gltf["samplers"] = [["magFilter": 9729, "minFilter": 9987, "wrapS": 33071, "wrapT": 33071]]
            gltf["textures"] = [["sampler": 0, "source": 0]]
            gltf["materials"] = [[
                "name": "QuadWrapMaterial",
                "pbrMetallicRoughness": [
                    "baseColorTexture": ["index": 0],
                    "metallicFactor": 0.0,
                    "roughnessFactor": 0.65
                ]
            ]]
        } else {
            gltf["materials"] = [[
                "name": "QuadWrapMaterial",
                "pbrMetallicRoughness": [
                    "baseColorFactor": [0.85, 0.85, 0.85, 1.0],
                    "metallicFactor": 0.0,
                    "roughnessFactor": 0.65
                ]
            ]]
        }

        var jsonData = try JSONSerialization.data(withJSONObject: gltf, options: [])
        while jsonData.count % 4 != 0 { jsonData.append(0x20) } // GLB JSON pad with ASCII spaces

        let totalLen = UInt32(12 + 8 + jsonData.count + 8 + bin.count)
        var out = Data()
        out.reserveCapacity(Int(totalLen))
        out.appendUInt32LE(glbMagic)
        out.appendUInt32LE(2)
        out.appendUInt32LE(totalLen)
        out.appendUInt32LE(UInt32(jsonData.count))
        out.appendUInt32LE(jsonChunkType)
        out.append(jsonData)
        out.appendUInt32LE(UInt32(bin.count))
        out.appendUInt32LE(binChunkType)
        out.append(bin)
        return out
    }
}

private extension Data {
    func readUInt16LE(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }
    func readUInt32LE(at offset: Int) -> UInt32 {
        UInt32(self[offset]) |
        (UInt32(self[offset + 1]) << 8) |
        (UInt32(self[offset + 2]) << 16) |
        (UInt32(self[offset + 3]) << 24)
    }
    func readFloat32LE(at offset: Int) -> Float {
        Float(bitPattern: readUInt32LE(at: offset))
    }
    mutating func appendUInt32LE(_ v: UInt32) {
        var le = v.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
    mutating func appendFloat32LE(_ v: Float) {
        appendUInt32LE(v.bitPattern)
    }
}
