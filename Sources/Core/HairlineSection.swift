import simd

extension HairlineGuide {
    /// One cut through the neutral skin and the solid hair cap. The
    /// approximate root points into the hair. Outward looks out of the head.
    public struct Section: Sendable {
        fileprivate let center, inward, outward, lateral: SIMD3<Double>

        public init?(near root: Root, outward normal: SIMD3<Float>) {
            guard (0.98...1.02).contains(simd_length_squared(normal)),
                  abs(simd_dot(simd_normalize(normal),simd_normalize(root.inward))) < 0.01 else { return nil }
            center = SIMD3(root.position)
            inward = simd_normalize(SIMD3(root.inward))
            lateral = simd_normalize(simd_cross(inward,SIMD3(normal)))
            outward = simd_cross(lateral,inward)
        }
    }

    /// At setup only, find the visible crossings on one continuous stretch.
    /// Pass the solid cap without outer ribbons. Store the result or join it
    /// to authored roots. A missing or ambiguous cut rejects the whole fit.
    public static func crossingRoots(at sections: [Section], skin: [SceneMesh], cap: [SceneMesh],
                                     radiusMetres: Float, maximumTriangleTests: Int) -> [Root]? {
        guard (2...96).contains(sections.count), (1...16).contains(skin.count),
              (1...16).contains(cap.count), (0.001...0.05).contains(radiusMetres) else { return nil }
        let triangles = skin.reduce(0) { $0 + $1.indices.count/3 } + cap.reduce(0) { $0 + $1.indices.count/3 }
        guard triangles * sections.count <= min(maximumTriangleTests,4_000_000) else { return nil }
        let radius = Double(radiusMetres)
        var roots = [Root]()
        for section in sections {
            guard let face = section.traces(skin,radius),
                  let hair = section.traces(cap,radius),
                  let cut = section.crossing(face,hair,radius),
                  let root = Root(position: SIMD3(section.center + section.inward*cut.x + section.outward*cut.y),
                                  inward: SIMD3(section.inward)) else { return nil }
            roots.append(root)
        }
        return Self(roots: roots) == nil ? nil : roots
    }
}

private extension HairlineGuide.Section {
    typealias Point = SIMD2<Double>
    typealias Position = SIMD3<Double>

    /// X increases into the groom, Y toward the observer. Each cut of
    /// a triangle is linear between its ends in this section.
    struct Trace {
        let a, b: Point
        var point: Bool { a.x == b.x }
        func depth(_ x: Double) -> Double {
            point ? a.y : a.y + (b.y-a.y)*((x-a.x)/(b.x-a.x))
        }
    }

    func traces(_ surfaces: [SceneMesh], _ radius: Double) -> [Trace]? {
        var list = [Trace]()
        for mesh in surfaces {
            func local(_ i: Int) -> Position {
                let p = Position(mesh.vertices[Int(mesh.indices[i])].position)-center
                let side = simd_dot(p,lateral)
                return [simd_dot(p,inward),simd_dot(p,outward),abs(side) < 1e-10 ? 0 : side]
            }
            for k in stride(from: 0, to: mesh.indices.count, by: 3) {
                let a = local(k), b = local(k+1), c = local(k+2)
                guard min(a.z,b.z,c.z) <= 0, max(a.z,b.z,c.z) >= 0,
                      min(a.x,b.x,c.x) <= radius, max(a.x,b.x,c.x) >= -radius else { continue }
                guard a.z != 0 || b.z != 0 || c.z != 0 else { return nil }
                // An edge on the plane belongs to both neighbours. Shared
                // edges can repeat a hit but cannot create a second root.
                var cuts = [Point]()
                func edge(_ p: Position, _ q: Position) {
                    if p.z == 0 { cuts.append([p.x,p.y]) }
                    if p.z*q.z < 0 {
                        let hit = p + (q-p)*(p.z/(p.z-q.z))
                        cuts.append([hit.x,hit.y])
                    }
                }
                edge(a,b)
                edge(b,c)
                edge(c,a)
                // A triangle touching the plane at one vertex can hide
                // a root even though it cannot supply a crossing itself.
                if cuts.count == 1 {
                    if abs(cuts[0].x) <= radius {
                        guard list.count < 128 else { return nil }
                        list.append(Trace(a: cuts[0], b: cuts[0]))
                    }
                    continue
                }
                guard cuts.count == 2 else { return nil }
                let l = cuts[0].x < cuts[1].x ? 0 : 1
                let t = Trace(a: cuts[l], b: cuts[1-l])
                guard t.a.x <= radius, t.b.x >= -radius else { continue }
                guard t.b.x-t.a.x > 1e-10, list.count < 128 else { return nil }
                list.append(t)
            }
        }
        return list.isEmpty ? nil : list
    }

