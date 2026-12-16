/// Choose a complete route before allocating targets. Native means keep the
/// application's baseline, not that a GPU or drawable is guaranteed to exist.
public enum GraphicsRoute: String, CaseIterable, Sendable {
    case native, spatial, temporal, metal4Native, metal4Spatial, metal4Temporal

    public enum Rejection: Sendable {
        case unsupported, missingResources, unqualified, noBenefit
    }

    public struct Selection: Sendable {
        public let route: GraphicsRoute
        public let rejections: [GraphicsRoute: Rejection]
    }

    /// API and device support only. Metal 4 additionally requires the bound queue diagnostic.
    public func supported(in environment: TechniqueCatalog.Environment) -> Bool {
        guard environment.deviceAvailability == .available else { return false }
        let api = environment.apiAvailability
        let features = environment.deviceSupport
        let metal4 = self == .metal4Native || self == .metal4Spatial || self == .metal4Temporal
        if metal4 {
            guard api["metal4.sdk"] == .available, api["metal4.os"] == .available,
                  features["metal4.family"] == .supported,
                  features["metal4.command_queue"] == .supported,
                  environment.commandQueueAvailability == .available else { return false }
        }
        if self == .native || self == .metal4Native { return true }
        let kind = self == .spatial || self == .metal4Spatial ? "spatial" : "temporal"
        let key = "metalfx." + kind + (metal4 ? ".metal4" : "")
        return api[key + ".api"] == .available && features[key] == .supported
    }

    /// Pass only implemented routes with all resources ready (including valid
    /// depth, motion, history and reset handling for temporal reconstruction).
    /// Measurements must be independently qualified, budget-admitted gains
    /// over baseline in comparable units for this exact workload and device.
    /// Raw probe results and offscreen timings do not establish qualification.
    public static func select(environment: TechniqueCatalog.Environment, available: Set<Self>,
                              measurements: [Self: TechniqueCatalog.Measurement] = [:]) -> Selection {
        var rejected: [Self: Rejection] = [:]
        var choice = Self.native
        var benefit = 0.0
        var cost = Double.infinity
        for route in allCases where route != .native {
            guard route.supported(in: environment) else {
                rejected[route] = .unsupported
                continue
            }
            guard available.contains(route) else {
                rejected[route] = .missingResources
                continue
            }
            guard let value = measurements[route],
                  let catalog = try? TechniqueCatalog([.init(id: route.rawValue, qualification: .qualified,
                                                            qualificationEvidence: value)]),
                  catalog.select(preferences: [route.rawValue], environment: environment).selectedID == route.rawValue
            else {
                rejected[route] = .unqualified
                continue
            }
            guard value.benefit > 0 else {
                rejected[route] = .noBenefit
                continue
            }
            if value.benefit > benefit || (value.benefit == benefit && value.cost < cost) {
                choice = route
                benefit = value.benefit
                cost = value.cost
            }
        }
        return Selection(route: choice, rejections: rejected)
    }
}
