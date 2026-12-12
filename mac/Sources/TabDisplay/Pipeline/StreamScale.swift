enum StreamScale: String, CaseIterable {
    case native = "Native"
    case eighty = "80%"
    case threeQuarters = "75%"
    case fiveEighths = "62.5%"
    case half = "50%"

    private var factor: Double {
        switch self {
        case .native: return 1
        case .eighty: return 0.8
        case .threeQuarters: return 0.75
        case .fiveEighths: return 0.625
        case .half: return 0.5
        }
    }

    func size(for panel: (w: Int, h: Int)) -> (w: Int, h: Int) {
        // NV12 requires even dimensions. Round each axis to the nearest pair of pixels.
        func even(_ pixels: Int) -> Int { max(2, Int((Double(pixels) * factor / 2).rounded()) * 2) }
        return (even(panel.w), even(panel.h))
    }
}