    func crossing(_ face: [Trace], _ hair: [Trace], _ radius: Double) -> Point? {
        func front(_ segments: [Trace], _ x: Double) -> Double? {
            var nearest = -Double.infinity
            for item in segments where item.a.x <= x && x <= item.b.x {
                nearest = max(nearest,item.depth(x))
            }
            return nearest.isFinite ? nearest : nil
        }

        var result: Point?
        var outsideDepth = [Double]()
        var candidates = 0
        let epsilon = 1e-9
        for a in face where !a.point {
            for b in hair where !b.point {
                let start = max(a.a.x,b.a.x,-radius), end = min(a.b.x,b.b.x,radius)
                guard start <= end else { continue }
                let first = b.depth(start)-a.depth(start)
                let last = b.depth(end)-a.depth(end)
                let x: Double
                if abs(first) <= epsilon {
                    guard end-start <= epsilon || abs(last) > epsilon else { return nil }
                    x = start
                } else if abs(last) <= epsilon {
                    x = end
                } else if first*last < 0 {
                    x = start+(end-start)*(first/(first-last))
                } else { continue }

                // A crossing buried behind a second layer is not visible.
                let y = a.depth(x)
                candidates += 1
                guard candidates <= 32 else { return nil }
                guard let s = front(face,x), let h = front(hair,x),
                      abs(s-y) <= epsilon, abs(h-y) <= epsilon else { continue }
                if abs(y) > radius {
                    // Out of range for a root but still capable of
                    // changing the order of the two support samples.
                    outsideDepth.append(x)
                } else if let prior = result {
                    guard simd_distance(prior,[x,y]) <= epsilon else { return nil }
                } else {
                    result = [x,y]
                }
            }
        }

        // Reject grazing contact and reversed growth. Require a quarter
        // millimetre of support on both sides of the visible crossing.
        let support = 0.00025
        guard let p = result, abs(p.x)+support <= radius,
              outsideDepth.allSatisfy({ abs($0-p.x) > support }) else { return nil }
        // The upper envelope is continuous between trace endpoints.
        // Reject gaps, jumps and point occluders at each change of support.
        // At the two ends only the limit from inside the interval counts.
        let lo = p.x-support, hi = p.x+support
        func continuous(_ sheet: [Trace], at x: Double) -> Bool {
            var left = -Double.infinity, right = -Double.infinity
            var front = -Double.infinity
            for t in sheet where t.a.x <= x+epsilon && t.b.x >= x-epsilon {
                let y = t.depth(min(t.b.x,max(t.a.x,x)))
                front = max(front,y)
                if t.a.x < x-epsilon { left = max(left,y) }
                if t.b.x > x+epsilon { right = max(right,y) }
            }
            return front.isFinite && (x == lo || abs(left-front) <= epsilon)
                && (x == hi || abs(right-front) <= epsilon)
        }
        for sheet in [face,hair] {
            guard continuous(sheet,at: lo), continuous(sheet,at: hi) else { return nil }
            for line in sheet {
                for x in [line.a.x,line.b.x] where x > lo && x < hi {
                    guard continuous(sheet,at: x) else { return nil }
                }
            }
        }
        for step in [-support,support] {
            let x = p.x+step
            guard let s = front(face,x), let h = front(hair,x),
                  (step < 0 ? s-h : h-s) > epsilon else { return nil }
        }
        return p
    }
}
