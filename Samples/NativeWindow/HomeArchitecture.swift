// Original sample architecture in metres. The walkable surfaces are at 0, 3.4 and 6.8.
// Partitions stop short of the front wall to preserve the stair approach at z = 4.15.
extension HomeBuilder {
    mutating func house() {
        box(.paving, [0, -0.12, 0], [16.2, 0.24, 10.2])
        for floor: Float in [3.4, 6.8] {
            // Leave x 6...7.6, z -3...3 open for the separate flight.
            box(.oak, [-1, floor - 0.1, 0], [14, 0.2, 10], shade: true, localShade: true)
            box(.oak, [7.8, floor - 0.1, 0], [0.4, 0.2, 10])
            for end: Float in [-4, 4] {
                box(.oak, [6.8, floor - 0.1, end], [1.6, 0.2, 2])
            }
            box(.charcoal, [5.97, floor + 0.48, 0], [0.05, 0.96, 6], solid: true)
            box(.walnut, [5.97, floor + 0.99, 0], [0.1, 0.06, 6])
            box(.plaster, [0, floor - 0.11, 5.32], [16.5, 0.23, 0.85])
            box(.plaster, [0, floor - 0.11, -5.32], [16.5, 0.23, 0.85])
            for side: Float in [-1, 1] {
                // Recessed ribbon windows with a solid sill and a deep lintel.
                let x = side * 7.95
                let base = floor - 3.4
                box(.plaster, [x, base + 0.53, 0], [0.2, 1.06, 10], solid: true)
                box(.plaster, [x, base + 2.95, 0], [0.2, 0.5, 10])
                box(.walnut, [x, base + 1.08, 0], [0.34, 0.04, 10])
                for z: Float in [-4, 0, 4] {
                    box(.plaster, [x, base + 1.88, z], [0.2, 1.64, 2])
                }
                for z: Float in [-2, 2] {
                    box(.charcoal, [x, base + 1.88, z], [0.14, 1.64, 0.04])
                }
                let opening: Float = floor == 3.4 ? 2.8 : 1.5
                let span = 8 - opening
                let mid = side * (opening + span / 2)
                box(.plaster, [mid, base + 0.52, -5], [span, 1.04, 0.18], solid: true)
                box(.walnut, [mid, base + 1.05, -5], [span, 0.04, 0.28])
                for edge in [opening + 0.19, 7.5] {
                    box(.limestone, [side * edge, base + 1.93, -5], [edge > 7 ? 1 : 0.38, 1.74, 0.2])
                }
                box(.charcoal, [mid, base + 1.93, -5], [0.055, 1.74, 0.14])
            }
            box(.plaster, [0, floor - 0.4, -5], [16, 0.4, 0.18])
        }
        frontage()

        // Ground guest suite, doorway at (-1.5, 3). Powder room opposite at (1.5, 2.2).
        box(.plaster, [-4.75, 1.6, 1], [6.5, 3.2, 0.14], solid: true)
        box(.plaster, [-1.5, 1.6, 1.65], [0.14, 3.2, 1.3], solid: true)
        box(.plaster, [-1.5, 1.6, 4.35], [0.14, 3.2, 1.3], solid: true)
        box(.plaster, [-1.5, 2.81, 3], [0.14, 0.78, 1.4])
        bed(x: -4.8, floor: 0, head: 4.8, width: 1.65, accent: .rust)
        for z: Float in [1.3, 3.1] {
            box(.plaster, [1.5, 1.6, z], [0.14, 3.2, 0.7], solid: true)
        }
        box(.plaster, [2.85, 1.6, 1], [2.7, 3.2, 0.14], solid: true)
        washroom(x: 2.85, floor: 0, side: 1)
        kitchenAndLounge()

        for side: Float in [-1, 1] {
            // Upstairs bedrooms enter from x = ±1.5 at z = -2.
            for z: Float in [-3.85, 0.95] {
                box(.plaster, [side * 1.5, 5, z], [0.14, 3.2, z < 0 ? 2.3 : 4.5], solid: true)
            }
            box(.plaster, [side * 1.5, 6.21, -2], [0.14, 0.78, 1.4])
            // En suite entries at x = ±2.6, z = 1.
            for x: Float in [1.74, 3.7] {
                box(.plaster, [side * x, 5, 1], [x < 2 ? 0.48 : 1, 3.2, 0.14], solid: true)
            }
            washroom(x: side * 2.85, floor: 3.4, side: side)
        }
        box(.plaster, [4.7, 5, -0.75], [0.14, 3.2, 8.5], solid: true)
        box(.plaster, [4.45, 5, 3.45], [0.5, 3.2, 0.14], solid: true)
        box(.plaster, [-6, 5, 3.45], [3.6, 3.2, 0.14], solid: true)
        bed(x: -4.6, floor: 3.4, head: 0.78, width: 2.05, accent: .teal)
        bed(x: 3.47, floor: 3.4, head: -2.8, width: 1.05, accent: .sage)
        for i in 0..<4 {
            box(.oak, [-5.2 - Float(i) * 0.64, 4.62, 2.95], [0.625, 2.44, 0.68], solid: true)
        }
        terraceAndBalcony()
    }

