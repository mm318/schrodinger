const std = @import("std");

const a = @import("arkode-zig");
const cm = @import("cmfem");
const vtu = @import("vtu_writer");
const rk4Steps = @import("stability.zig").rk4Steps;
const Grid = @import("spectral.zig").Grid(@intCast(fem_order), box_elements, elements_per_unit);
const Backend = enum { cpu, gpu, stencil };

// Not re-exported by arkode-zig.
extern fn SUNContext_GetLastError(sunctx: a.SUNContext) c_int;

const Nt: usize = 100;
const T0: f64 = 0.0;
const Tf: f64 = 0.021;

const spectral_radius_iterations: usize = 40;
// Threads for ARKODE's vector operations when the state is in host memory.
const vector_threads = 8;
// ARKODE's "no implicit table" id, selecting a purely explicit method.
const arkode_dirk_none: c_int = -1;

// Order-4 elements need about 5 nodes per wavelength; lower orders need many more.
// Element size matters too: order-p elements have narrow stop bands at k * H = m * pi
// (m = 1 .. p-1, H = element width), so elements_per_unit must keep every m * pi / H
// outside the packet spectrum. Startup prints a warning otherwise.
const fem_order: c_int = 4;
const elements_per_unit: usize = 40;
// The box is long in x to hold the packet, the crystal, the reflected packet and an open end
// on each side.
const box_elements = [3]usize{ 176, 48, 48 };
const min_nodes_per_wavelength: f64 = 5.0;

const domain_x: f64 = @as(f64, @floatFromInt(box_elements[0])) / elements_per_unit;
const domain_y: f64 = @as(f64, @floatFromInt(box_elements[1])) / elements_per_unit;
const domain_z: f64 = @as(f64, @floatFromInt(box_elements[2])) / elements_per_unit;
const domain = [3]f64{ domain_x, domain_y, domain_z };
const two_pi: f64 = 2.0 * std.math.pi;
// Upper bound on fixed RK4 substeps per output interval, far above the 38 the current mesh needs.
const max_internal_substeps: usize = 1_000_000;

// The packet is long in x and wide in y and z so that its momentum is sharp enough for almost
// all of it to fall inside the crystal's band gap.
const packet_radius_x: f64 = 0.4;
const packet_radius_yz: f64 = 0.25;
const packet_x0: f64 = 1.3;
const packet_y0: f64 = 0.5 * domain_y;
const packet_z0: f64 = 0.5 * domain_z;
// Wavelengths per box length; whole numbers keep the phase continuous across the periodic faces.
// k = 2 pi * 77 / 4.4 = 110 is a 10.5 eV electron, in the middle of the band gap.
const packet_mode_x: f64 = 77.0;
const packet_mode_y: f64 = 0.0;
const packet_mode_z: f64 = 0.0;
const packet_kx: f64 = two_pi * packet_mode_x / domain_x;
const packet_ky: f64 = two_pi * packet_mode_y / domain_y;
const packet_kz: f64 = two_pi * packet_mode_z / domain_z;
const packet_group_velocity_x: f64 = packet_kx;
const packet_wavenumber = @sqrt(packet_kx * packet_kx + packet_ky * packet_ky + packet_kz * packet_kz);
// |psi|^2 of the packet is Gaussian in k with standard deviation 1 / (sqrt(2) * radius);
// four of those cover all but a negligible part of the spectrum.
const packet_wavenumber_halfwidth = 4.0 / (std.math.sqrt2 * @min(packet_radius_x, packet_radius_yz));

// Crystal: a slab of a simple cubic lattice, one atom at the center of each cell of width
// lattice_constant. It repeats without a seam across the periodic y and z faces and leaves
// vacuum in front of and behind it in x, where the packet starts and leaves.
const atoms_per_unit: usize = 20;
const crystal_first_layer: usize = 48; // empty cells between x = 0 and the crystal
const crystal_layers: usize = 16;
const lattice_constant = 1.0 / @as(f64, @floatFromInt(atoms_per_unit));
const elements_per_cell = elements_per_unit / atoms_per_unit;
const box_cells = [3]usize{ box_elements[0] / elements_per_cell, box_elements[1] / elements_per_cell, box_elements[2] / elements_per_cell };
const atom_count = crystal_layers * box_cells[1] * box_cells[2];
const crystal_x_min = @as(f64, @floatFromInt(crystal_first_layer)) * lattice_constant;
const crystal_x_max = @as(f64, @floatFromInt(crystal_first_layer + crystal_layers)) * lattice_constant;
comptime {
    // Nuclei must sit on element corners: the mesh is finest there, and every atom then
    // sees the same nodes, so the discrete crystal is as periodic as the real one.
    if (elements_per_unit % (2 * atoms_per_unit) != 0) {
        @compileError("2 * atoms_per_unit must divide elements_per_unit");
    }
    if (box_elements[1] % elements_per_cell != 0 or box_elements[2] % elements_per_cell != 0) {
        @compileError("the box must be a whole number of lattice cells wide in y and z");
    }
    if (crystal_layers == 0 or (crystal_first_layer + crystal_layers) * elements_per_cell > box_elements[0]) {
        @compileError("the crystal must have at least one layer and fit in the box");
    }
}

// Each atom is a neutral ground-state hydrogen atom, seen by the electron as the static
// potential V(r) = -g (1/r + g) exp(-2 g r) of its proton and electron cloud. With
// hbar = m = 1 and unit charges the strength g is the inverse Bohr radius. Bare nuclei
// would not do: the potential of a lattice of net charges diverges.
const bohr_radius: f64 = 0.008;
const potential_strength = 1.0 / bohr_radius;
// V is infinite at a nucleus, so the mesh node there needs a finite stand-in. This value was
// calibrated against converged spectral solutions with the exact potential for packets at
// k = 104, 110, 117 and 157 (see AGENTS.md).
// Making the integral of V exact instead (-2.5e5) makes the atoms far too strong.
const nucleus_potential: f64 = -1.70e5;
comptime {
    if (fem_order != 4 or elements_per_unit != 40 or bohr_radius != 0.008 or packet_wavenumber < 104.0 or packet_wavenumber > 158.0) {
        @compileError("nucleus_potential must be recalibrated for this mesh, atom size or packet energy");
    }
}
// Absorption: the electron leaves its elastic state when it excites an atom, which a real
// potential cannot describe. An imaginary part -i W(r) removes that probability instead, at
// the rate 2 W |psi|^2. W follows the electron cloud of each atom, exp(-2 g r), and its
// integral over one atom is v sigma / 2, so an electron of speed v decays over the mean free
// path 1 / (n sigma) in a gas of n such atoms per unit volume.
// sigma is the total 1s-2s plus 1s-2p cross section of a hydrogen atom in units of a0^2, from
// the collision strengths 0.245 and 0.402 of Callaway, At. Data Nucl. Data Tables 57, 9 (1994):
// sigma = pi (0.245 + 0.402) / (2 k^2) with k^2 = 0.774 Ry. No other excitation is open here.
const excitation_cross_section: f64 = 1.315 * bohr_radius * bohr_radius;
comptime {
    if (@abs(packet_wavenumber * bohr_radius - 0.8796) > 0.002) {
        @compileError("excitation_cross_section must be updated for this packet energy");
    }
}
const atomic_mean_free_path = lattice_constant * lattice_constant * lattice_constant / excitation_cross_section;
const angstrom = bohr_radius / 0.529177;

// Open ends: the electron leaves through both x faces into free space. The mesh is periodic,
// so a strip of vacuum at each end absorbs what enters it before it can reach the other side.
// The loss rate grows as the cube of the depth into the strip, too gradually to reflect.
// About 1e-7 of a free packet at the packet's k = 110 survives them (see AGENTS.md).
const open_end_width: f64 = 0.4;
const open_end_peak_rate: f64 = 5000.0;
comptime {
    if (open_end_width > crystal_x_min or crystal_x_max > domain_x - open_end_width) {
        @compileError("the crystal must lie between the open ends");
    }
}
// exp(-2 g r) is below 1e-15 beyond this distance.
const atom_cutoff_radius = 17.5 * bohr_radius;
// Two points closer than this are the same mesh node.
const node_tolerance: f64 = 1.0e-9;

// Mesh resolution of the incident packet and of the fastest oscillation inside the well.
const node_spacing = 1.0 / @as(f64, @floatFromInt(@as(usize, @intCast(fem_order)) * elements_per_unit));
const packet_nodes_per_wavelength = two_pi / (packet_wavenumber * node_spacing);

// Cubic elements: scattered waves travel in every direction, so resolve all axes equally.
const inline_mesh = std.fmt.comptimePrint(
    \\MFEM INLINE mesh v1.0
    \\
    \\type = hex
    \\nx = {d}
    \\ny = {d}
    \\nz = {d}
    \\sx = {d}
    \\sy = {d}
    \\sz = {d}
, .{ box_elements[0], box_elements[1], box_elements[2], domain_x, domain_y, domain_z });

const Diagnostics = struct {
    norm: f64,
    x_mean: f64,
    y_mean: f64,
    z_mean: f64,
    sigma_x: f64,
    sigma_y: f64,
    sigma_z: f64,
    peak_amp: f64,
    in_crystal: f64, // probability of being between the crystal faces
    beyond_crystal: f64, // probability of being behind the crystal, up to the end of the box
    loss_rate: Losses, // probability lost per unit time
};

