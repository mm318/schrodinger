const std = @import("std");

/// Periodic Gauss-Lobatto operator on a box of nel[0] x nel[1] x nel[2] cubic elements of
/// width 1 / elements_per_unit, in x-fastest tensor order.
pub fn Grid(comptime p: usize, comptime nel: [3]usize, comptime elements_per_unit: usize) type {
    return struct {
        const Self = @This();
        /// Nodes along x, y and z.
        pub const n = [3]usize{ p * nel[0], p * nel[1], p * nel[2] };
        pub const max_n = @max(n[0], n[1], n[2]);
        pub const count = n[0] * n[1] * n[2];
        pub const width = 2 * p + 1;
        nodes: [p + 1]f64,
        coefficients: [p * width]f64,
        /// Node positions, shared by all axes; axis d uses the first n[d] + 1.
        coordinates: [max_n + 1]f64,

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
            comptime std.debug.assert(p >= 1 and @min(nel[0], nel[1], nel[2]) >= 2);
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
            const h = 1 / @as(f64, @floatFromInt(elements_per_unit));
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
            for (&self.coordinates, 0..) |*coordinate, i| coordinate.* = (@as(f64, @floatFromInt(i / p)) + (1 + self.nodes[i % p]) / 2) * h;
            return self;
        }

        pub fn axisIndex(self: *const Self, axis: usize, coord: f64) !usize {
            const length = @as(f64, @floatFromInt(nel[axis])) / elements_per_unit;
            const periodic = coord - length * @floor(coord / length);
            const e = @min(nel[axis] - 1, @as(usize, @intFromFloat(@floor(periodic * elements_per_unit))));
            for (0..p + 1) |t| {
                const index = e * p + t;
                if (@abs(self.coordinates[index] - periodic) < 1e-9) return index % n[axis];
            }
            return error.UnrecognizedNode;
        }

        /// Decay of the output component: subtracts rate * state at every node.
        pub const Damping = struct { rate: []const f64, state: []const f64 };

        /// Computes output = sign * (0.5 K input + potential * input) - damping, spreading z-slabs over
        /// the worker pool of `io`. Returns false if a slab had to run on the calling thread
        /// because no worker was available.
        pub fn apply(self: *const Self, io: std.Io, sign: f64, input: []const f64, potential: []const f64, damping: ?Damping, output: []f64) bool {
            const workers = @min(8, n[2]);
            var group: std.Io.Group = .init;
            var parallel = true;
            for (0..workers - 1) |i| {
                const start = n[2] * i / workers;
                const end = n[2] * (i + 1) / workers;
                group.concurrent(io, applyRange, .{ self, sign, input, potential, damping, output, start, end }) catch {
                    parallel = false;
                    self.applyRange(sign, input, potential, damping, output, start, end);
                };
            }
            self.applyRange(sign, input, potential, damping, output, n[2] * (workers - 1) / workers, n[2]);
            // Every task has finished when await returns, even if it reports cancelation.
            group.await(io) catch {};
            return parallel;
        }

        /// One x-row of the input and its weight in the row being computed.
        const Term = struct { start: usize, weight: f64 };

        fn applyRange(self: *const Self, sign: f64, input: []const f64, potential: []const f64, damping: ?Damping, output: []f64, start: usize, end: usize) void {
            const nx = n[0];
            var padded: [nx + 2 * p]f64 = undefined;
            for (start..end) |z| for (0..n[1]) |y| {
                const row = nx * (y + n[1] * z);

                // The y and z couplings have constant weights along the row.
                var terms: [2 * width]Term = undefined;
                var term_count: usize = 0;
                for (0..width) |k| {
                    const wy = 0.5 * self.coefficients[(y % p) * width + k];
                    if (wy != 0) {
                        terms[term_count] = .{ .start = nx * ((y + n[1] + k - p) % n[1] + n[1] * z), .weight = wy };
                        term_count += 1;
                    }
                    const wz = 0.5 * self.coefficients[(z % p) * width + k];
                    if (wz != 0) {
                        terms[term_count] = .{ .start = nx * (y + n[1] * ((z + n[2] + k - p) % n[2])), .weight = wz };
                        term_count += 1;
                    }
                }

                // The x couplings depend on the node's place in its element.
                @memcpy(padded[p..][0..nx], input[row..][0..nx]);
                @memcpy(padded[0..p], input[row + nx - p ..][0..p]);
                @memcpy(padded[p + nx ..][0..p], input[row..][0..p]);
                const out = output[row..][0..nx];
                var x: usize = 0;
                while (x < nx) : (x += p) {
                    inline for (0..p) |t| {
                        const first = if (t == 0) 0 else p - t;
                        const last = if (t == 0) 2 * p else 2 * p - t;
                        var sum: f64 = 0;
                        inline for (first..last + 1) |k| sum += self.coefficients[t * width + k] * padded[x + t + k];
                        out[x + t] = 0.5 * sum;
                    }
                }

                const lanes = 8;
                x = 0;
                while (x + lanes <= nx) : (x += lanes) self.finishBlock(lanes, sign, input, potential[row..], row, terms[0..term_count], out, x);
                while (x < nx) : (x += 1) self.finishBlock(1, sign, input, potential[row..], row, terms[0..term_count], out, x);

                if (damping) |loss| {
                    for (out, loss.rate[row..][0..nx], loss.state[row..][0..nx]) |*value, rate, state| value.* -= rate * state;
                }
            };
        }

        /// Adds the potential and the y and z couplings to `lanes` nodes of a row.
        inline fn finishBlock(_: *const Self, comptime lanes: usize, sign: f64, input: []const f64, potential: []const f64, row: usize, terms: []const Term, out: []f64, x: usize) void {
            const V = @Vector(lanes, f64);
            const psi: V = input[row + x ..][0..lanes].*;
            const v: V = potential[x..][0..lanes].*;
            var sum: V = @as(V, out[x..][0..lanes].*) + v * psi;
            for (terms) |term| sum += @as(V, @splat(term.weight)) * @as(V, input[term.start + x ..][0..lanes].*);
            out[x..][0..lanes].* = @as(V, @splat(sign)) * sum;
        }
    };
}

