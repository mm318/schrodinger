const std = @import("std");
const Complex = std.math.Complex(f64);

/// Classical RK4 is stable on a purely imaginary spectrum while |omega| * dt <= 2 * sqrt(2).
const rk4_imag_limit: f64 = 2.0 * std.math.sqrt2;
/// The spectral radius is estimated from below, so keep a margin on it.
const spectral_radius_margin: f64 = 0.85;

/// Growth factor of one classical RK4 step for y' = (z / dt) y.
fn growth(z: Complex) f64 {
    const one = Complex.init(1.0, 0.0);
    var sum = one;
    for ([_]f64{ 4.0, 3.0, 2.0, 1.0 }) |divisor| {
        sum = one.add(z.mul(sum).mul(Complex.init(1.0 / divisor, 0.0)));
    }
    return sum.magnitude();
}

/// Reports whether RK4 damps every eigenvalue in the rectangle -decay <= Re z <= 0,
/// |Im z| <= omega. The growth factor is the modulus of a polynomial, so its maximum lies on
/// the boundary, and conjugate points have equal growth.
fn stableRectangle(omega: f64, decay: f64) bool {
    if (!(omega <= rk4_imag_limit)) return false;
    const samples = 256;
    for (0..samples + 1) |i| {
        const s = @as(f64, @floatFromInt(i)) / samples;
        if (growth(Complex.init(-decay * s, omega)) > 1.0 + 1.0e-12) return false;
        if (growth(Complex.init(-decay, omega * s)) > 1.0 + 1.0e-12) return false;
    }
    return true;
}

/// Returns the number of fixed RK4 steps needed over `interval` for psi' = -i H psi - W psi,
/// given an estimate of the spectral radius of H and the largest entry of W >= 0. The
/// eigenvalues lie in the rectangle tested by stableRectangle. Returns null above max_steps.
pub fn rk4Steps(interval: f64, spectral_radius: f64, max_rate: f64, max_steps: usize) ?usize {
    const omega = interval * spectral_radius / spectral_radius_margin;
    const decay = interval * max_rate;
    const estimate = @ceil(@max(omega, decay) / rk4_imag_limit);
    if (!(estimate <= @as(f64, @floatFromInt(max_steps)))) return null;
    var steps = @max(1, @as(usize, @intFromFloat(estimate)));
    while (steps <= max_steps) : (steps += 1 + steps / 100) {
        const n: f64 = @floatFromInt(steps);
        if (stableRectangle(omega / n, decay / n)) return steps;
    }
    return null;
}

test "RK4 stability limits on the axes" {
    try std.testing.expect(stableRectangle(2.828, 0.0));
    try std.testing.expect(!stableRectangle(2.829, 0.0));
    try std.testing.expect(stableRectangle(0.0, 2.785));
    try std.testing.expect(!stableRectangle(0.0, 2.786));
}

test "RK4 step count" {
    const interval = 2.1e-4;
    const radius = 4.3144e5;
    // Undamped, the imaginary limit alone sets the count, and weak absorption leaves it alone.
    try std.testing.expectEqual(38, rk4Steps(interval, radius, 0.0, 1_000_000).?);
    try std.testing.expectEqual(38, rk4Steps(interval, radius, 5000.0, 1_000_000).?);
    // A mean free path of 0.5 angstrom, unstable with 38 steps.
    try std.testing.expect(rk4Steps(interval, radius, 5.656e5, 1_000_000).? > 38);
    try std.testing.expectEqual(null, rk4Steps(interval, radius, 1.0e12, 1_000_000));
    try std.testing.expectEqual(null, rk4Steps(interval, std.math.nan(f64), 0.0, 1_000_000));
}