// When the packet's center reaches the crystal. Nothing can have come back from the crystal, or
// crossed it, and reached an open end by then.
const launch_end_time = (crystal_x_min - packet_x0) / packet_group_velocity_x;
comptime {
    if (!(launch_end_time > 0.0)) {
        @compileError("the packet must start in front of the crystal and move toward it");
    }
}

/// Probability removed by the open ends and by the crystal.
const Losses = struct {
    /// Lost to either end before launch_end_time: the tails of the initial packet, which
    /// start out inside the absorbing strips and never meet the crystal.
    launch: f64 = 0.0,
    left_end: f64 = 0.0,
    right_end: f64 = 0.0,
    crystal: f64 = 0.0,

    /// Adds the loss over the interval from start to end, given the loss rates at both times.
    fn accumulate(self: *Losses, before: Losses, after: Losses, start: f64, end: f64) void {
        const half = 0.5 * (end - start);
        const left_end = half * (before.left_end + after.left_end);
        const right_end = half * (before.right_end + after.right_end);
        if (end <= launch_end_time) {
            self.launch += left_end + right_end;
        } else {
            self.left_end += left_end;
            self.right_end += right_end;
        }
        self.crystal += half * (before.crystal + after.crystal);
    }

    fn total(self: Losses) f64 {
        return self.launch + self.left_end + self.right_end + self.crystal;
    }
};

/// Returns the square of a scalar value.
fn sqr(x: f64) f64 {
    return x * x;
}

/// Reads one coordinate axis from an MFEM point vector.
fn pointCoord(x: ?*const cm.CMFEM_Vector, axis: c_int) f64 {
    return cm.CMFEM_Vector_Get(x orelse @panic("null coordinate vector"), axis);
}

/// Returns the minimum-image offset on a periodic interval.
fn periodicOffset(coord: f64, center: f64, length: f64) f64 {
    const delta = coord - center;
    return delta - length * @floor(delta / length + 0.5);
}

/// Converts circular weighted sums back to a coordinate in [0, length).
fn circularMeanCoord(sum_sin: f64, sum_cos: f64, length: f64) f64 {
    if (sqr(sum_sin) + sqr(sum_cos) <= 1.0e-30) {
        return 0.0;
    }

    var angle = std.math.atan2(sum_sin, sum_cos);
    if (angle < 0.0) {
        angle += two_pi;
    }

    const coord = length * angle / two_pi;
    return if (coord >= length) coord - length else coord;
}

/// Returns the center of lattice cell i along any axis.
fn latticeSite(i: usize) f64 {
    return (@as(f64, @floatFromInt(i)) + 0.5) * lattice_constant;
}

/// Potential and unscaled absorption profile at a point.
const CrystalSample = struct { potential: ?f64, cloud: f64 };

/// Sums the contributions of all atoms at a point. The potential is null at a nucleus.
fn sampleCrystal(x: f64, y: f64, z: f64) CrystalSample {
    const cutoff2 = sqr(atom_cutoff_radius);
    var sum: f64 = 0.0;
    var cloud: f64 = 0.0;
    var at_nucleus = false;
    for (crystal_first_layer..crystal_first_layer + crystal_layers) |i| {
        const dx2 = sqr(periodicOffset(x, latticeSite(i), domain_x));
        if (dx2 > cutoff2) continue;
        for (0..box_cells[1]) |j| {
            const dxy2 = dx2 + sqr(periodicOffset(y, latticeSite(j), domain_y));
            if (dxy2 > cutoff2) continue;
            for (0..box_cells[2]) |k| {
                const r2 = dxy2 + sqr(periodicOffset(z, latticeSite(k), domain_z));
                if (r2 > cutoff2) continue;
                const r = @sqrt(r2);
                const decay = @exp(-2.0 * potential_strength * r);
                cloud += decay;
                if (r < node_tolerance) {
                    at_nucleus = true;
                } else {
                    sum -= potential_strength * (1.0 / r + potential_strength) * decay;
                }
            }
        }
    }
    return .{ .potential = if (at_nucleus) null else sum, .cloud = cloud };
}

/// Samples the crystal potential, using nucleus_potential at the nuclei, and the absorption
/// rate W at the nodes. W is scaled so that its lumped-mass integral over the crystal is
/// v d^3 / (2 mean_free_path) per atom; an infinite path turns absorption off.
fn sampleCrystalFields(potential: []f64, absorption: []f64, mean_free_path: f64, mass: []const f64, x: []const f64, y: []const f64, z: []const f64) !void {
    var nucleus_count: usize = 0;
    var cloud_integral: f64 = 0.0;
    for (potential, absorption, mass, x, y, z) |*value, *rate, m, xi, yi, zi| {
        const sample = sampleCrystal(xi, yi, zi);
        value.* = sample.potential orelse at_nucleus: {
            nucleus_count += 1;
            break :at_nucleus nucleus_potential;
        };
        rate.* = sample.cloud;
        cloud_integral += m * sample.cloud;
    }
    const cell_volume = lattice_constant * lattice_constant * lattice_constant;
    const scale = @as(f64, @floatFromInt(atom_count)) * packet_wavenumber * cell_volume / (2.0 * mean_free_path * cloud_integral);
    for (absorption) |*rate| rate.* *= scale;
    if (nucleus_count != atom_count) {
        std.debug.print("ERROR: {} of {} nuclei lie on mesh nodes\n", .{ nucleus_count, atom_count });
        return error.SetupFailed;
    }
}

/// Loss rate of the amplitude at x in the absorbing strips of the open ends.
fn openEndRate(x: f64) f64 {
    const depth = @max(open_end_width - x, x - (domain_x - open_end_width)) / open_end_width;
    return if (depth > 0.0) open_end_peak_rate * depth * depth * depth else 0.0;
}

/// Returns the first element stop band k = m * pi / H that falls inside the incident
/// packet's wavenumber range, or null when the spectrum avoids all of them.
fn stopBandInPacketSpectrum() ?f64 {
    const element_width = 1.0 / @as(f64, @floatFromInt(elements_per_unit));
    const k_min = packet_wavenumber - packet_wavenumber_halfwidth;
    const k_max = packet_wavenumber + packet_wavenumber_halfwidth;
    var m: usize = 1;
    while (m < @as(usize, @intCast(fem_order))) : (m += 1) {
        const band = @as(f64, @floatFromInt(m)) * std.math.pi / element_width;
        if (band >= k_min and band <= k_max) {
            return band;
        }
    }
    return null;
}

/// Evaluates the Gaussian envelope of the initial wave packet.
fn packetEnvelope(x: f64, y: f64, z: f64) f64 {
    const longitudinal = sqr(periodicOffset(x, packet_x0, domain_x) / packet_radius_x);
    const transverse = (sqr(periodicOffset(y, packet_y0, domain_y)) + sqr(periodicOffset(z, packet_z0, domain_z))) / sqr(packet_radius_yz);
    return @exp(-0.5 * (longitudinal + transverse));
}

/// Evaluates the real part of the initial Gaussian wave packet.
fn packetRealAtPoint(x: ?*const cm.CMFEM_Vector) f64 {
    const xcoord = pointCoord(x, 0);
    const ycoord = pointCoord(x, 1);
    const zcoord = pointCoord(x, 2);
    const envelope = packetEnvelope(xcoord, ycoord, zcoord);
    const phase = packet_kx * xcoord + packet_ky * ycoord + packet_kz * zcoord;
    return envelope * @cos(phase);
}

/// Evaluates the imaginary part of the initial Gaussian wave packet.
fn packetImagAtPoint(x: ?*const cm.CMFEM_Vector) f64 {
    const xcoord = pointCoord(x, 0);
    const ycoord = pointCoord(x, 1);
    const zcoord = pointCoord(x, 2);
    const envelope = packetEnvelope(xcoord, ycoord, zcoord);
    const phase = packet_kx * xcoord + packet_ky * ycoord + packet_kz * zcoord;
    return envelope * @sin(phase);
}

/// C callback used by MFEM coefficients to project the x coordinate.
fn xCoordCallback(x: ?*const cm.CMFEM_Vector, context: ?*anyopaque) callconv(.c) f64 {
    _ = context;
    return pointCoord(x, 0);
}

/// C callback used by MFEM coefficients to project the y coordinate.
fn yCoordCallback(x: ?*const cm.CMFEM_Vector, context: ?*anyopaque) callconv(.c) f64 {
    _ = context;
    return pointCoord(x, 1);
}

/// C callback used by MFEM coefficients to project the z coordinate.
fn zCoordCallback(x: ?*const cm.CMFEM_Vector, context: ?*anyopaque) callconv(.c) f64 {
    _ = context;
    return pointCoord(x, 2);
}

/// C callback that exposes the real wave-packet profile to MFEM.
fn packetRealCallback(x: ?*const cm.CMFEM_Vector, context: ?*anyopaque) callconv(.c) f64 {
    _ = context;
    return packetRealAtPoint(x);
}

/// C callback that exposes the imaginary wave-packet profile to MFEM.
fn packetImagCallback(x: ?*const cm.CMFEM_Vector, context: ?*anyopaque) callconv(.c) f64 {
    _ = context;
    return packetImagAtPoint(x);
}