    private mutating func washroom(x: Float, floor: Float, side: Float) {
        box(.plaster, [x, floor + 1.6, 3.45], [2.7, 3.2, 0.14], solid: true)
        box(.tile, [x + side * 1.35, floor + 1.6, 2.22], [0.14, 3.2, 2.45], solid: true)
        box(.honedStone, [x, floor + 0.007, 2.22], [2.6, 0.014, 2.34])
        box(.walnut, [x + side * 0.95, floor + 0.5, 1.88], [0.6, 0.68, 1.35], solid: true)
        box(.honedStone, [x + side * 0.95, floor + 0.89, 1.88], [0.65, 0.1, 1.4])
        box(.chrome, [x + side * 1.20, floor + 1.106, 1.88], [0.036, 0.332, 0.036])
        box(.steel, [x + side * 1.26, floor + 1.65, 1.88], [0.025, 1, 1.18])
        box(.light, [x + side * 1.24, floor + 2.2, 1.88], [0.04, 0.04, 1.18])
        box(.ceramic, [x - side * 0.64, floor + 0.23, 3], [0.46, 0.46, 0.65], solid: true)
        box(.ceramic, [x - side * 0.64, floor + 0.62, 3.24], [0.46, 0.42, 0.2])
    }

    private mutating func bed(x: Float, floor: Float, head: Float, width: Float, accent: HomeFinish) {
        // Recess the plinth behind the timber rail and take it down to the
        // floor. The suite rug covers its lower 18 mm.
        box(.charcoal, [x, floor + 0.018, head - 1], [width - 0.08, 0.036, 1.97])
        box(.walnut, [x, floor + 0.21, head - 1], [width + 0.1, 0.36, 2.1], solid: true)
        box(.linen, [x, floor + 0.48, head - 1], [width, 0.23, 2])
        box(.oak, [x, floor + 0.62, head], [width + 0.12, 1.2, 0.1])
        let count = width > 1.2 ? 2 : 1
        let span = (width-0.16)/Float(count)
        for i in 0..<count {
            let dx = span * (Float(i) - Float(count-1)/2)
            pillow(.weave,[x+dx,floor+0.717,head-0.391],[span-0.02,0.29,0.546],
                   upright:false,lean:i == 0 ? -0.37 : -0.29,roll:i == 0 ? 0.035 : -0.023)
        }
        if width > 1.2 {
            // Mount the lamps on the headboard, clear of both aisle paths.
            for side: Float in [-1,1] {
                let edge = x + side*(width/2-0.14)
                box(.brass,[edge,floor+1.08,head-0.15],[0.047,0.047,0.21])
                box(.charcoal,[edge,floor+1.05,head-0.266],[0.122,0.11,0.122])
                box(.light,[edge,floor+0.987,head-0.266],[0.095,0.018,0.095])
            }
        }
        coverlet(accent, center:[x,floor,head], width:width)
    }

