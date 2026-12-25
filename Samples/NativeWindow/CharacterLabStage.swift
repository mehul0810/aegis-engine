import AegisCore
import simd

extension CharacterLabAsset {
    /// Visible contact geometry is built from the same destinations as the IK.
    func furniture(_ scenario: CharacterLabScenario?) throws -> SceneMesh? {
        guard scenario == .interaction || scenario == .movement else { return nil }
        var vertices = [SceneMesh.Vertex]()
        var indices = [UInt16]()
        func quad(_ a: V, _ b: V, _ c: V, _ d: V) {
            let area = simd_cross(b - a, c - a)
            // Use division so an axis-aligned unit normal stays within [-1, 1].
            let n = area / simd_length(area)
            let i = UInt16(vertices.count)
            for p in [a,b,c,d] { vertices.append(.init(position: p / 100, normal: n)) }
            indices += [i,i+1,i+2,i,i+2,i+3]
        }
        if scenario == .movement {
            for (i, step) in motorStepsCM.enumerated() {
                let z = step.front, y = step.top
                let end = i+1 < motorStepsCM.count ? motorStepsCM[i+1].front : 340
                quad([-80,y,z], [-80,y,end], [80,y,end], [80,y,z])
                let base: Float = i == 0 ? 0 : motorStepsCM[i-1].top
                quad([-80,base,z], [-80,y,z], [80,y,z], [80,base,z])
                quad([80,0,z], [80,y,z], [80,y,end], [80,0,end])
                quad([-80,0,z], [-80,0,end], [-80,y,end], [-80,y,z])
                if i+1 == motorStepsCM.count {
                    quad([80,0,end], [80,y,end], [-80,y,end], [-80,0,end])
                }
            }
        } else {
            let p = motorHandleCM
            func edge(_ i: Int) -> V {
                let angle = Float(i) * .pi / 16
                return [cos(angle), 0, sin(angle)]
            }
            for i in 0..<32 {
                let a = edge(i), b = edge(i+1)
                let floor = V(p.x,0,p.z), top = p + V(0,18,0)
                quad(floor + a*1.5, top + a*1.5, top + b*1.5, floor + b*1.5)
                let j = UInt16(vertices.count)
                for point in [top,top+b*1.5,top+a*1.5] {
                    vertices.append(.init(position: point/100, normal: [0,1,0]))
                }
                indices += [j,j+1,j+2]
            }
        }
        let rail = scenario == .interaction
        guard let surface = SceneMesh.MetallicRoughness(metallic: rail ? 0.68 : 0, roughness: rail ? 0.32 : 0.8),
              let mesh = SceneMesh(vertices: vertices, indices: indices,
                linearColor: rail ? V(0.73,0.42,0.16) : V(0.27,0.31,0.35), metallicRoughness: surface)
        else { throw Failure.invalidCapture }
        return mesh
    }
}

/// Camera and world placement shared by each participant in a group shot.
struct CharacterLabShot {
    typealias V = SIMD3<Float>
    var placement = V.zero
    var heading: Float = 0
    var target: V?
    var eyeOffset = V.zero
    var stage = true
    var ensemble = false
    var population = false
    var sweepScale: Float = 1
    var light = CharacterLabLight.studio
    var wetness: Float = 0
}