/// Assembles the row-sum lumped mass: entry i is the integral of basis function i.
fn assembleLumpedMass(
    fes: *cm.CMFEM_FiniteElementSpace,
    one: *cm.CMFEM_ConstantCoefficient,
    mass_diag: *cm.CMFEM_Vector,
) !void {
    const form = cm.CMFEM_LinearForm_New(fes) orelse return error.SetupFailed;
    defer cm.CMFEM_LinearForm_Delete(form);

    cm.CMFEM_LinearForm_AddDomainIntegratorDliCc(form, one);
    cm.CMFEM_LinearForm_Assemble(form);
    cm.CMFEM_LinearForm_CopyToVector(form, mass_diag);
}

/// Returns the entries of an MFEM vector as a slice over its own storage.
fn vectorData(vector: *cm.CMFEM_Vector) []f64 {
    const len = @as(usize, @intCast(cm.CMFEM_Vector_Size(vector)));
    return cm.CMFEM_Vector_GetData(vector)[0..len];
}

/// Returns the entries of an MFEM grid function as a slice over its own storage.
fn gridFunctionData(grid_function: *cm.CMFEM_GridFunction) []f64 {
    const len = @as(usize, @intCast(cm.CMFEM_GridFunction_Size(grid_function)));
    return cm.CMFEM_GridFunction_GetData(grid_function)[0..len];
}

/// Builds the matrix-free stiffness operator for the kinetic-energy term.
fn buildStiffnessOperator(fes: *cm.CMFEM_FiniteElementSpace) !*cm.CMFEM_BilinearForm {
    const form = cm.CMFEM_BilinearForm_New(fes) orelse return error.SetupFailed;
    errdefer cm.CMFEM_BilinearForm_Delete(form);

    // Partial assembly keeps only quadrature-point data, so high-order elements stay cheap.
    cm.CMFEM_BilinearForm_SetAssemblyLevelPartial(form);
    cm.CMFEM_BilinearForm_AddDomainIntegratorDiGl(form);
    cm.CMFEM_BilinearForm_Assemble(form);
    return form;
}

const SetupTimer = struct {
    io: std.Io,
    last: std.Io.Timestamp,

    /// Starts a setup timer using the provided I/O clock.
    fn init(io: std.Io) SetupTimer {
        return .{
            .io = io,
            .last = std.Io.Timestamp.now(io, .awake),
        };
    }

    /// Prints the elapsed setup time since the previous timer checkpoint.
    fn print(self: *SetupTimer, comptime label: []const u8) void {
        const now = std.Io.Timestamp.now(self.io, .awake);
        const elapsed = self.last.durationTo(now);
        self.last = now;
        const seconds = @as(f64, @floatFromInt(elapsed.toNanoseconds())) /
            @as(f64, @floatFromInt(std.time.ns_per_s));
        std.debug.print("    setup {s}: {d:.3}s\n", .{ label, seconds });
    }
};

