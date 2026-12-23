import EQCore
import Foundation

/// Neighbouring peak filters overlap, so setting each filter to its slider value
/// overshoots by several dB. This works out the filter gains whose *combined*
/// response matches the sliders, checking both at and between band centres.
public enum GainSolver {
    public static func filterGains(sliders: [Double], layout: BandLayout, sampleRate: Double) -> [Double] {
        let centres = layout.frequencies
        precondition(sliders.count == centres.count)
        var result = [Double](repeating: 0, count: centres.count)
        let active = centres.indices.filter { centres[$0] < 0.47 * sampleRate }
        if active.isEmpty || active.allSatisfy({ abs(sliders[$0]) < 1e-9 }) { return result }

        var points: [(frequency: Double, target: Double, weight: Double)] = []
        for (i, band) in active.enumerated() {
            points.append((centres[band], sliders[band], 1))
            if i + 1 < active.count {
                let next = active[i + 1]
                points.append(((centres[band] * centres[next]).squareRoot(),
                               (sliders[band] + sliders[next]) / 2, 0.35))
            }
        }

        let n = active.count
        func db(_ band: Int, _ gain: Double, _ frequency: Double) -> Double {
            layout.filter(at: centres[band], gainDB: gain, sampleRate: sampleRate)
                .magnitudeDB(at: frequency, sampleRate: sampleRate)
        }

        var gains = active.map { sliders[$0] * 0.6 }
        let damping = 0.008
        for _ in 0..<6 {
            var jacobian = [[Double]](repeating: [Double](repeating: 0, count: n), count: points.count)
            var residual = points.map(\.target)
            for (p, point) in points.enumerated() {
                for (j, band) in active.enumerated() {
                    let now = db(band, gains[j], point.frequency)
                    residual[p] -= now
                    jacobian[p][j] = (db(band, gains[j] + 0.1, point.frequency) - now) / 0.1
                }
            }
            var matrix = [[Double]](repeating: [Double](repeating: 0, count: n), count: n)
            var vector = [Double](repeating: 0, count: n)
            for (p, point) in points.enumerated() {
                for j in 0..<n {
                    let w = point.weight * jacobian[p][j]
                    vector[j] += w * residual[p]
                    for k in j..<n { matrix[j][k] += w * jacobian[p][k] }
                }
            }
            for j in 0..<n {
                matrix[j][j] += damping
                vector[j] -= damping * gains[j] * 0.1   // gently discourage huge opposing gains
                for k in 0..<j { matrix[j][k] = matrix[k][j] }
            }
            guard let step = solveSymmetric(matrix, vector) else { break }
            for j in 0..<n { gains[j] = min(36, max(-36, gains[j] + step[j])) }
        }
        for (j, band) in active.enumerated() { result[band] = gains[j] }
        return result
    }

    /// Cholesky solve for a symmetric positive-definite system.
    static func solveSymmetric(_ a: [[Double]], _ b: [Double]) -> [Double]? {
        let n = b.count
        var l = [[Double]](repeating: [Double](repeating: 0, count: n), count: n)
        for i in 0..<n {
            for j in 0...i {
                var sum = a[i][j]
                for k in 0..<j { sum -= l[i][k] * l[j][k] }
                if i == j {
                    guard sum > 0 else { return nil }
                    l[i][i] = sum.squareRoot()
                } else {
                    l[i][j] = sum / l[j][j]
                }
            }
        }
        var x = b
        for i in 0..<n {
            for k in 0..<i { x[i] -= l[i][k] * x[k] }
            x[i] /= l[i][i]
        }
        for i in stride(from: n - 1, through: 0, by: -1) {
            for k in (i + 1)..<n { x[i] -= l[k][i] * x[k] }
            x[i] /= l[i][i]
        }
        return x
    }
}
