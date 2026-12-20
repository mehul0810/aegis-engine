// Original street elevation, in metres. A deep porch links a screened stair bay
// to a long shaded bedroom window. The fixed sills are also the walking boundary.
extension HomeBuilder {
    mutating func frontage() {
        // The front door slides behind the solid section to its left.
        box(.walnut,[-2.08,1.6,5],[2.16,3.2,0.2],solid:true)
        box(.walnut,[1.38,1.6,5],[0.76,3.2,0.2],solid:true)
        box(.charcoal,[0,2.99,5.01],[2,0.42,0.2])
        box(.light,[0,2.86,5.13],[1.94,0.035,0.06])
        box(.limestone,[0,0.002,5.76],[3.12,0.028,1.52])
        box(.walnut,[0,3.01,5.88],[3.8,0.18,1.94], shade: true)
        box(.charcoal,[0,3.13,5.88],[3.9,0.09,2])
        for side: Float in [-1,1] {
            box(.brass,[side*1.04,1.44,5.13],[0.045,2.88,0.07])
            box(.charcoal,[side*1.35,1.52,5.19],[0.14,0.73,0.18])
            box(.light,[side*1.35,1.52,5.29],[0.078,0.59,0.035])
            box(.light,[side*1.18,2.902,5.87],[0.055,0.025,1.56])
        }

        // Off-centre two-storey masonry pier and a projecting timber lintel.
        box(.brick,[2.61,3.54,5.28],[1.70,7.08,0.75],solid:true, shade: true)
        box(.limestone,[2.61,7.12,5.28],[1.82,0.1,0.87])
        box(.plaster,[-2.31,6.66,5.83],[11.46,0.30,1.86], shade: true)
        box(.walnut,[-2.31,6.48,5.86],[11.42,0.07,1.76])
        box(.charcoal,[-2.31,6.81,6.76],[11.46,0.045,0.055])
        box(.plaster,[-7.81,4.93,5.79],[0.38,3.2,1.72])
        box(.plaster,[-2.29,3.43,5.83],[11.5,0.28,1.85], shade: true)
        box(.walnut,[-4.75,3.25,5.86],[6.46,0.08,1.76])
        box(.limestone,[-3.02,3.75,6.45],[9.36,0.45,0.44], shade: true)
        box(.soil,[-3.02,3.98,6.45],[9.15,0.025,0.35])
        box(.charcoal,[-3.02,4.40,6.39],[9.36,0.055,0.06])
        for i in 0..<10 {
            box(.charcoal,[-7.55+Float(i),4.17,6.39],[0.026,0.46,0.028])
        }
        // Shaded recesses with three-sided reveals and narrow mullions.
        func span(_ a: Float,_ b: Float,_ base: Float,_ bays: Int) {
            let x = (a+b)*0.5, width = b-a
            box(.plaster,[x,base+0.36,5],[width,0.72,0.2],solid:true)
            box(.plaster,[x,base+2.97,5],[width,0.46,0.2])
            box(.limestone,[x,base+0.725,5.09],[width,0.075,0.43])
            for y: Float in [0.80,2.71] {
                box(.charcoal,[x,base+y,5.04],[width,0.085,0.18])
            }
            for i in 0...bays {
                let u = a+0.045+(width-0.09)*Float(i)/Float(bays)
                box(.charcoal,[u,base+1.75,5.04],[0.078,2,0.16])
            }
            for edge in [a+0.13,b-0.13] {
                box(.linen,[edge,base+1.76,4.84],[0.26,2,0.095])
            }
        }
        span(-8,-3.16,0,4)
        span(-7.62,1.76,3.4,7)
        span(3.46,7.72,0,3)
        span(3.46,7.72,3.4,3)
        box(.limestone,[7.86,3.4,5.26],[0.28,6.8,0.72],solid:true)
        for i in 0..<12 {
            box(.walnut,[4.82+Float(i)*0.238,3.3,5.72],[0.092,6.36,0.29],solid:true)
        }
        for i in 0..<8 {
            box(.oak,[-1.18+Float(i)*0.208,4.98,6.12],[0.087,2.96,0.20])
        }
        for i in 0..<6 {
            box(.walnut,[-7.82+Float(i)*0.20,1.59,5.69],[0.084,3.18,0.20],solid:true)
        }
    }
}