const Simulation = struct {
    gpa: std.mem.Allocator,
    mesh: *cm.CMFEM_Mesh,
    fec: *cm.CMFEM_H1FeCollection,
    fes: *cm.CMFEM_FiniteElementSpace,
    // One Hamiltonian channel per component of psi. A partially assembled form keeps
    // mutable work vectors, so each thread needs its own form and buffers.
    real_part: Channel,
    imag_part: ?Channel, // only for the cpu backend; the startup check reuses real_part
    mass_diag: *cm.CMFEM_Vector,
    mass: []f64,
    inv_mass: []f64,
    potential: []f64,
    absorption: []f64, // loss rate W of the amplitude
    x_coord: []f64,
    y_coord: []f64,
    z_coord: []f64,
    prob: []f64, // |psi|^2 in grid order
    io: std.Io,
    grid: Grid = undefined,
    permutation: []usize = &.{}, // MFEM index -> grid index
    grid_potential: []f64 = &.{},
    grid_absorption: []f64 = &.{},
    grid_mass: []f64 = &.{},
    backend: Backend = .cpu,
    gpu_potential: a.N_Vector = null, // potential, then absorption
    gpu_weights: a.N_Vector = null,
    gpu_stages: [2]a.N_Vector = @splat(null), // intermediate stages of a time step
    gpu_density: a.N_Vector = null,
    stage_kernel: a.N_VulkanKernel = null,
    density_kernel: a.N_VulkanKernel = null,
    rhs_evals: usize = 0, // during time stepping
    warned_serial: bool = false,
    setup_released: bool = false,
    ndofs: usize,

    /// Workgroups for density.slang: 64-wide rows in x, one group per (y, z) pair.
    const density_groups = [_]u32{ (Grid.n[0] + 63) / 64, Grid.n[1], Grid.n[2] };
    /// Workgroups for hamiltonian.slang: 16 elements in x, 4 per z plane, blocks of 16 rows in y.
    const stage_groups = [_]u32{ (box_elements[0] + 15) / 16, 4 * Grid.n[2], (Grid.n[1] + 15) / 16 };
    comptime {
        if (fem_order != 4) @compileError("hamiltonian.slang is written for order-4 elements");
    }

    /// Stiffness operator plus input/output buffers for one component of psi.
    const Channel = struct {
        stiffness: *cm.CMFEM_BilinearForm,
        state_vec: *cm.CMFEM_Vector,
        kinetic_vec: *cm.CMFEM_Vector,
        state: []f64,
        kinetic: []f64,

        fn init(fes: *cm.CMFEM_FiniteElementSpace, ndofs: usize) !Channel {
            const stiffness = try buildStiffnessOperator(fes);
            errdefer cm.CMFEM_BilinearForm_Delete(stiffness);
            const state_vec = cm.CMFEM_Vector_NewSize(@intCast(ndofs)) orelse return error.SetupFailed;
            errdefer cm.CMFEM_Vector_Delete(state_vec);
            const kinetic_vec = cm.CMFEM_Vector_NewSize(@intCast(ndofs)) orelse return error.SetupFailed;
            return .{
                .stiffness = stiffness,
                .state_vec = state_vec,
                .kinetic_vec = kinetic_vec,
                .state = vectorData(state_vec),
                .kinetic = vectorData(kinetic_vec),
            };
        }

        fn deinit(self: *Channel) void {
            cm.CMFEM_Vector_Delete(self.kinetic_vec);
            cm.CMFEM_Vector_Delete(self.state_vec);
            cm.CMFEM_BilinearForm_Delete(self.stiffness);
        }

        /// Computes kinetic = K state.
        fn applyStiffness(self: *Channel) void {
            cm.CMFEM_BilinearForm_Mult(self.stiffness, self.state_vec, self.kinetic_vec);
        }
    };

    /// Creates all mesh, FEM, operator, state, and output resources.
    fn init(io: std.Io, gpa: std.mem.Allocator, backend: Backend, mean_free_path: f64) !Simulation {
        std.debug.print("\n3D Schrödinger FEM setup:\n", .{});
        var setup_timer = SetupTimer.init(io);

        // Build the base structured mesh.
        var mesh = cm.CMFEM_Mesh_New() orelse return error.SetupFailed;
        errdefer cm.CMFEM_Mesh_Delete(mesh);
        cm.CMFEM_Mesh_Load(mesh, inline_mesh, 1, 0, 0);

        setup_timer.print("base mesh");

        // Convert opposite cube faces to periodic identifications.
        const periodic_mesh = cm.CMFEM_Mesh_NewPeriodic(mesh, domain_x, domain_y, domain_z) orelse return error.SetupFailed;
        cm.CMFEM_Mesh_Delete(mesh);
        mesh = periodic_mesh;
        setup_timer.print("periodic identification");

        // Create the finite element space.
        const dim = cm.CMFEM_Mesh_Dimension(mesh);
        const fec = cm.CMFEM_H1FeCollection_NewOrderDim(fem_order, dim) orelse return error.SetupFailed;
        errdefer cm.CMFEM_H1FeCollection_Delete(fec);
        const fes = cm.CMFEM_FiniteElementSpace_NewMeshH1(mesh, fec) orelse return error.SetupFailed;
        errdefer cm.CMFEM_FiniteElementSpace_Delete(fes);
        setup_timer.print("finite element space");

        // The lumped mass and the matrix-free stiffness act directly on true dofs,
        // which requires a conforming space without constrained dofs.
        const ndofs = @as(usize, @intCast(cm.CMFEM_FiniteElementSpace_GetTrueVSize(fes)));
        if (cm.CMFEM_FiniteElementSpace_GetVSize(fes) != cm.CMFEM_FiniteElementSpace_GetTrueVSize(fes)) {
            std.debug.print("ERROR: the finite element space has constrained dofs\n", .{});
            return error.SetupFailed;
        }

        // Prepare coefficient objects shared by operator assembly and projections.
        const one = cm.CMFEM_ConstantCoefficient_New(1.0) orelse return error.SetupFailed;
        defer cm.CMFEM_ConstantCoefficient_Delete(one);
        const x_coef = cm.CMFEM_FunctionCoefficient_New(xCoordCallback, null) orelse return error.SetupFailed;
        defer cm.CMFEM_FunctionCoefficient_Delete(x_coef);
        const y_coef = cm.CMFEM_FunctionCoefficient_New(yCoordCallback, null) orelse return error.SetupFailed;
        defer cm.CMFEM_FunctionCoefficient_Delete(y_coef);
        const z_coef = cm.CMFEM_FunctionCoefficient_New(zCoordCallback, null) orelse return error.SetupFailed;
        defer cm.CMFEM_FunctionCoefficient_Delete(z_coef);

        // A consistent mass solve inside every RHS evaluation is too expensive
        // here. Lump the mass by row sums instead; on these elements that equals
        // Gauss-Lobatto quadrature at the nodes, so every entry is positive and the
        // entries sum to the domain volume. The same diagonal mass is used for
        // evolution and diagnostics so the dynamics and reported norm stay aligned.
        const mass_diag = cm.CMFEM_Vector_NewSize(@intCast(ndofs)) orelse return error.SetupFailed;
        errdefer cm.CMFEM_Vector_Delete(mass_diag);
        try assembleLumpedMass(fes, one, mass_diag);
        const mass = vectorData(mass_diag);
        const inv_mass = try gpa.alloc(f64, ndofs);
        errdefer gpa.free(inv_mass);
        var total_mass: f64 = 0.0;
        for (inv_mass, mass, 0..) |*inverse, entry, i| {
            if (!(entry > 0.0)) {
                std.debug.print("ERROR: lumped mass entry {} is not positive ({e})\n", .{ i, entry });
                return error.SetupFailed;
            }
            total_mass += entry;
            inverse.* = 1.0 / entry;
        }
        setup_timer.print("lumped mass");
        std.debug.print("    lumped mass total = {d:.12} (domain volume = {d:.12})\n", .{
            total_mass,
            domain_x * domain_y * domain_z,
        });

        // Assemble the time-independent kinetic operator, once per thread that applies it.
        // Each one takes gigabytes.
        var real_part = try Channel.init(fes, ndofs);
        errdefer real_part.deinit();
        var imag_part: ?Channel = if (backend == .cpu) try Channel.init(fes, ndofs) else null;
        errdefer if (imag_part) |*channel| channel.deinit();
        setup_timer.print("stiffness operators");

        // Without constrained dofs a grid function's entries are its true dofs, so
        // nodal fields can be read and written directly.
        const nodal_gf = cm.CMFEM_GridFunction_New(fes) orelse return error.SetupFailed;
        defer cm.CMFEM_GridFunction_Delete(nodal_gf);
        const nodal = gridFunctionData(nodal_gf);

        // Project the physical coordinates of the nodes.
        const x_coord = try gpa.alloc(f64, ndofs);
        errdefer gpa.free(x_coord);
        const y_coord = try gpa.alloc(f64, ndofs);
        errdefer gpa.free(y_coord);
        const z_coord = try gpa.alloc(f64, ndofs);
        errdefer gpa.free(z_coord);
        cm.CMFEM_GridFunction_ProjectCoefficientFc(nodal_gf, x_coef);
        @memcpy(x_coord, nodal);
        cm.CMFEM_GridFunction_ProjectCoefficientFc(nodal_gf, y_coef);
        @memcpy(y_coord, nodal);
        cm.CMFEM_GridFunction_ProjectCoefficientFc(nodal_gf, z_coef);
        @memcpy(z_coord, nodal);

        // Sample the potential at the nodes. With the lumped mass this makes the
        // potential term diagonal, using the same quadrature as the mass itself.
        const potential = try gpa.alloc(f64, ndofs);
        errdefer gpa.free(potential);
        const absorption = try gpa.alloc(f64, ndofs);
        errdefer gpa.free(absorption);
        try sampleCrystalFields(potential, absorption, mean_free_path, mass, x_coord, y_coord, z_coord);
        // The strips lie in the vacuum, so their loss never overlaps the crystal's.
        for (absorption, x_coord) |*rate, x| rate.* += openEndRate(x);

        const prob = try gpa.alloc(f64, ndofs);
        errdefer gpa.free(prob);
        setup_timer.print("state storage");

        return .{
            .gpa = gpa,
            .mesh = mesh,
            .fec = fec,
            .fes = fes,
            .real_part = real_part,
            .imag_part = imag_part,
            .mass_diag = mass_diag,
            .mass = mass,
            .inv_mass = inv_mass,
            .potential = potential,
            .absorption = absorption,
            .x_coord = x_coord,
            .y_coord = y_coord,
            .z_coord = z_coord,
            .prob = prob,
            .io = io,
            .ndofs = ndofs,
        };
    }

    /// Releases the resources owned by the simulation.
    fn deinit(self: *Simulation) void {
        self.releaseGpu();
        self.gpa.free(self.grid_mass);
        self.gpa.free(self.grid_absorption);
        self.gpa.free(self.grid_potential);
        self.gpa.free(self.prob);
        self.releaseSetupData();
    }

    /// Frees the GPU kernels and vectors, whichever of them exist.
    fn releaseGpu(self: *Simulation) void {
        a.N_VKernelDestroy_Vulkan(self.density_kernel);
        a.N_VKernelDestroy_Vulkan(self.stage_kernel);
        a.N_VDestroy(self.gpu_density);
        for (self.gpu_stages) |stage| a.N_VDestroy(stage);
        a.N_VDestroy(self.gpu_weights);
        a.N_VDestroy(self.gpu_potential);
        self.density_kernel = null;
        self.stage_kernel = null;
        self.gpu_density = null;
        self.gpu_stages = @splat(null);
        self.gpu_weights = null;
        self.gpu_potential = null;
    }

    /// Frees the MFEM objects and MFEM-ordered fields, several gigabytes on the current mesh.
    /// After setup only the cpu backend still needs them.
    fn releaseSetupData(self: *Simulation) void {
        if (self.setup_released) return;
        self.setup_released = true;
        self.gpa.free(self.permutation);
        self.gpa.free(self.z_coord);
        self.gpa.free(self.y_coord);
        self.gpa.free(self.x_coord);
        self.gpa.free(self.absorption);
        self.gpa.free(self.potential);
        self.gpa.free(self.inv_mass);
        cm.CMFEM_Vector_Delete(self.mass_diag);
        if (self.imag_part) |*channel| channel.deinit();
        self.real_part.deinit();
        cm.CMFEM_FiniteElementSpace_Delete(self.fes);
        cm.CMFEM_H1FeCollection_Delete(self.fec);
        cm.CMFEM_Mesh_Delete(self.mesh);
    }

    /// Projects, normalizes, and copies the initial wave packet into ARKODE state.
    fn initializeState(self: *Simulation, sunvec_y: a.N_Vector) !void {
        const real_coef = cm.CMFEM_FunctionCoefficient_New(packetRealCallback, null) orelse return error.SetupFailed;
        defer cm.CMFEM_FunctionCoefficient_Delete(real_coef);
        const imag_coef = cm.CMFEM_FunctionCoefficient_New(packetImagCallback, null) orelse return error.SetupFailed;
        defer cm.CMFEM_FunctionCoefficient_Delete(imag_coef);
        const real_gf = cm.CMFEM_GridFunction_New(self.fes) orelse return error.SetupFailed;
        defer cm.CMFEM_GridFunction_Delete(real_gf);
        const imag_gf = cm.CMFEM_GridFunction_New(self.fes) orelse return error.SetupFailed;
        defer cm.CMFEM_GridFunction_Delete(imag_gf);

        // Project the analytic packet at the nodes.
        cm.CMFEM_GridFunction_ProjectCoefficientFc(real_gf, real_coef);
        cm.CMFEM_GridFunction_ProjectCoefficientFc(imag_gf, imag_coef);
        const real_values = gridFunctionData(real_gf);
        const imag_values = gridFunctionData(imag_gf);

        // Normalize with the same lumped mass used during evolution.
        var norm2: f64 = 0.0;
        for (self.mass, real_values, imag_values) |mass, re, im| {
            norm2 += mass * (re * re + im * im);
        }
        const scale = if (norm2 > 0.0) 1.0 / @sqrt(norm2) else 1.0;

        const y = self.hostState(sunvec_y);
        for (self.permutation, real_values, imag_values) |j, re, im| {
            y[j] = scale * re;
            y[self.ndofs + j] = scale * im;
        }
        if (self.backend == .gpu) a.N_VCopyToDevice_Vulkan(sunvec_y);
    }

    fn hostState(self: *Simulation, vector: a.N_Vector) []f64 {
        const ptr = if (self.backend == .gpu) a.N_VGetHostArrayPointer_Vulkan(vector) else a.N_VGetArrayPointer(vector);
        return ptr[0 .. 2 * self.ndofs];
    }

    /// Builds the grid-order fields and the chosen backend, and checks it against MFEM. With
    /// allow_fallback, a GPU that cannot be set up is replaced by the host stencil.
    fn configure(self: *Simulation, backend: Backend, allow_fallback: bool, sunctx: a.SUNContext) !void {
        self.backend = backend;
        self.grid = Grid.init();
        if (self.ndofs != Grid.count) return error.InvalidGrid;
        self.permutation = try self.gpa.alloc(usize, self.ndofs);
        self.grid_potential = try self.gpa.alloc(f64, self.ndofs);
        self.grid_absorption = try self.gpa.alloc(f64, self.ndofs);
        self.grid_mass = try self.gpa.alloc(f64, self.ndofs);
        const seen = try self.gpa.alloc(bool, self.ndofs);
        defer self.gpa.free(seen);
        @memset(seen, false);
        for (self.x_coord, self.y_coord, self.z_coord, 0..) |x, y, z, i| {
            const j = try self.grid.axisIndex(0, x) + Grid.n[0] * ((try self.grid.axisIndex(1, y)) + Grid.n[1] * (try self.grid.axisIndex(2, z)));
            if (seen[j]) return error.NonBijectivePermutation;
            seen[j] = true;
            self.permutation[i] = j;
            self.grid_potential[j] = self.potential[i];
            self.grid_absorption[j] = self.absorption[i];
            self.grid_mass[j] = self.mass[i];
        }
        var max_row_sum: f64 = 0;
        for (0..@as(usize, @intCast(fem_order))) |t| {
            var sum: f64 = 0;
            for (self.grid.coefficients[t * Grid.width ..][0..Grid.width]) |c| sum += c;
            max_row_sum = @max(max_row_sum, @abs(sum));
        }
        if (max_row_sum > 1e-8) return error.InvalidStencil;
        std.debug.print("    grid permutation is bijective; max stiffness row sum = {e:.3}\n", .{max_row_sum});
        if (backend == .gpu) {
            self.setupGpu(sunctx) catch |err| {
                if (!allow_fallback) {
                    std.debug.print("ERROR: Vulkan setup failed ({s}); try --backend=stencil\n", .{@errorName(err)});
                    return err;
                }
                std.debug.print("WARNING: Vulkan setup failed ({s}), using the CPU stencil instead\n", .{@errorName(err)});
                self.releaseGpu();
                // ARKODE refuses to allocate its vectors while the context remembers an error;
                // reading the error clears it.
                _ = SUNContext_GetLastError(sunctx);
                self.backend = .stencil;
            };
        }
        std.debug.print("    backend = {s}\n", .{@tagName(self.backend)});
        if (self.backend == .cpu) return;
        try self.checkOperator(sunctx);
    }

    /// Uploads the potential and stencil weights and creates the stage vectors and GPU kernels.
    fn setupGpu(self: *Simulation, sunctx: a.SUNContext) !void {
        self.gpu_potential = a.N_VNew_Vulkan(@intCast(2 * self.ndofs), sunctx) orelse return error.SetupFailed;
        self.gpu_weights = a.N_VNew_Vulkan(@intCast(self.grid.coefficients.len), sunctx) orelse return error.SetupFailed;
        for (&self.gpu_stages) |*stage| stage.* = a.N_VNew_Vulkan(@intCast(2 * self.ndofs), sunctx) orelse return error.SetupFailed;
        self.gpu_density = a.N_VNew_Vulkan(@intCast(self.ndofs), sunctx) orelse return error.SetupFailed;
        const fields = a.N_VGetHostArrayPointer_Vulkan(self.gpu_potential)[0 .. 2 * self.ndofs];
        @memcpy(fields[0..self.ndofs], self.grid_potential);
        @memcpy(fields[self.ndofs..], self.grid_absorption);
        for (a.N_VGetHostArrayPointer_Vulkan(self.gpu_weights), &self.grid.coefficients) |*weight, c| weight.* = 0.5 * c;
        a.N_VCopyToDevice_Vulkan(self.gpu_potential);
        a.N_VCopyToDevice_Vulkan(self.gpu_weights);
        const stage_bytes align(4) = @embedFile("hamiltonian").*;
        const density_bytes align(4) = @embedFile("density").*;
        self.stage_kernel = a.N_VKernelCreate_Vulkan(@ptrCast(&stage_bytes), stage_bytes.len / 4) orelse return error.SetupFailed;
        self.density_kernel = a.N_VKernelCreate_Vulkan(@ptrCast(&density_bytes), density_bytes.len / 4) orelse return error.SetupFailed;
    }

    /// Computes output = base + scale * (-i H input - W input). output may be base, but not input.
    fn applyGpu(self: *Simulation, input: a.N_Vector, base: a.N_Vector, scale: f64, output: a.N_Vector) !void {
        const Push = extern struct { elements_x: u32, ny: u32, nz: u32, padding: u32 = 0, scale: f64 };
        const push: Push = .{ .elements_x = box_elements[0], .ny = Grid.n[1], .nz = Grid.n[2], .scale = scale };
        var bindings = [_]a.N_Vector{ input, self.gpu_potential, self.gpu_weights, base, output };
        if (a.N_VKernelRun_Vulkan(self.stage_kernel, bindings.len, &bindings, &stage_groups, &push, @sizeOf(Push), 1 << 4) != 0) return error.KernelFailed;
    }

    /// Advances psi in place by one classical RK4 step of size h. The equation psi' = f(psi) is
    /// linear and does not depend on time, so the step can be written as
    /// psi + h f(psi + h/2 f(psi + h/3 f(psi + h/4 f(psi)))), one kernel run per level.
    fn stepGpu(self: *Simulation, h: f64, psi: a.N_Vector) !void {
        const stages = self.gpu_stages;
        try self.applyGpu(psi, psi, h / 4.0, stages[0]);
        try self.applyGpu(stages[0], psi, h / 3.0, stages[1]);
        try self.applyGpu(stages[1], psi, h / 2.0, stages[0]);
        try self.applyGpu(stages[0], psi, h, psi);
        self.rhs_evals += 4;
    }

    fn applyCpu(self: *Simulation, y: []const f64, f: []f64) void {
        if (self.backend == .stencil) self.applyStencil(y, f) else self.applyMfem(y, f);
    }

    fn applyStencil(self: *Simulation, y: []const f64, f: []f64) void {
        const re = y[0..self.ndofs];
        const im = y[self.ndofs..];
        const imag_parallel = self.grid.apply(self.io, 1, im, self.grid_potential, .{ .rate = self.grid_absorption, .state = re }, f[0..self.ndofs]);
        const real_parallel = self.grid.apply(self.io, -1, re, self.grid_potential, .{ .rate = self.grid_absorption, .state = im }, f[self.ndofs..]);
        if (!imag_parallel or !real_parallel) self.warnSerial();
    }

    fn applyMfem(self: *Simulation, y: []const f64, f: []f64) void {
        const re = y[0..self.ndofs];
        const im = y[self.ndofs..];
        if (self.imag_part) |*imag_part| {
            var group: std.Io.Group = .init;
            group.concurrent(self.io, applyMfemChannel, .{ self, imag_part, 1, im, f[0..self.ndofs] }) catch {
                self.warnSerial();
                self.applyMfemChannel(imag_part, 1, im, f[0..self.ndofs]);
            };
            self.applyMfemChannel(&self.real_part, -1, re, f[self.ndofs..]);
            // Every task has finished when await returns, even if it reports cancelation.
            group.await(self.io) catch {};
        } else {
            self.applyMfemChannel(&self.real_part, 1, im, f[0..self.ndofs]);
            self.applyMfemChannel(&self.real_part, -1, re, f[self.ndofs..]);
        }
        for (self.grid_absorption, re, im, f[0..self.ndofs], f[self.ndofs..]) |rate, y_re, y_im, *f_re, *f_im| {
            f_re.* -= rate * y_re;
            f_im.* -= rate * y_im;
        }
    }

    /// Computes output = sign * H input for one component of psi, in grid order.
    fn applyMfemChannel(self: *const Simulation, channel: *Channel, sign: f64, input: []const f64, output: []f64) void {
        for (self.permutation, 0..) |j, i| channel.state[i] = input[j];
        channel.applyStiffness();
        for (self.permutation, 0..) |j, i| output[j] = sign * self.hamiltonianEntry(i, channel.kinetic[i], input[j]);
    }

    /// Compares the GPU or host stencil with MFEM's collocated operator on a random vector.
    fn checkOperator(self: *Simulation, sunctx: a.SUNContext) !void {
        const len = 2 * self.ndofs;
        const input = (if (self.backend == .gpu) a.N_VNew_Vulkan(@intCast(len), sunctx) else a.N_VNew_Serial(@intCast(len), sunctx)) orelse return error.SetupFailed;
        defer a.N_VDestroy(input);
        const output = a.N_VClone(input) orelse return error.SetupFailed;
        defer a.N_VDestroy(output);
        const y = self.hostState(input);
        var seed: u64 = 0x9E3779B97F4A7C15;
        for (y) |*value| {
            seed = seed *% 6364136223846793005 +% 1442695040888963407;
            value.* = @as(f64, @floatFromInt(seed >> 11)) * 0x1p-53 - 0.5;
        }
        if (self.backend == .gpu) {
            // Update a copy of the input in place, as the last stage of a time step does.
            const scale = 0.25;
            const result = self.hostState(output);
            @memcpy(result, y);
            a.N_VCopyToDevice_Vulkan(input);
            a.N_VCopyToDevice_Vulkan(output);
            try self.applyGpu(input, output, scale, output);
            a.N_VCopyFromDevice_Vulkan(output);
            for (result, y) |*value, base| value.* = (value.* - base) / scale;
        } else {
            self.applyStencil(y, self.hostState(output));
        }
        const reference = try self.gpa.alloc(f64, y.len);
        defer self.gpa.free(reference);
        self.applyMfem(y, reference);
        var max_error: f64 = 0;
        var max_reference: f64 = 0;
        for (self.hostState(output), reference) |actual, expected| {
            max_error = @max(max_error, @abs(actual - expected));
            max_reference = @max(max_reference, @abs(expected));
        }
        const relative = max_error / max_reference;
        std.debug.print("    {s} / MFEM collocated operator relative error = {e:.3}\n", .{ @tagName(self.backend), relative });
        if (!(relative < 1e-10)) return error.OperatorMismatch;
    }

    /// Writes |psi|^2 into prob, in grid order, and returns the peak |psi|.
    fn updateProbabilityDensity(self: *Simulation, state: a.N_Vector) !f64 {
        if (self.backend == .gpu) {
            var bindings = [_]a.N_Vector{ state, self.gpu_density };
            const push = [_]u32{ Grid.n[0], Grid.n[1], Grid.n[2] };
            if (a.N_VKernelRun_Vulkan(self.density_kernel, 2, &bindings, &density_groups, &push, @sizeOf(@TypeOf(push)), 2) != 0) return error.KernelFailed;
            a.N_VCopyFromDevice_Vulkan(self.gpu_density);
            @memcpy(self.prob, a.N_VGetHostArrayPointer_Vulkan(self.gpu_density)[0..self.ndofs]);
        } else {
            const y = self.hostState(state);
            for (self.prob, y[0..self.ndofs], y[self.ndofs..]) |*prob, re, im| prob.* = sqr(re) + sqr(im);
        }
        var peak_prob: f64 = 0.0;
        for (self.prob) |prob| peak_prob = @max(peak_prob, prob);
        return @sqrt(peak_prob);
    }

    /// Computes norm, position moments, widths, and peak amplitude diagnostics.
    fn computeDiagnostics(self: *Simulation, state: a.N_Vector) !Diagnostics {
        const peak_amp = try self.updateProbabilityDensity(state);

        var norm: f64 = 0;
        var marginal: [3][Grid.max_n]f64 = @splat(@splat(0));
        var loss: [Grid.n[0]]f64 = @splat(0); // probability lost per unit time, by x
        var j: usize = 0;
        for (0..Grid.n[2]) |z| for (0..Grid.n[1]) |y| for (0..Grid.n[0]) |x| {
            const weighted = self.grid_mass[j] * self.prob[j];
            norm += weighted;
            marginal[0][x] += weighted;
            loss[x] += 2.0 * self.grid_absorption[j] * weighted;
            marginal[1][y] += weighted;
            marginal[2][z] += weighted;
            j += 1;
        };
        var means: [3]f64 = @splat(0);
        var widths: [3]f64 = @splat(0);
        if (norm > 0) {
            for (&marginal, 0..) |*axis, d| {
                var sine: f64 = 0;
                var cosine: f64 = 0;
                for (axis[0..Grid.n[d]], self.grid.coordinates[0..Grid.n[d]]) |weighted, x| {
                    sine += @sin(two_pi * x / domain[d]) * weighted;
                    cosine += @cos(two_pi * x / domain[d]) * weighted;
                }
                means[d] = circularMeanCoord(sine, cosine, domain[d]);
                var variance: f64 = 0;
                for (axis[0..Grid.n[d]], self.grid.coordinates[0..Grid.n[d]]) |weighted, x| variance += sqr(periodicOffset(x, means[d], domain[d])) * weighted;
                widths[d] = @sqrt(variance / norm);
            }
        }
        var in_crystal: f64 = 0;
        var beyond_crystal: f64 = 0;
        for (marginal[0][0..Grid.n[0]], self.grid.coordinates[0..Grid.n[0]]) |weighted, x| {
            if (x >= crystal_x_max) {
                beyond_crystal += weighted;
            } else if (x >= crystal_x_min) {
                in_crystal += weighted;
            }
        }
        var loss_rate: Losses = .{};
        for (loss, self.grid.coordinates[0..Grid.n[0]]) |rate, x| {
            if (x < open_end_width) {
                loss_rate.left_end += rate;
            } else if (x > domain_x - open_end_width) {
                loss_rate.right_end += rate;
            } else {
                loss_rate.crystal += rate;
            }
        }
        return .{ .loss_rate = loss_rate, .in_crystal = in_crystal, .beyond_crystal = beyond_crystal, .norm = norm, .x_mean = means[0], .y_mean = means[1], .z_mean = means[2], .sigma_x = widths[0], .sigma_y = widths[1], .sigma_z = widths[2], .peak_amp = peak_amp };
    }

    /// Returns entry i of H psi = M^-1 (0.5 K psi) + V psi, given (K psi)_i.
    inline fn hamiltonianEntry(self: *const Simulation, i: usize, kinetic: f64, psi: f64) f64 {
        return 0.5 * kinetic * self.inv_mass[i] + self.potential[i] * psi;
    }

    /// Reports once that no worker thread was available, so Hamiltonian work ran serially.
    fn warnSerial(self: *Simulation) void {
        if (self.warned_serial) return;
        self.warned_serial = true;
        std.debug.print("WARNING: no worker thread available, running Hamiltonian work serially (slower)\n", .{});
    }

    /// Applies the real operator H to a vector in grid order: MFEM's operator for the cpu
    /// backend, otherwise the host stencil, which checkOperator has matched to MFEM.
    fn applyRealHamiltonian(self: *Simulation, input: []const f64, output: []f64) void {
        if (self.backend == .cpu) {
            self.applyMfemChannel(&self.real_part, 1, input, output);
        } else if (!self.grid.apply(self.io, 1, input, self.grid_potential, null, output)) {
            self.warnSerial();
        }
    }

    /// Estimates the spectral radius of H by power iteration from below.
    fn estimateSpectralRadius(self: *Simulation) !f64 {
        const work = try self.gpa.alloc(f64, 2 * self.ndofs);
        defer self.gpa.free(work);
        const iterate = work[0..self.ndofs];
        const image = work[self.ndofs..];

        // Seed with pseudo-random signs so the fastest grid modes are present. The signs
        // are drawn in MFEM order, so every backend starts from the same vector.
        var seed: u64 = 0x9E3779B97F4A7C15;
        for (self.permutation) |j| {
            seed = seed *% 6364136223846793005 +% 1442695040888963407;
            iterate[j] = if (seed >> 63 == 0) 1.0 else -1.0;
        }

        // H is self-adjoint in the lumped-mass inner product, so |H v| / |v| in that
        // norm never exceeds the spectral radius and climbs toward it.
        var radius: f64 = 0.0;
        for (0..spectral_radius_iterations) |_| {
            self.applyRealHamiltonian(iterate, image);

            var norm2: f64 = 0.0;
            var image_norm2: f64 = 0.0;
            for (iterate, image, self.grid_mass) |value, h_value, mass| {
                norm2 += mass * value * value;
                image_norm2 += mass * h_value * h_value;
            }
            if (!(image_norm2 > 0.0) or !std.math.isFinite(image_norm2)) {
                std.debug.print("ERROR: spectral radius power iteration failed (|H v|^2 = {e})\n", .{image_norm2});
                return error.SetupFailed;
            }
            radius = @sqrt(image_norm2 / norm2);

            const scale = 1.0 / @sqrt(image_norm2);
            for (iterate, image) |*value, h_value| value.* = h_value * scale;
        }

        return radius;
    }

    /// Writes a closed periodic box and publishes a complete collection after each frame.
    /// The density comes from the last computeDiagnostics.
    fn save(self: *Simulation, step: usize, time: f64) !void {
        const density = try self.gpa.alloc(f32, (Grid.n[0] + 1) * (Grid.n[1] + 1) * (Grid.n[2] + 1));
        defer self.gpa.free(density);
        closePeriodicBox(density, self.prob);
        const arrays = [_]vtu.DataArray{.{ .name = "probability_density", .values = .{ .float32 = density } }};
        try std.Io.Dir.cwd().createDirPath(self.io, "schrodinger3d");
        var path_buffer: [128]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "schrodinger3d/frame{d:0>4}.vtr", .{step});
        var tmp_path_buffer: [128]u8 = undefined;
        const tmp_path = try std.fmt.bufPrint(&tmp_path_buffer, "{s}.tmp", .{path});
        // Write under a temporary name and rename, so a collection listing this frame
        // (including one left by an earlier run) never sees a partly written file.
        {
            errdefer std.Io.Dir.cwd().deleteFile(self.io, tmp_path) catch {};
            try vtu.writeVtr(self.gpa, self.io, tmp_path, .{ .x = self.grid.coordinates[0 .. Grid.n[0] + 1], .y = self.grid.coordinates[0 .. Grid.n[1] + 1], .z = self.grid.coordinates[0 .. Grid.n[2] + 1] }, &arrays, .rawbinary);
        }
        try std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), path, self.io);
        const pvd = try std.Io.Dir.cwd().createFile(self.io, "schrodinger3d/schrodinger3d.pvd.tmp", .{});
        defer pvd.close(self.io);
        var buffer: [16384]u8 = undefined;
        var writer = pvd.writerStreaming(self.io, &buffer);
        const w = &writer.interface;
        try w.writeAll("<?xml version=\"1.0\"?>\n<VTKFile type=\"Collection\" version=\"0.1\" byte_order=\"LittleEndian\">\n<Collection>\n");
        for (0..step + 1) |i| {
            const t = if (i == step) time else T0 + @as(f64, @floatFromInt(i)) * (Tf - T0) / Nt;
            try w.print("<DataSet timestep=\"{d}\" group=\"\" part=\"0\" file=\"frame{d:0>4}.vtr\"/>\n", .{ t, i });
        }
        try w.writeAll("</Collection>\n</VTKFile>\n");
        try w.flush();
        try std.Io.Dir.cwd().rename("schrodinger3d/schrodinger3d.pvd.tmp", std.Io.Dir.cwd(), "schrodinger3d/schrodinger3d.pvd", self.io);
    }
};

