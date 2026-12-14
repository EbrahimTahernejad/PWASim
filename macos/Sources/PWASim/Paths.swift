import CoreGraphics

/// Rounded rectangles with "continuous" corners, as iPhone screens have.
///
/// The corner curve is taken from the iPhone Duo device type's own display mask
/// (`/Library/Developer/CoreSimulator/Profiles/DeviceTypes/iPhone Duo.simdevicetype/
/// Contents/Resources/1C896A2B-….pdf`): three cubic segments per corner that start
/// 1.28194·r from the corner. Both its 59 pt and 8 pt corners use the same
/// coefficients, so they are expressed here per unit radius.
enum ContinuousCorner {
    static let reach = 1.28194
    // (along incoming edge, along outgoing edge) per unit radius, from the corner point.
    private static let segments: [((Double, Double), (Double, Double), (Double, Double))] = [
        ((0.83635, 0), (0.67470, 0.04641), (0.51174, 0.13356)),
        ((0.34878, 0.22072), (0.22089, 0.34861), (0.13373, 0.51158)),
        ((0.04641, 0.67470), (0, 0.83635), (0, 1.28194)),
    ]

    /// Path in a y-down coordinate space (flipped views), clockwise from the top-left.
    static func path(_ r: CGRect, _ c: Corners) -> CGPath {
        let p = CGMutablePath()
        let limit = min(r.width, r.height) / 2 / reach
        func clamp(_ v: Double) -> Double { max(0, min(v, limit)) }
        let ul = clamp(c.ul), ur = clamp(c.ur), lr = clamp(c.lr), ll = clamp(c.ll)

        // corner point, unit vector back along the incoming edge (e1), unit vector along the outgoing edge (e2)
        func corner(_ C: CGPoint, _ e1: CGVector, _ e2: CGVector, _ rad: Double) {
            func pt(_ a: Double, _ b: Double) -> CGPoint {
                CGPoint(x: C.x + rad * (a * e1.dx + b * e2.dx), y: C.y + rad * (a * e1.dy + b * e2.dy))
            }
            p.addLine(to: pt(reach, 0))
            guard rad > 0 else { return }
            for s in segments {
                p.addCurve(to: pt(s.2.0, s.2.1), control1: pt(s.0.0, s.0.1), control2: pt(s.1.0, s.1.1))
            }
        }
        p.move(to: CGPoint(x: r.minX + reach * ul, y: r.minY))
        corner(CGPoint(x: r.maxX, y: r.minY), CGVector(dx: -1, dy: 0), CGVector(dx: 0, dy: 1), ur)
        corner(CGPoint(x: r.maxX, y: r.maxY), CGVector(dx: 0, dy: -1), CGVector(dx: -1, dy: 0), lr)
        corner(CGPoint(x: r.minX, y: r.maxY), CGVector(dx: 1, dy: 0), CGVector(dx: 0, dy: -1), ll)
        corner(CGPoint(x: r.minX, y: r.minY), CGVector(dx: 0, dy: 1), CGVector(dx: 1, dy: 0), ul)
        p.closeSubpath()
        return p
    }
}
