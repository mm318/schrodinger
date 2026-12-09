const std = @import("std");

/// Periodic Gauss-Lobatto operator, in x-fastest tensor order.
pub fn Grid(comptime p: usize, comptime nel: usize) type {
    return struct {
        const Self = @This();
        pub const n = p * nel;
        pub const count = n * n * n;
        pub const width = 2 * p + 1;
        nodes: [p + 1]f64,
        coefficients: [p * width]f64,
        coordinates: [n + 1]f64,

        fn legendre(x: f64) struct { f64, f64 } {
            var prev: f64 = 1;
            var value = x;
            for (2..p + 1) |i| {
                const k: f64 = @floatFromInt(i);
                const next = ((2 * k - 1) * x * value - (k - 1) * prev) / k;
                prev = value;
                value = next;
            }
            return .{ value, prev };
        }

        pub fn init() Self {
            comptime std.debug.assert(p >= 1 and nel >= 2);
            var self: Self = undefined;
            self.nodes[0] = -1;
            self.nodes[p] = 1;
            const pf: f64 = @floatFromInt(p);
            for (1..p) |i| {
                var x = -@cos(std.math.pi * @as(f64, @floatFromInt(i)) / pf);
                for (0..50) |_| {
                    const lp = legendre(x);
                    const delta = (x * lp[0] - lp[1]) / ((pf + 1) * lp[0]);
                    x -= delta;
                    if (@abs(delta) < 1e-15) break;
                }
                self.nodes[i] = x;
            }
            var weights: [p + 1]f64 = undefined;
            var bary: [p + 1]f64 = @splat(1);
            for (0..p + 1) |i| {
                const lp = legendre(self.nodes[i])[0];
                weights[i] = 2 / (pf * (pf + 1) * lp * lp);
                for (0..p + 1) |j| {
                    if (i != j) bary[i] *= self.nodes[i] - self.nodes[j];
                }
            }
            var d: [p + 1][p + 1]f64 = @splat(@splat(0));
            for (0..p + 1) |q| {
                for (0..p + 1) |i| {
                    if (q != i) {
                        d[q][i] = bary[q] / bary[i] / (self.nodes[q] - self.nodes[i]);
                        d[q][q] -= d[q][i];
                    }
                }
            }
            const h = 1 / @as(f64, @floatFromInt(nel));
            var ke: [p + 1][p + 1]f64 = @splat(@splat(0));
            for (0..p + 1) |i| for (0..p + 1) |j| {
                for (0..p + 1) |q| ke[i][j] += 2 / h * weights[q] * d[q][i] * d[q][j];
            };
            self.coefficients = @splat(0);
            for (0..p) |t| {
                const mass = h / 2 * (if (t == 0) weights[0] + weights[p] else weights[t]);
                for (0..p + 1) |j| self.coefficients[t * width + p + j - t] += ke[t][j] / mass;
                if (t == 0) for (0..p + 1) |j| {
                    self.coefficients[j] += ke[p][j] / mass;
                };
            }
            for (0..n) |i| self.coordinates[i] = (@as(f64, @floatFromInt(i / p)) + (1 + self.nodes[i % p]) / 2) * h;
            self.coordinates[n] = 1;
            return self;
        }

        pub fn axisIndex(self: *const Self, coord: f64) !usize {
            const periodic = coord - @floor(coord);
            const e = @min(nel - 1, @as(usize, @intFromFloat(@floor(periodic * nel))));
            for (0..p + 1) |t| {
                const index = e * p + t;
                if (@abs(self.coordinates[index] - periodic) < 1e-9) return index % n;
            }
            return error.UnrecognizedNode;
        }

        /// Computes output = 0.5 K input + potential * input, spreading z-slabs over the
        /// worker pool of `io`. Returns false if a slab had to run on the calling thread
        /// because no worker was available.
        pub fn apply(self: *const Self, io: std.Io, input: []const f64, potential: []const f64, output: []f64) bool {
            const workers = @min(8, n);
            var group: std.Io.Group = .init;
            var parallel = true;
            for (0..workers - 1) |i| {
                const start = n * i / workers;
                const end = n * (i + 1) / workers;
                group.concurrent(io, applyRange, .{ self, input, potential, output, start, end }) catch {
                    parallel = false;
                    self.applyRange(input, potential, output, start, end);
                };
            }
            self.applyRange(input, potential, output, n * (workers - 1) / workers, n);
            // Every task has finished when await returns, even if it reports cancelation.
            group.await(io) catch {};
            return parallel;
        }

        fn applyRange(self: *const Self, input: []const f64, potential: []const f64, output: []f64, start: usize, end: usize) void {
            for (start..end) |z| for (0..n) |y| for (0..n) |x| {
                const i = x + n * (y + n * z);
                var sum: f64 = 0;
                for (0..width) |k| {
                    const xx = (x + n + k - p) % n;
                    const yy = (y + n + k - p) % n;
                    const zz = (z + n + k - p) % n;
                    sum += self.coefficients[(x % p) * width + k] * input[xx + n * (y + n * z)];
                    sum += self.coefficients[(y % p) * width + k] * input[x + n * (yy + n * z)];
                    sum += self.coefficients[(z % p) * width + k] * input[x + n * (y + n * zz)];
                }
                output[i] = 0.5 * sum + potential[i] * input[i];
            };
        }
    };
}

test "periodic stiffness annihilates constants for several orders" {
    inline for (.{ 1, 2, 3, 4, 6 }) |p| {
        const grid = Grid(p, 4).init();
        for (0..p) |t| {
            var sum: f64 = 0;
            for (grid.coefficients[t * Grid(p, 4).width ..][0..Grid(p, 4).width]) |c| sum += c;
            try std.testing.expectApproxEqAbs(@as(f64, 0), sum, 1e-10);
        }
    }
}

test "order-four incident plane wave sampled kinetic energy" {
    const grid = Grid(4, 40).init();
    const x: usize = (12345 * 7) % 160;
    const k = 2 * std.math.pi * 25;
    var hpsi: f64 = 0;
    for (0..Grid(4, 40).width) |offset| {
        const j = (x + 160 + offset - 4) % 160;
        hpsi += 0.5 * grid.coefficients[(x % 4) * 9 + offset] * @cos(k * grid.coordinates[j]);
    }
    const energy = hpsi / @cos(k * grid.coordinates[x]);
    try std.testing.expectApproxEqAbs(@as(f64, 12331.863), energy, 0.001);
}

test "three-dimensional periodic stencil and potential on a constant" {
    const G = Grid(3, 2);
    const grid = G.init();
    const input: [G.count]f64 = @splat(2);
    const potential: [G.count]f64 = @splat(-7);
    var output: [G.count]f64 = undefined;
    try std.testing.expect(grid.apply(std.testing.io, &input, &potential, &output));
    for (output) |value| try std.testing.expectApproxEqAbs(@as(f64, -14), value, 1e-11);
}