/// Copies a grid-order field onto the output points, repeating the periodic faces.
fn closePeriodicBox(out: []f32, field: []const f64) void {
    const n = Grid.n;
    var i: usize = 0;
    for (0..n[2] + 1) |z| for (0..n[1] + 1) |y| for (0..n[0] + 1) |x| {
        out[i] = @floatCast(field[x % n[0] + n[0] * (y % n[1] + n[1] * (z % n[2]))]);
        i += 1;
    };
}

/// ARKODE right-hand side callback for the split real/imaginary system on the CPU backends.
fn rhsCallback(_: a.sunrealtype, y: a.N_Vector, f: a.N_Vector, user_data: ?*anyopaque) callconv(.c) c_int {
    const simulation: *Simulation = @ptrCast(@alignCast(user_data orelse return -1));
    simulation.applyCpu(simulation.hostState(y), simulation.hostState(f));
    simulation.rhs_evals += 1;
    return 0;
}

/// ARKODE callback that takes a whole time step on the GPU.
fn stepCallback(_: a.sunrealtype, h: a.sunrealtype, y: a.N_Vector, user_data: ?*anyopaque) callconv(.c) c_int {
    const simulation: *Simulation = @ptrCast(@alignCast(user_data orelse return -1));
    simulation.stepGpu(h, y) catch return -1;
    return 0;
}

