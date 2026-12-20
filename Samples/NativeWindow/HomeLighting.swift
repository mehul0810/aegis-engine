import AegisCore
import simd

extension HomeScene {
    /// Sunlit portions of the +Z faces in HomeGarden and HomeFront. Leave the
    /// central walnut screen, door canopy and recessed windows out of the estimate.
    static let houseBouncePanels: [SceneBouncePanel] = {
        var panels = [SceneBouncePanel]()
        for side: Double in [-1, 1] {
            // Exposed plaster above the planting along the rear boundary.
            panels.append(SceneBouncePanel(center: WorldPosition(meters: [side*5.0,1.55,-14.91])!,
                halfSizeMeters: [2.7,0.45], albedo: [0.79,0.74,0.64], directionalExposure: 1)!)
        }
        // The projecting brick pier receives sunlight above the entry canopy.
        panels.append(SceneBouncePanel(center: WorldPosition(meters: [2.61,5.1,5.655])!,
            halfSizeMeters: [0.85,1.94], albedo: [0.47,0.148,0.064], directionalExposure: 1)!)
        // Sunlit face of the upper plaster fascia, above the shaded balcony.
        panels.append(SceneBouncePanel(center: WorldPosition(meters: [-2.31,6.66,6.76])!,
            halfSizeMeters: [5.73,0.15], albedo: [0.79,0.74,0.64], directionalExposure: 1)!)
        return panels
    }()

    // The bounded trace uses the original twelve sources, including one
    // aggregate emitter over the island. Raster resolves the individual lamps.
    static func interiorLights(night: Bool, detailed: Bool) -> [SceneLocalLight] {
        var result = [SceneLocalLight]()
        func add(_ p: SIMD3<Double>, _ power: Float, range: Float = 6, panel: SceneLightPanel? = nil) {
            let id = ID(rawValue:UInt64(600+result.count))!
            result.append(SceneLocalLight(identifier:id,position:WorldPosition(meters:p)!,
                linearColor:[1,0.63,0.34],intensity:power,rangeMeters:range,reflectionPanel:panel)!)
        }
        let pendant = SceneLightPanel(plane:.xz,halfSizeMeters:[0.126,0.126])
        let main: Float = night ? 8 : 11
        if detailed { add([-4.44,2.19,-1.8],3.7,range:3,panel:pendant) }
        else { add([-4.4,2.15,-1.8],main) }
        add([2.8,2.6,-1.4],main)
        add([0,2.55,3],main)
        add([0,5.9,0],night ? 8 : 6.5)
        add([0,2.75,-5.6],night ? 8 : 6.5)
        let accent: Float = night ? 8 : 1.4
        for x: Double in [-1.35,1.35] {
            add([x,1.52,5.29],accent,panel:.init(plane:.xy,halfSizeMeters:[0.039,0.295]))
        }
        add([-4.2,5.8,4.1],accent)
        add([5.8,5.9,4.3],accent)
        add([-5.3,2.2,4],accent)
        for x: Double in [1.48,-1.48] {
            add([x,0.59,7.8],night ? 3 : 1.4,panel:.init(plane:.xy,halfSizeMeters:[0.065,0.05]))
        }
        if detailed {
            for x: Double in [-5.4,-3.48] { add([x,2.19,-1.8],3.7,range:3,panel:pendant) }
            for side: Double in [-1,1] {
                add([-4.6+side*0.885,4.33,0.514],1.12,range:1.85)
                add([-4.8+side*0.685,0.93,4.534],1.12,range:1.85)
            }
        }
        return result
    }
}

extension HomeScene {
    // One diffuse return from selected horizontal surfaces. The house view
    // uses a zero world origin. Never feed secondary emitters back into this sum.
    static func floorBounce(view: SceneRenderView, sun: SceneRenderDirectionalLight,
                            zenith: HomePoint, lamps: [SceneLocalLight], blockers: [SceneSunBlocker]) -> [SceneLocalLight]? {
        guard let selected = SceneLocalLightSet(lamps)?.selected(in:view, maximumLights:18) else { return nil }
        let patches: [(center: HomePoint, reflectance: HomePoint, area: Float, outdoor: Bool)] = [
            ([-2.3,0.05,-7.69],[0.67,0.56,0.43],3.2,true),
            ([2.3,0.05,-7.69],[0.67,0.56,0.43],3.2,true),
            ([0,0.05,7.24],[0.52,0.45,0.36],3,true),
            ([3.1,0.49,-1.94],[0.58,0.45,0.32],1.35,false),
            ([-4.44,1.02,-1.8],[0.58,0.45,0.32],3,false),
            ([-4.6,4.16,0.17],[0.52,0.39,0.28],1.75,false),
            ([-4.8,0.76,4.19],[0.52,0.39,0.28],1.4,false),
            ([0,0.05,3.4],[0.54,0.42,0.32],2.2,false)
        ]
        let cone = SceneSpotCone(direction:[0,1,0],innerCosine:0.88,outerCosine:0)!
        var returns = [SceneLocalLight]()
        for (i, patch) in patches.enumerated() {
            let p = patch.center
            var incoming = HomePoint.zero
            if patch.outdoor {
                incoming = zenith * Float.pi
                if !occluded(from:p,to:p+sun.directionTowardLight*40,by:blockers) {
                    incoming += sun.linearColor * (sun.intensity * max(0,sun.directionTowardLight.y))
                }
            }
            for lamp in selected {
                let delta = lamp.localPosition-p
                guard delta.y > 0, let light = lamp.radiance(at:p), light != .zero,
                      !occluded(from:p,to:lamp.localPosition,by:blockers) else { continue }
                incoming += light * (delta.y/simd_length(delta))
            }
            let output = incoming * patch.reflectance * (patch.area / Float.pi)
            let peak = simd_reduce_max(output)
            if peak <= 0 { continue }
            guard let light = SceneLocalLight(identifier:ID(rawValue:UInt64(640+i))!,
                position:WorldPosition(meters:SIMD3<Double>(p))!,linearColor:output/peak,
                intensity:peak,rangeMeters:patch.outdoor ? 4.6 : 3.35,spotCone:cone) else { return nil }
            returns.append(light)
        }
        return returns
    }

    static func occluded(from origin: HomePoint, to target: HomePoint, by boxes: [SceneSunBlocker]) -> Bool {
        let ray = target-origin
        return boxes.contains { box in
            let low = HomePoint(box.minimum.meters)-origin, high = HomePoint(box.maximum.meters)-origin
            var near: Float = 0, far: Float = 1
            for axis in 0..<3 {
                if abs(ray[axis]) < 1e-7 {
                    if low[axis] > 0 || high[axis] < 0 { return false }
                } else {
                    let u = low[axis]/ray[axis], v = high[axis]/ray[axis]
                    near = max(near,min(u,v))
                    far = min(far,max(u,v))
                    if far <= near { return false }
                }
            }
            return far > near
        }
    }
}