test "periodic stiffness annihilates constants for several orders" {
    inline for (.{ 1, 2, 3, 4, 6 }) |p| {
        const G = Grid(p, @splat(4), 4);
        const grid = G.init();
        for (0..p) |t| {
            var sum: f64 = 0;
            for (grid.coefficients[t * G.width ..][0..G.width]) |c| sum += c;
            try std.testing.expectApproxEqAbs(@as(f64, 0), sum, 1e-10);
        }
    }
}

test "order-four incident plane wave sampled kinetic energy" {
    const grid = Grid(4, @splat(40), 40).init();
    const x: usize = (12345 * 7) % 160;
    const k = 2 * std.math.pi * 25;
    var hpsi: f64 = 0;
    for (0..Grid(4, @splat(40), 40).width) |offset| {
        const j = (x + 160 + offset - 4) % 160;
        hpsi += 0.5 * grid.coefficients[(x % 4) * 9 + offset] * @cos(k * grid.coordinates[j]);
    }
    const energy = hpsi / @cos(k * grid.coordinates[x]);
    try std.testing.expectApproxEqAbs(@as(f64, 12331.863), energy, 0.001);
}

test "three-dimensional periodic stencil and potential on a constant" {
    const G = Grid(3, .{ 2, 4, 3 }, 2);
    const grid = G.init();
    const input: [G.count]f64 = @splat(2);
    const potential: [G.count]f64 = @splat(-7);
    var output: [G.count]f64 = undefined;
    try std.testing.expect(grid.apply(std.testing.io, 1, &input, &potential, null, &output));
    for (output) |value| try std.testing.expectApproxEqAbs(@as(f64, -14), value, 1e-11);
}

test "stencil on an oblong box reproduces a product of waves" {
    const G = Grid(4, .{ 24, 16, 8 }, 8);
    const grid = G.init();
    const gpa = std.testing.allocator;
    const buffer = try gpa.alloc(f64, 3 * G.count);
    defer gpa.free(buffer);
    const input = buffer[0..G.count];
    const potential = buffer[G.count..][0..G.count];
    const output = buffer[2 * G.count ..];
    // One period along each axis of the 3 x 2 x 1 box.
    const k = [3]f64{ 2.0 * std.math.pi / 3.0, 2.0 * std.math.pi / 2.0, 2.0 * std.math.pi };
    var i: usize = 0;
    for (0..G.n[2]) |z| for (0..G.n[1]) |y| for (0..G.n[0]) |x| {
        input[i] = @cos(k[0] * grid.coordinates[x]) * @cos(k[1] * grid.coordinates[y]) * @cos(k[2] * grid.coordinates[z]);
        potential[i] = grid.coordinates[x];
        i += 1;
    };
    try std.testing.expect(grid.apply(std.testing.io, -1, input, potential, .{ .rate = potential, .state = input }, output));
    const energy = 0.5 * (k[0] * k[0] + k[1] * k[1] + k[2] * k[2]);
    for (input, potential, output) |psi, v, value| try std.testing.expectApproxEqAbs(-(energy + v) * psi - v * psi, value, 1e-2);
}