/// Prints selected final ARKODE solver counters.
fn printStepStats(arkode_mem: *anyopaque, rhs_evals: usize) void {
    var nsteps: c_long = 0;
    var nst_a: c_long = 0;

    _ = a.ARKodeGetNumSteps(arkode_mem, &nsteps);
    _ = a.ARKodeGetNumStepAttempts(arkode_mem, &nst_a);

    std.debug.print("\nFinal Solver Statistics:\n", .{});
    std.debug.print("    Internal solver steps = {}, (attempted = {})\n", .{ nsteps, nst_a });
    std.debug.print("    Total explicit RHS evals = {}\n", .{rhs_evals});
}

/// Reports whether `count` more threads can run at the same time.
fn canStartThreads(comptime count: usize) bool {
    const waiter = struct {
        fn run(release: *std.atomic.Value(bool)) void {
            while (!release.load(.acquire)) std.Thread.yield() catch {};
        }
    };
    var release = std.atomic.Value(bool).init(false);
    var threads: [count]std.Thread = undefined;
    var started: usize = 0;
    defer {
        release.store(true, .release);
        for (threads[0..started]) |thread| thread.join();
    }
    while (started < count) : (started += 1) {
        threads[started] = std.Thread.spawn(.{}, waiter.run, .{&release}) catch return false;
    }
    return true;
}

