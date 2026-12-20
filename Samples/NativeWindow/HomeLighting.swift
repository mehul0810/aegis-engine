import AegisCore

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
}