    private mutating func kitchenAndLounge() {
        // Continuous countertop and a run of recessed, individually handled oak fronts.
        box(.charcoal, [-5.47, 0.42, -4.48], [4.56, 0.84, 0.74], solid: true)
        box(.honedStone, [-5.47, 0.88, -4.47], [4.64, 0.08, 0.84])
        for i in 0..<7 {
            let x = -7.42 + 0.65 * Float(i)
            box(.oak, [x, 0.47, -4.08], [0.636, 0.728, 0.06])
            if i < 6 { box(.brass, [x, 0.75, -4.03], [0.25, 0.018, 0.04]) }
        }
        box(.steel, [-5.6, 0.927, -4.45], [0.81, 0.014, 0.48])
        box(.steel, [-5.6, 1.09, -4.78], [0.045, 0.36, 0.045])
        box(.steel, [-5.6, 1.27, -4.63], [0.045, 0.045, 0.34])
        box(.charcoal, [-7.35, 1.25, -0.03], [0.86, 2.5, 1.5], solid: true)
        for z: Float in [-0.4, 0.34] {
            box(.steel, [-6.89, 1.25, z], [0.06, 2.45, 0.73])
        }
        box(.walnut, [-4.44, 0.44, -1.91], [3.2, 0.88, 0.86], solid: true, shade: true)
        box(.honedStone, [-4.44, 0.93, -1.8], [3.32, 0.1, 1.18])
        for i in 0..<25 {
            box(.oak, [-5.97 + Float(i) * 0.127, 0.46, -1.457], [0.058, 0.82, 0.045])
        }
        for x: Float in [-5.4, -4.44, -3.48] {
            box(.charcoal, [x, 0.33, -0.96], [0.07, 0.66, 0.07], solid: true)
            turned(.steel,[x,0,-0.96],[(0.2,0),(0.17,0.043)],sides:12)
            turned(.rust,[x,0.63,-0.96],[(0.176,0),(0.215,0.056),(0.183,0.101)],sides:12)
        }
        // Low modular sofa looking out over the pool, with a woven border rug.
        box(.rust, [3.15, 0.009, -1.54], [4.54, 0.018, 3.52])
        box(.rug, [3.15, 0.02, -1.54], [4.35, 0.008, 3.33])
        box(.walnut, [3.1, 0.19, -0.17], [3.62, 0.32, 1.06], solid: true, shade: true)
        box(.linen, [3.1, 0.6, 0.26], [3.64, 0.68, 0.25])
        for x: Float in [2, 3.1, 4.2] {
            pillow(.weave, [x, 0.422, -0.28], [1.098, 0.221, 0.86], upright:false)
            pillow(.weave, [x, 0.759, 0.017], [1.099, 0.554, 0.313], upright:true,
                   lean:x > 4 ? 0.177 : 0.216, roll:x < 3 ? -0.018 : 0.011)
        }
        for x: Float in [1.4, 4.8] {
            box(.linen, [x, 0.511, -0.16], [0.17, 0.37, 0.96])
            pillow(x < 2 ? .teal : .rust, [x < 2 ? 1.79 : 4.401, 0.721, -0.242], [0.481, 0.485, 0.245],
                   upright:true, lean:x < 2 ? 0.32 : 0.24, roll:x < 2 ? -0.235 : 0.178)
        }
        box(.walnut, [3.1, 0.19, -1.94], [1.28, 0.36, 0.62], solid: true, shade: true)
        cushion(.coffeeTop, [3.1, 0.41, -1.94], [1.73, 0.09, 0.86])
        box(.teal, [2.65, 0.477, -1.9], [0.41, 0.05, 0.29])
        box(.cream, [2.68, 0.517, -1.92], [0.32, 0.03, 0.25])
        pot([3.55, 0.453, -1.92], 0.42)
        teaService()
        pot([4.85, 0, -4.07], 1.55)
        for x: Float in [-2.6, 2.6] {
            box(.walnut, [x, 3.09, -2], [0.16, 0.22, 6])
            box(.light, [x, 2.97, -2], [0.045, 0.02, 5.85])
        }
    }

    private mutating func terraceAndBalcony() {
        box(.oak, [0, 3.29, -6], [10, 0.22, 2], shade: true)
        for level: Float in [3.4, 6.8] {
            let balcony = level < 6
            let halfWidth: Float = balcony ? 5 : 8
            let rear: Float = balcony ? -6.96 : -4.94
            box(.limestone, [0, level + 0.29, rear], [halfWidth * 2, 0.58, 0.12], solid: true)
            box(.charcoal, [0, level + 1.04, rear], [halfWidth * 2, 0.06, 0.09])
            for i in -8...8 {
                box(.charcoal, [Float(i) * halfWidth / 8, level + 0.8, rear], [0.035, 0.47, 0.035])
            }
            for side: Float in [-1, 1] {
                box(.limestone, [side * halfWidth, level + 0.51, balcony ? -6 : 0],
                    [0.12, 1.02, balcony ? 2 : 10], solid: true)
            }
        }
        box(.limestone, [0, 7.31, 4.95], [16, 1.02, 0.12], solid: true)
        for side: Float in [-1, 1] {
            pot([side * 4.26, 3.4, -6], 1.15)
            for z: Float in [-2.4, 2.4] {
                box(.walnut, [-4 + side * 2.55, 8.16, z], [0.18, 2.72, 0.18], solid: true)
            }
            box(.walnut, [-4, 9.52, side * 2.4], [5.5, 0.2, 0.2])
        }
        for i in 0..<17 {
            box(.oak, [-6.56 + Float(i) * 0.32, 9.69, 0], [0.12, 0.14, 5.2])
        }
        box(.limestone, [-4, 7.02, 1.4], [3.2, 0.44, 0.71], solid: true)
        box(.teal, [-4, 7.29, 1.4], [3.18, 0.1, 0.7])
    }
}