/// Creates an ARKODE state vector for the backend. SUNDIALS' threaded vectors do not check that
/// their threads start, and compute garbage if they do not, so use them only when threads are
/// available.
fn newState(backend: Backend, len: usize, sunctx: a.SUNContext) !a.N_Vector {
    if (backend == .gpu) return a.N_VNew_Vulkan(@intCast(len), sunctx) orelse error.SetupFailed;
    if (canStartThreads(vector_threads)) return a.N_VNew_Pthreads(@intCast(len), vector_threads, sunctx) orelse error.SetupFailed;
    std.debug.print("WARNING: cannot start {} threads, running vector operations serially (slower)\n", .{vector_threads});
    return a.N_VNew_Serial(@intCast(len), sunctx) orelse error.SetupFailed;
}

/// Returns the seconds elapsed since start.
fn elapsedSeconds(io: std.Io, start: std.Io.Timestamp) f64 {
    return @as(f64, @floatFromInt(start.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds())) / std.time.ns_per_s;
}

const usage = std.fmt.comptimePrint(
    \\usage: schrodinger [options]
    \\  --backend=gpu|stencil|cpu  Hamiltonian backend (default: gpu if Vulkan has fp64, else stencil)
    \\  --frames=N                 stop after N of the {d} output intervals
    \\  --mean-free-path=L         distance in angstrom over which absorption leaves 1/e of the electron
    \\                             (default: {d:.1}, from atomic hydrogen; inf turns absorption off)
    \\
, .{ Nt, atomic_mean_free_path / angstrom });

