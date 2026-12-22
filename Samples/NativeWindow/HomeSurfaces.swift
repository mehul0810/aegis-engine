import AegisCore
import CryptoKit
import Foundation

// Private, fixed-size Courtyard House resources. Only the offline cook
// reads external formats. The renderer still receives validated SceneMesh data.
enum HomeSurface: String, CaseIterable {
    case stucco, hardwood, stone, planks, masonry, upholstery
    case moss, meadow, aggregate, park

    private var digest: String {
        switch self {
        case .stucco: "95562e1052a6e43c3a8c4c6bc0daf0ff7e7ab61cd65ca0bbca39c322402c350b"
        case .hardwood: "dce9506e6dc266aac4f0a77bcf20bd8e331a30bab0d1ca9d81f46e9cd0438392"
        case .stone: "1042df5052351f11bf445337bef916f3ea48d73c1e96921a71df0d2b07b16fa2"
        case .planks: "0bcba2eab532f0bb205a1383e37d9ce6752df8ba2632432b178f5462426a54dc"
        case .masonry: "64bd5ea63e5cd5e443810602a6e545eb0337d965d09f878c5909be69e9f53ed1"
        case .upholstery: "81d236e0bf92669dee89050e6af0817e2e72e63d52042f15e72e32f4f0562211"
        case .moss: "3072073607d09dba5f9256718a28967b62b46468ddeb85d0e1626587ab277a4c"
        case .meadow: "b509813a820e2c50851a8810e6563af59712ca651386b0687e91e11fa623e9a0"
        case .aggregate: "9454bf3cde5838e09bb285e125ffa9bb1dab91e7cf2651829620d0c4d0134284"
        case .park: "411a4ac74e751ed8574fe30716bb65ffce5837ac68904a2835fb0de3ae917dc2"
        }
    }

    private var size: Int {
        switch self {
        case .stucco, .hardwood, .stone, .planks, .masonry, .upholstery, .moss: 256*256*7
        case .meadow: 128*128*7
        case .aggregate: 512*512*7
        case .park: 1024*512*3
        }
    }

    func accepts(_ data: Data) -> Bool {
        data.count == size && SHA256.hash(data: data).map { String(format:"%02x",$0) }.joined() == digest
    }

    func load() throws -> Data {
        guard let url = try demoResources.require().url(forResource: rawValue, withExtension:"surface", subdirectory:"HouseFixtures")
        else { throw HomeCheckError.failed("missing " + rawValue) }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount:size+1), accepts(data)
        else { throw HomeCheckError.failed("invalid " + rawValue) }
        return data
    }

    func material(_ handle: SceneMesh.MaterialHandle, contact: SceneMesh.BaseColor? = nil,
                  tint: HomePoint = [1,1,1], sheltered: Bool = false) throws -> SceneMesh.Material? {
        let bytes = [UInt8](try load())
        if self == .park {
            var rgba = [UInt8]()
            rgba.reserveCapacity(1024*512*4)
            for i in stride(from:0,to:bytes.count,by:3) {
                rgba += [bytes[i],bytes[i+1],bytes[i+2],255]
            }
            guard let sky = SceneMesh.BaseColor(width:1024,height:512,rgba:rgba) else { return nil }
            return SceneMesh.Material(handle:handle,linearColor:[0.76,0.83,0.94],baseColor:sky)
        }
        let lawn = self == .meadow
        guard !lawn || (contact?.width == 256 && contact?.height == 256) else { return nil }
        let tile = lawn ? 128 : self == .aggregate ? 512 : 256
        let width = lawn ? 1024 : tile, height = lawn ? 426 : self == .masonry ? tile*4 : tile
        let pixels = tile*tile
        var color = [UInt8](), normal = [UInt8](), factors = [UInt8]()
        color.reserveCapacity(width*height*4)
        normal.reserveCapacity(width*height*4)
        factors.reserveCapacity(width*height*4)
        for y in 0..<height {
            for x in 0..<width {
                // Twelve by five two-metre repeats across the 24 x 10 m lawn.
                let i = lawn ? ((y*5*tile/height)%tile)*tile + (x*12*tile/width)%tile : (y%tile)*tile+x
                let rgb = 3*i, n = 3*pixels+rgb
                let shade = Int(contact?.rgba[4*((y*256/height)*256+x*256/width)] ?? 255)
                for k in 0..<3 {
                    let albedo = self == .upholstery ? bytes[rgb+1] : bytes[rgb+k]
                    // A lighter satin stain on the sheltered timber keeps
                    // the grain visible under the porch and at the rear door.
                    let stained = self == .hardwood ? min(255,Int(albedo)*5/4) : Int(albedo)
                    color.append(UInt8(stained*shade/255))
                }
                color.append(255)
                normal += [bytes[n],bytes[n+1],bytes[n+2],255]
                let rough = bytes[6*pixels+i]
                let finish = self == .hardwood ? UInt8(105+Int(rough)*150/255) : rough
                factors += [255,finish,0,sheltered ? 0 : 255]
            }
        }
        guard let base = SceneMesh.BaseColor(width:width,height:height,rgba:color),
              let normals = SceneMesh.LinearTexture(width:width,height:height,rgba:normal),
              let roughness = SceneMesh.LinearTexture(width:width,height:height,rgba:factors)
        else { return nil }
        return SceneMesh.Material(handle:handle,linearColor:lawn ? [0.55,1,0.52] : tint,
            baseColor:base,metallicRoughness:.init(metallic:0,roughness:1),
            metallicRoughnessMap:roughness,normalMap:normals,normalScale:lawn ? 0.48 : 0.72,emissiveFactor:.zero,
            clearcoatFactor:self == .hardwood ? 0.08 : 0,clearcoatRoughnessFactor:0.62)
    }
}