/// Runs the full 3D finite-element Schrödinger simulation.
pub fn main(init: std.process.Init) !void {
    const run_start = std.Io.Timestamp.now(init.io, .awake);

    // Parse arguments before the slow setup so mistakes are reported immediately.
    var requested_backend: ?Backend = null;
    var frames: usize = Nt;
    var mean_free_path: f64 = atomic_mean_free_path;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    for (args[@min(1, args.len)..]) |arg| {
        if (std.mem.eql(u8, arg, "--backend=cpu")) {
            requested_backend = .cpu;
        } else if (std.mem.eql(u8, arg, "--backend=gpu")) {
            requested_backend = .gpu;
        } else if (std.mem.eql(u8, arg, "--backend=stencil")) {
            requested_backend = .stencil;
        } else if (std.mem.startsWith(u8, arg, "--mean-free-path=")) {
            mean_free_path = angstrom * (std.fmt.parseFloat(f64, arg["--mean-free-path=".len..]) catch -1.0);
            if (!(mean_free_path > 0.0)) {
                std.debug.print("ERROR: --mean-free-path needs a positive number of angstrom, or inf\n{s}", .{usage});
                return error.InvalidArgument;
            }
        } else if (std.mem.startsWith(u8, arg, "--frames=")) {
            frames = std.fmt.parseInt(usize, arg["--frames=".len..], 10) catch Nt + 1;
            if (frames > Nt) {
                std.debug.print("ERROR: --frames needs a whole number from 0 to {d}\n{s}", .{ Nt, usage });
                return error.InvalidArgument;
            }
        } else {
            std.debug.print("ERROR: unknown argument '{s}'\n{s}", .{ arg, usage });
            return error.InvalidArgument;
        }
    }
    // Probe Vulkan only when it may be used. Without a double-precision device the host
    // stencil is the fastest backend.
    const preferred_backend: Backend = requested_backend orelse if (a.N_VSupportsDouble_Vulkan() != 0) .gpu else .stencil;
    if (requested_backend == Backend.gpu and a.N_VSupportsDouble_Vulkan() == 0) {
        std.debug.print("ERROR: --backend=gpu needs a Vulkan device with shaderFloat64; try --backend=stencil\n", .{});
        return error.InvalidArgument;
    }

    // SUNDIALS requires the context to outlive every vector, including the
    // simulation's, so create it first and free it last.
    var sunctx: a.SUNContext = null;
    if (a.SUNContext_Create(a.SUN_COMM_NULL, &sunctx) != 0) {
        std.debug.print("ERROR: SUNContext_Create failed\n", .{});
        return error.SetupFailed;
    }
    defer _ = a.SUNContext_Free(&sunctx);

    // Build FEM data structures and seed ARKODE's state vector.
    var simulation = try Simulation.init(init.io, init.gpa, preferred_backend, mean_free_path);
    defer simulation.deinit();
    try simulation.configure(preferred_backend, requested_backend == null, sunctx);
    const backend = simulation.backend;
    const sunvec_y = try newState(backend, 2 * simulation.ndofs, sunctx);
    defer a.N_VDestroy(sunvec_y);
    try simulation.initializeState(sunvec_y);

    // Size the fixed internal step from the fastest mode of the discrete Hamiltonian and the
    // strongest absorption.
    // The stiffest modes scale like 1/h^2, so the step follows the mesh automatically.
    const dTout = (Tf - T0) / @as(f64, @floatFromInt(Nt));
    const spectral_radius = try simulation.estimateSpectralRadius();
    const mesh_elements = cm.CMFEM_Mesh_GetNE(simulation.mesh);
    if (backend != .cpu) simulation.releaseSetupData();
    const max_absorption = std.mem.max(f64, simulation.grid_absorption);
    const internal_substeps = rk4Steps(dTout, spectral_radius, max_absorption, max_internal_substeps) orelse {
        std.debug.print("ERROR: spectral radius {e} and absorption rate {e} need more than {} substeps per output\n", .{ spectral_radius, max_absorption, max_internal_substeps });
        return error.SetupFailed;
    };
    const hfixed = dTout / @as(f64, @floatFromInt(internal_substeps));

    // Report the run configuration before configuring the time integrator.
    std.debug.print("\n3D Schrödinger FEM simulation in a {d:.2} x {d:.2} x {d:.2} box, periodic in y and z:\n", .{ domain_x, domain_y, domain_z });
    std.debug.print("    FE space = H1 order {}, nodes = {} x {} x {}, true dofs = {}, timesteps = {}\n", .{
        fem_order,
        Grid.n[0],
        Grid.n[1],
        Grid.n[2],
        simulation.ndofs,
        Nt,
    });
    std.debug.print("    mesh elements = {}\n", .{mesh_elements});
    std.debug.print("    packet radius = {d:.3} (x), {d:.3} (y, z), center = ({d:.3}, {d:.3}, {d:.3})\n", .{
        packet_radius_x,
        packet_radius_yz,
        packet_x0,
        packet_y0,
        packet_z0,
    });
    std.debug.print("    packet wavevector = ({d:.3}, {d:.3}, {d:.3})\n", .{
        packet_kx,
        packet_ky,
        packet_kz,
    });
    std.debug.print("    initial packet phase = exp(i k.x), continuum free-packet x velocity ~= {d:.3}\n", .{packet_group_velocity_x});
    std.debug.print("    crystal: simple cubic, {} x {} x {} hydrogen atoms, x = {d:.3} to {d:.3}\n", .{
        crystal_layers,
        box_cells[1],
        box_cells[2],
        crystal_x_min,
        crystal_x_max,
    });
    std.debug.print("    lattice constant = {d:.4} = {d:.2} Bohr radii = {d:.2} packet wavelengths\n", .{
        lattice_constant,
        lattice_constant / bohr_radius,
        lattice_constant * packet_wavenumber / two_pi,
    });
    std.debug.print("    atom: V(r) = -g (1/r + g) exp(-2 g r), g = {d:.3}, node value at nuclei = {e:.4}\n", .{
        potential_strength,
        nucleus_potential,
    });
    std.debug.print("    absorption: mean free path = {d:.2} angstrom, crystal depth = {d:.2} angstrom\n", .{
        mean_free_path / angstrom,
        (crystal_x_max - crystal_x_min) / angstrom,
    });
    std.debug.print("    x ends: open, absorbing strips {d:.2} wide\n", .{open_end_width});
    std.debug.print("    nodes per wavelength: incident packet = {d:.2}\n", .{packet_nodes_per_wavelength});
    if (stopBandInPacketSpectrum()) |band| {
        std.debug.print("    WARNING: element stop band at k = {d:.1} lies inside the packet spectrum [{d:.1}, {d:.1}], change elements_per_unit\n", .{
            band,
            packet_wavenumber - packet_wavenumber_halfwidth,
            packet_wavenumber + packet_wavenumber_halfwidth,
        });
    }
    if (packet_nodes_per_wavelength < min_nodes_per_wavelength) {
        std.debug.print("    WARNING: incident packet has fewer than {d:.1} nodes per wavelength, expect mesh artifacts\n", .{min_nodes_per_wavelength});
    }
    std.debug.print("    ARKODE method = explicit classical RK4 (ERK), spectral radius of H ~= {e:.4}\n", .{spectral_radius});
    std.debug.print("    internal fixed substeps per output step = {}, step = {e:.4}\n", .{ internal_substeps, hfixed });

    // Configure ARKODE for fixed-step explicit evolution. On the GPU it only runs the time loop:
    // its own RK4 combines the stages in separate vector operations, which take about as long as the
    // Hamiltonian. The CPU backends use ARKODE's RK4.
    const created = if (backend == .gpu)
        a.UserStepCreate(stepCallback, T0, sunvec_y, sunctx)
    else
        a.ARKStepCreate(rhsCallback, null, T0, sunvec_y, sunctx);
    var arkode_mem: ?*anyopaque = created orelse {
        std.debug.print("ERROR: creating the ARKODE integrator failed\n", .{});
        return error.SetupFailed;
    };
    defer a.ARKodeFree(&arkode_mem);

    if (a.ARKodeSetUserData(arkode_mem.?, &simulation) != 0) {
        std.debug.print("ERROR: ARKodeSetUserData failed\n", .{});
        return error.SetupFailed;
    }
    if (backend != .gpu and a.ARKStepSetTableNum(arkode_mem.?, arkode_dirk_none, a.ARKODE_KUTTA_RK4a_4_4) != 0) {
        std.debug.print("ERROR: ARKStepSetTableNum failed\n", .{});
        return error.SetupFailed;
    }
    if (a.ARKodeSetMaxNumSteps(arkode_mem.?, @intCast(2 * internal_substeps + 16)) != 0) {
        std.debug.print("ERROR: ARKodeSetMaxNumSteps failed\n", .{});
        return error.SetupFailed;
    }

    // Set the fixed internal step size.
    var tcur: f64 = T0;
    if (a.ARKodeSetFixedStep(arkode_mem.?, hfixed) != 0) {
        std.debug.print("ERROR: ARKodeSetFixedStep failed\n", .{});
        return error.SetupFailed;
    }

    if (a.ARKodeSetInterpolantType(arkode_mem.?, a.ARK_INTERP_NONE) != 0) {
        std.debug.print("ERROR: ARKodeSetInterpolantType failed\n", .{});
        return error.SetupFailed;
    }
    var diagnostics = try simulation.computeDiagnostics(sunvec_y);

    // Emit the initial diagnostics row and visualization frame.
    std.debug.print("\n step        t            norm         x_mean     y_mean     z_mean    sigma_x   sigma_y   sigma_z   peak|psi|\n", .{});
    std.debug.print("-----------------------------------------------------------------------------------------------------------------\n", .{});
    std.debug.print(" {:>4}  {d:.6}  {d:.10}  {d:.6}  {d:.6}  {d:.6}  {d:.6}  {d:.6}  {d:.6}  {d:.6}\n", .{
        0,
        tcur,
        diagnostics.norm,
        diagnostics.x_mean,
        diagnostics.y_mean,
        diagnostics.z_mean,
        diagnostics.sigma_x,
        diagnostics.sigma_y,
        diagnostics.sigma_z,
        diagnostics.peak_amp,
    });
    try simulation.save(0, tcur);

    var losses: Losses = .{};
    var stepping_seconds: f64 = 0;
    var diagnostic_seconds: f64 = 0;
    var saving_seconds: f64 = 0;
    // Advance one output interval at a time, saving diagnostics after each interval.
    for (1..frames + 1) |step| {
        // Computing each output time directly avoids accumulated rounding, and the stop
        // time makes ARKODE end exactly on it instead of stepping past and interpolating
        // back. ARKODE clears the stop time once reached, so it is set every interval.
        const previous_time = tcur;
        const previous_loss_rate = diagnostics.loss_rate;
        const tout = if (step == Nt) Tf else T0 + @as(f64, @floatFromInt(step)) * dTout;
        if (a.ARKodeSetStopTime(arkode_mem.?, tout) != 0) {
            std.debug.print("ERROR: ARKodeSetStopTime failed\n", .{});
            return error.EvolveFailed;
        }
        const step_start = std.Io.Timestamp.now(init.io, .awake);
        const ierr = a.ARKodeEvolve(arkode_mem.?, tout, sunvec_y, &tcur, a.ARK_NORMAL);
        if (ierr < 0) {
            std.debug.print("ERROR: ARKodeEvolve failed, ierr = {}\n", .{ierr});
            return error.EvolveFailed;
        }

        stepping_seconds += elapsedSeconds(init.io, step_start);
        const diagnostic_start = std.Io.Timestamp.now(init.io, .awake);
        diagnostics = try simulation.computeDiagnostics(sunvec_y);
        losses.accumulate(previous_loss_rate, diagnostics.loss_rate, previous_time, tcur);
        diagnostic_seconds += elapsedSeconds(init.io, diagnostic_start);
        std.debug.print(" {:>4}  {d:.6}  {d:.10}  {d:.6}  {d:.6}  {d:.6}  {d:.6}  {d:.6}  {d:.6}  {d:.6}\n", .{
            step,
            tcur,
            diagnostics.norm,
            diagnostics.x_mean,
            diagnostics.y_mean,
            diagnostics.z_mean,
            diagnostics.sigma_x,
            diagnostics.sigma_y,
            diagnostics.sigma_z,
            diagnostics.peak_amp,
        });

        // An explicit step beyond the stability limit shows up as a runaway norm. Absorption
        // can only lower it.
        if (!(diagnostics.norm < 1.5)) {
            std.debug.print("ERROR: norm exceeded 1.5, time integration is unstable\n", .{});
            return error.EvolveFailed;
        }

        const save_start = std.Io.Timestamp.now(init.io, .awake);
        try simulation.save(step, tcur);
        saving_seconds += elapsedSeconds(init.io, save_start);
    }

    std.debug.print("Timing: stepping {d:.3}s, diagnostics {d:.3}s, saving {d:.3}s, total {d:.3}s\n", .{ stepping_seconds, diagnostic_seconds, saving_seconds, elapsedSeconds(init.io, run_start) });
    // Close with final solver counters and packet diagnostics.
    std.debug.print("-----------------------------------------------------------------------------------------------------------------\n", .{});
    printStepStats(arkode_mem.?, simulation.rhs_evals);
    std.debug.print("    Expected steps = {} ({} outputs x {} substeps)\n", .{ frames * internal_substeps, frames, internal_substeps });
    std.debug.print("Wrote ParaView output under schrodinger3d/\n", .{});
    const before_crystal = diagnostics.norm - diagnostics.in_crystal - diagnostics.beyond_crystal;
    std.debug.print("Probability still in the box, before / inside / beyond the crystal: {d:.7} / {d:.7} / {d:.7}\n", .{
        before_crystal,
        diagnostics.in_crystal,
        diagnostics.beyond_crystal,
    });
    std.debug.print("Probability lost to the left end / crystal / right end: {d:.7} / {d:.7} / {d:.7}\n", .{
        losses.left_end,
        losses.crystal,
        losses.right_end,
    });
    std.debug.print("Lost to the ends at launch, before reaching the crystal: {d:.7}\n", .{losses.launch});
    std.debug.print("Reflected / through (in the box or gone): {d:.7} / {d:.7}\n", .{
        before_crystal + losses.left_end,
        diagnostics.beyond_crystal + losses.right_end,
    });
    // The losses are integrated from the output frames, the norm by the time integrator.
    std.debug.print("Unaccounted probability: {e:.2}\n", .{1.0 - diagnostics.norm - losses.total()});
    std.debug.print("Final packet center: ({d:.6}, {d:.6}, {d:.6}), norm = {d:.6}\n\n", .{
        diagnostics.x_mean,
        diagnostics.y_mean,
        diagnostics.z_mean,
        diagnostics.norm,
    });
}
