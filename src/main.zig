const std = @import("std");

const a = @import("arkode-zig");
const cm = @import("cmfem");

const Nt: usize = 100;
const T0: f64 = 0.0;
const Tf: f64 = 0.006;

// Classical RK4 is stable on a purely imaginary spectrum while |omega| * dt <= 2 * sqrt(2).
const rk4_imag_stability_limit: f64 = 2.0 * std.math.sqrt2;
const time_step_safety: f64 = 0.85;
const spectral_radius_iterations: usize = 40;
// ARKODE's "no implicit table" id, selecting a purely explicit method.
const arkode_dirk_none: c_int = -1;

// Order-4 elements need about 5 nodes per wavelength; lower orders need many more.
// Element size matters too: order-p elements have narrow stop bands at k * H = m * pi
// (m = 1 .. p-1, H = element width), so elements_per_axis must keep every m * pi / H
// outside the packet spectrum. For the current packet that rules out 14-19, 21-29 and
// 41-59 elements; startup prints a warning for those.
const fem_order: c_int = 4;
const elements_per_axis: usize = 40;
const base_uniform_refs: usize = 0;
const nodes_per_axis = @as(usize, @intCast(fem_order)) * (elements_per_axis << base_uniform_refs);
const min_nodes_per_wavelength: f64 = 5.0;

const domain_x: f64 = 1.0;
const domain_y: f64 = 1.0;
const domain_z: f64 = 1.0;
const two_pi: f64 = 2.0 * std.math.pi;
// Upper bound on fixed RK4 substeps per output interval, far above the 11 the current mesh needs.
const max_internal_substeps: f64 = 1.0e6;

const packet_radius: f64 = 0.1;
const packet_x0: f64 = 0.2;
const packet_y0: f64 = 0.5;
const packet_z0: f64 = 0.5;
const packet_mode_x: f64 = 25.0;
const packet_mode_y: f64 = 0.0;
const packet_mode_z: f64 = 0.0;
const packet_kx: f64 = two_pi * packet_mode_x;
const packet_ky: f64 = two_pi * packet_mode_y;
const packet_kz: f64 = two_pi * packet_mode_z;
const packet_group_velocity_x: f64 = packet_kx;
const packet_wavenumber = @sqrt(packet_kx * packet_kx + packet_ky * packet_ky + packet_kz * packet_kz);
// |psi|^2 of the packet is Gaussian in k with standard deviation 1 / (sqrt(2) * radius);
// four of those cover all but a negligible part of the spectrum.
const packet_wavenumber_halfwidth = 4.0 / (std.math.sqrt2 * packet_radius);

const potential_center_x: f64 = 0.5;
const potential_center_y: f64 = 0.5;
const potential_center_z: f64 = 0.5;
const potential_reference_radius: f64 = 0.25;
const potential_reference_abs: f64 = 5.0e2;
// Coulomb strength g of V(r) = -g / sqrt(r^2 + a^2), fixed by the unsoftened value
// -potential_reference_abs at potential_reference_radius. With hbar = m = 1 and unit
// charges, 1 / g is the Bohr radius in domain units.
const potential_strength = potential_reference_abs * potential_reference_radius;
const bohr_radius = 1.0 / potential_strength;
// Softening length a of the core. A nucleus is a point on this scale, so a is purely a
// numerical cutoff: about one node spacing is the sharpest core the mesh can represent.
// Scattering with momentum transfer q stays point-like while q * a is below about 0.3.
const potential_core_radius: f64 = 0.006;
const potential_core_radius2 = potential_core_radius * potential_core_radius;
const center_potential_abs = potential_strength / potential_core_radius;

// Mesh resolution of the incident packet and of the fastest oscillation inside the well.
const node_spacing = domain_x / @as(f64, @floatFromInt(nodes_per_axis));
const packet_nodes_per_wavelength = two_pi / (packet_wavenumber * node_spacing);
const core_wavenumber = @sqrt(packet_wavenumber * packet_wavenumber + 2.0 * center_potential_abs);
const core_nodes_per_wavelength = two_pi / (core_wavenumber * node_spacing);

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
, .{ elements_per_axis, elements_per_axis, elements_per_axis, domain_x, domain_y, domain_z });

const Diagnostics = struct {
    norm: f64,
    x_mean: f64,
    y_mean: f64,
    z_mean: f64,
    sigma_x: f64,
    sigma_y: f64,
    sigma_z: f64,
    peak_amp: f64,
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

/// Computes the squared minimum-image distance from a point to the potential center.
fn radius2FromPoint(x: ?*const cm.CMFEM_Vector) f64 {
    const xcoord = pointCoord(x, 0);
    const ycoord = pointCoord(x, 1);
    const zcoord = pointCoord(x, 2);
    return sqr(periodicOffset(xcoord, potential_center_x, domain_x)) +
        sqr(periodicOffset(ycoord, potential_center_y, domain_y)) +
        sqr(periodicOffset(zcoord, potential_center_z, domain_z));
}

/// Evaluates the attractive Coulomb potential with a softened core.
fn potentialAtPoint(x: ?*const cm.CMFEM_Vector) f64 {
    return -potential_strength / @sqrt(radius2FromPoint(x) + potential_core_radius2);
}

/// Returns the radius around the potential center inside which the local wavelength
/// has fewer than min_nodes_per_wavelength nodes (zero when the whole well is resolved).
fn underResolvedCoreRadius() f64 {
    const resolvable_wavenumber = two_pi / (min_nodes_per_wavelength * node_spacing);
    const excess = sqr(resolvable_wavenumber) - sqr(packet_wavenumber);
    if (excess <= 0.0) {
        return std.math.inf(f64);
    }

    // The local wavenumber is sqrt(k^2 + 2 g / sqrt(r^2 + a^2)).
    const soft_radius = 2.0 * potential_strength / excess;
    if (soft_radius <= potential_core_radius) {
        return 0.0;
    }
    return @sqrt(sqr(soft_radius) - potential_core_radius2);
}

/// Returns the first element stop band k = m * pi / H that falls inside the incident
/// packet's wavenumber range, or null when the spectrum avoids all of them.
fn stopBandInPacketSpectrum() ?f64 {
    const element_width = domain_x / @as(f64, @floatFromInt(elements_per_axis << base_uniform_refs));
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

/// Evaluates the real part of the initial Gaussian wave packet.
fn packetRealAtPoint(x: ?*const cm.CMFEM_Vector) f64 {
    const xcoord = pointCoord(x, 0);
    const ycoord = pointCoord(x, 1);
    const zcoord = pointCoord(x, 2);
    const r2 = sqr(periodicOffset(xcoord, packet_x0, domain_x)) +
        sqr(periodicOffset(ycoord, packet_y0, domain_y)) +
        sqr(periodicOffset(zcoord, packet_z0, domain_z));
    const envelope = @exp(-r2 / (2.0 * packet_radius * packet_radius));
    const phase = packet_kx * xcoord + packet_ky * ycoord + packet_kz * zcoord;
    return envelope * @cos(phase);
}

/// Evaluates the imaginary part of the initial Gaussian wave packet.
fn packetImagAtPoint(x: ?*const cm.CMFEM_Vector) f64 {
    const xcoord = pointCoord(x, 0);
    const ycoord = pointCoord(x, 1);
    const zcoord = pointCoord(x, 2);
    const r2 = sqr(periodicOffset(xcoord, packet_x0, domain_x)) +
        sqr(periodicOffset(ycoord, packet_y0, domain_y)) +
        sqr(periodicOffset(zcoord, packet_z0, domain_z));
    const envelope = @exp(-r2 / (2.0 * packet_radius * packet_radius));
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

/// C callback that exposes the potential to MFEM.
fn potentialCallback(x: ?*const cm.CMFEM_Vector, context: ?*anyopaque) callconv(.c) f64 {
    _ = context;
    return potentialAtPoint(x);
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
    cm.CMFEM_BilinearForm_AddDomainIntegratorDi(form);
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
    imag_part: Channel,
    mass_diag: *cm.CMFEM_Vector,
    mass: []f64,
    inv_mass: []f64,
    potential: []f64,
    x_coord: []f64,
    y_coord: []f64,
    z_coord: []f64,
    prob_gf: *cm.CMFEM_GridFunction,
    prob: []f64,
    io: std.Io,
    paraview: *cm.CMFEM_ParaViewDataCollection,
    warned_serial: bool = false,
    ndofs: usize,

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
    fn init(io: std.Io, gpa: std.mem.Allocator) !Simulation {
        std.debug.print("\n3D Schrödinger FEM setup:\n", .{});
        var setup_timer = SetupTimer.init(io);

        // Build the base structured mesh.
        var mesh = cm.CMFEM_Mesh_New() orelse return error.SetupFailed;
        errdefer cm.CMFEM_Mesh_Delete(mesh);
        cm.CMFEM_Mesh_Load(mesh, inline_mesh, 1, 0, 0);

        for (0..base_uniform_refs) |_| {
            cm.CMFEM_Mesh_UniformRefinement(mesh);
        }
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
        const potential_coef = cm.CMFEM_FunctionCoefficient_New(potentialCallback, null) orelse return error.SetupFailed;
        defer cm.CMFEM_FunctionCoefficient_Delete(potential_coef);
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

        // Assemble the time-independent kinetic operator, once per thread.
        var real_part = try Channel.init(fes, ndofs);
        errdefer real_part.deinit();
        var imag_part = try Channel.init(fes, ndofs);
        errdefer imag_part.deinit();
        setup_timer.print("stiffness operators");

        // Without constrained dofs a grid function's entries are its true dofs, so
        // nodal fields can be read and written directly.
        const nodal_gf = cm.CMFEM_GridFunction_New(fes) orelse return error.SetupFailed;
        defer cm.CMFEM_GridFunction_Delete(nodal_gf);
        const nodal = gridFunctionData(nodal_gf);

        // Sample the potential at the nodes. With the lumped mass this makes the
        // potential term diagonal, using the same quadrature as the mass itself.
        const potential = try gpa.alloc(f64, ndofs);
        errdefer gpa.free(potential);
        cm.CMFEM_GridFunction_ProjectCoefficientFc(nodal_gf, potential_coef);
        @memcpy(potential, nodal);

        // Project physical coordinates once for the diagnostics.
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

        const prob_gf = cm.CMFEM_GridFunction_New(fes) orelse return error.SetupFailed;
        errdefer cm.CMFEM_GridFunction_Delete(prob_gf);
        setup_timer.print("state storage");

        // Only the probability density is written; psi itself and the static
        // potential would triple the size of every frame.
        // One level of detail per polynomial degree writes each element's nodes exactly once.
        const paraview = cm.CMFEM_ParaViewDataCollection_New("schrodinger3d", mesh) orelse return error.SetupFailed;
        errdefer cm.CMFEM_ParaViewDataCollection_Delete(paraview);
        cm.CMFEM_ParaViewDataCollection_SetLevelsOfDetail(paraview, fem_order);
        cm.CMFEM_ParaViewDataCollection_SetDataFormatBinary(paraview);
        cm.CMFEM_ParaViewDataCollection_SetHighOrderOutput(paraview, 1);
        cm.CMFEM_ParaViewDataCollection_RegisterFieldGf(paraview, "probability_density", prob_gf);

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
            .x_coord = x_coord,
            .y_coord = y_coord,
            .z_coord = z_coord,
            .prob_gf = prob_gf,
            .prob = gridFunctionData(prob_gf),
            .paraview = paraview,
            .io = io,
            .ndofs = ndofs,
        };
    }

    /// Releases the MFEM and output resources owned by the simulation.
    fn deinit(self: *Simulation) void {
        cm.CMFEM_ParaViewDataCollection_Delete(self.paraview);
        cm.CMFEM_GridFunction_Delete(self.prob_gf);
        self.gpa.free(self.z_coord);
        self.gpa.free(self.y_coord);
        self.gpa.free(self.x_coord);
        self.gpa.free(self.potential);
        self.gpa.free(self.inv_mass);
        cm.CMFEM_Vector_Delete(self.mass_diag);
        self.imag_part.deinit();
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

        // Pack into SUNDIALS complex storage.
        const y = a.N_VGetCVec(sunvec_y).data[0..self.ndofs];
        for (y, real_values, imag_values) |*entry, re, im| {
            entry.* = a.Complex.init(scale * re, scale * im);
        }
    }

    /// Writes |psi|^2 into the output field and returns the peak |psi|.
    fn updateProbabilityDensity(self: *Simulation, y: []const a.Complex) f64 {
        var peak_prob: f64 = 0.0;
        for (self.prob, y) |*prob, entry| {
            prob.* = entry.re * entry.re + entry.im * entry.im;
            peak_prob = @max(peak_prob, prob.*);
        }
        return @sqrt(peak_prob);
    }

    /// Computes norm, position moments, widths, and peak amplitude diagnostics.
    fn computeDiagnostics(self: *Simulation, cvec: *const a.CVec) Diagnostics {
        const y = cvec.data[0..self.ndofs];
        const peak_amp = self.updateProbabilityDensity(y);

        var norm: f64 = 0.0;
        var sum_x_sin: f64 = 0.0;
        var sum_x_cos: f64 = 0.0;
        var sum_y_sin: f64 = 0.0;
        var sum_y_cos: f64 = 0.0;
        var sum_z_sin: f64 = 0.0;
        var sum_z_cos: f64 = 0.0;

        // Accumulate lumped-mass weighted circular coordinate moments.
        for (self.mass, self.prob, self.x_coord, self.y_coord, self.z_coord) |mass, prob, x, y_coord, z| {
            const weighted_prob = mass * prob;
            norm += weighted_prob;
            const x_angle = two_pi * x / domain_x;
            const y_angle = two_pi * y_coord / domain_y;
            const z_angle = two_pi * z / domain_z;
            sum_x_sin += @sin(x_angle) * weighted_prob;
            sum_x_cos += @cos(x_angle) * weighted_prob;
            sum_y_sin += @sin(y_angle) * weighted_prob;
            sum_y_cos += @cos(y_angle) * weighted_prob;
            sum_z_sin += @sin(z_angle) * weighted_prob;
            sum_z_cos += @cos(z_angle) * weighted_prob;
        }

        if (norm <= 0.0) {
            return .{
                .norm = 0.0,
                .x_mean = 0.0,
                .y_mean = 0.0,
                .z_mean = 0.0,
                .sigma_x = 0.0,
                .sigma_y = 0.0,
                .sigma_z = 0.0,
                .peak_amp = peak_amp,
            };
        }

        const x_mean = circularMeanCoord(sum_x_sin, sum_x_cos, domain_x);
        const y_mean = circularMeanCoord(sum_y_sin, sum_y_cos, domain_y);
        const z_mean = circularMeanCoord(sum_z_sin, sum_z_cos, domain_z);

        var sum_dx2: f64 = 0.0;
        var sum_dy2: f64 = 0.0;
        var sum_dz2: f64 = 0.0;
        for (self.mass, self.prob, self.x_coord, self.y_coord, self.z_coord) |mass, prob, x, y_coord, z| {
            const weighted_prob = mass * prob;
            sum_dx2 += sqr(periodicOffset(x, x_mean, domain_x)) * weighted_prob;
            sum_dy2 += sqr(periodicOffset(y_coord, y_mean, domain_y)) * weighted_prob;
            sum_dz2 += sqr(periodicOffset(z, z_mean, domain_z)) * weighted_prob;
        }

        return .{
            .norm = norm,
            .x_mean = x_mean,
            .y_mean = y_mean,
            .z_mean = z_mean,
            .sigma_x = @sqrt(sum_dx2 / norm),
            .sigma_y = @sqrt(sum_dy2 / norm),
            .sigma_z = @sqrt(sum_dz2 / norm),
            .peak_amp = peak_amp,
        };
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

    /// Applies the real operator H in MFEM order for spectral-radius estimation.
    fn applyRealHamiltonian(self: *Simulation, input: []const f64, output: []f64) void {
        const channel = &self.real_part;
        @memcpy(channel.state, input);
        channel.applyStiffness();
        for (input, channel.kinetic, output, 0..) |value, kinetic, *h_value, i| {
            h_value.* = self.hamiltonianEntry(i, kinetic, value);
        }
    }

    /// Estimates the spectral radius of H by power iteration from below.
    fn estimateSpectralRadius(self: *Simulation) !f64 {
        const work = try self.gpa.alloc(f64, 2 * self.ndofs);
        defer self.gpa.free(work);
        const iterate = work[0..self.ndofs];
        const image = work[self.ndofs..];

        // Seed with pseudo-random signs so the fastest grid modes are present.
        var seed: u64 = 0x9E3779B97F4A7C15;
        for (iterate) |*value| {
            seed = seed *% 6364136223846793005 +% 1442695040888963407;
            value.* = if (seed >> 63 == 0) 1.0 else -1.0;
        }

        // H is self-adjoint in the lumped-mass inner product, so |H v| / |v| in that
        // norm never exceeds the spectral radius and climbs toward it.
        var radius: f64 = 0.0;
        for (0..spectral_radius_iterations) |_| {
            self.applyRealHamiltonian(iterate, image);

            var norm2: f64 = 0.0;
            var image_norm2: f64 = 0.0;
            for (iterate, image, self.mass) |value, h_value, mass| {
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

    /// Saves the currently registered grid functions at one output step.
    fn save(self: *Simulation, step: usize, time: f64) void {
        cm.CMFEM_ParaViewDataCollection_SetCycle(self.paraview, @intCast(step));
        cm.CMFEM_ParaViewDataCollection_SetTime(self.paraview, time);
        cm.CMFEM_ParaViewDataCollection_Save(self.paraview);
    }
};

/// ARKODE RHS callback for the split real/imaginary Schrödinger system.
export fn Rhs(
    tn: a.sunrealtype,
    sunvec_y: a.N_Vector,
    sunvec_f: a.N_Vector,
    user_data: ?*anyopaque,
) c_int {
    _ = tn;
    const simulation: *Simulation = @ptrCast(@alignCast(user_data orelse return -1));
    const y = a.N_VGetCVec(sunvec_y).data[0..simulation.ndofs];
    const f = a.N_VGetCVec(sunvec_f).data[0..simulation.ndofs];

    for (simulation.real_part.state, simulation.imag_part.state, y) |*real, *imag, value| {
        real.* = value.re;
        imag.* = value.im;
    }
    var group: std.Io.Group = .init;
    group.concurrent(simulation.io, Simulation.Channel.applyStiffness, .{&simulation.imag_part}) catch {
        simulation.warnSerial();
        simulation.imag_part.applyStiffness();
    };
    simulation.real_part.applyStiffness();
    // Every task has finished when await returns, even if it reports cancelation.
    group.await(simulation.io) catch {};

    // d(real(psi))/dt = H imag(psi), d(imag(psi))/dt = -H real(psi).
    const kinetic_imag = simulation.imag_part.kinetic;
    const kinetic_real = simulation.real_part.kinetic;
    for (f, y, kinetic_imag, kinetic_real, 0..) |*out, psi, k_imag, k_real, i| {
        out.* = a.Complex.init(
            simulation.hamiltonianEntry(i, k_imag, psi.im),
            -simulation.hamiltonianEntry(i, k_real, psi.re),
        );
    }

    return 0;
}

/// Prints selected final ARKODE solver counters.
fn ARKStepStats(arkode_mem: *anyopaque) void {
    var nsteps: c_long = 0;
    var nst_a: c_long = 0;
    var nfe: c_long = 0;

    _ = a.ARKodeGetNumSteps(arkode_mem, &nsteps);
    _ = a.ARKodeGetNumStepAttempts(arkode_mem, &nst_a);
    _ = a.ARKodeGetNumRhsEvals(arkode_mem, 0, &nfe);

    std.debug.print("\nFinal Solver Statistics:\n", .{});
    std.debug.print("    Internal solver steps = {}, (attempted = {})\n", .{ nsteps, nst_a });
    std.debug.print("    Total explicit RHS evals = {}\n", .{nfe});
}

/// Returns the seconds elapsed since start.
fn elapsedSeconds(io: std.Io, start: std.Io.Timestamp) f64 {
    return @as(f64, @floatFromInt(start.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds())) / std.time.ns_per_s;
}

const usage = std.fmt.comptimePrint(
    \\usage: schrodinger [options]
    \\  --frames=N                 stop after N of the {d} output intervals
    \\
, .{Nt});

/// Runs the full 3D finite-element Schrödinger simulation.
pub fn main(init: std.process.Init) !void {
    const run_start = std.Io.Timestamp.now(init.io, .awake);

    // Parse arguments before the slow setup so mistakes are reported immediately.
    var frames: usize = Nt;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    for (args[@min(1, args.len)..]) |arg| {
        if (std.mem.startsWith(u8, arg, "--frames=")) {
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

    // Build FEM data structures and seed ARKODE's state vector.
    var simulation = try Simulation.init(init.io, init.gpa);
    defer simulation.deinit();

    var sunctx: a.SUNContext = null;
    if (a.SUNContext_Create(a.SUN_COMM_NULL, &sunctx) != 0) {
        std.debug.print("ERROR: SUNContext_Create failed\n", .{});
        return error.SetupFailed;
    }
    defer _ = a.SUNContext_Free(&sunctx);

    const sunvec_y = try a.N_VNew_Complex(@intCast(simulation.ndofs), sunctx);
    defer a.N_VDestroy_Complex(sunvec_y);
    try simulation.initializeState(sunvec_y);

    // Size the fixed internal step from the fastest mode of the discrete Hamiltonian.
    // The stiffest modes scale like 1/h^2, so the step follows the mesh automatically.
    const dTout = (Tf - T0) / @as(f64, @floatFromInt(Nt));
    const spectral_radius = try simulation.estimateSpectralRadius();
    const stable_step = time_step_safety * rk4_imag_stability_limit / spectral_radius;
    const substeps_needed = @ceil(dTout / stable_step);
    if (!(substeps_needed <= max_internal_substeps)) {
        std.debug.print("ERROR: spectral radius {e} needs {e} substeps per output, more than {e}\n", .{ spectral_radius, substeps_needed, max_internal_substeps });
        return error.SetupFailed;
    }
    const internal_substeps = @max(1, @as(usize, @intFromFloat(substeps_needed)));
    const hfixed = dTout / @as(f64, @floatFromInt(internal_substeps));

    // Report the run configuration before configuring the time integrator.
    std.debug.print("\n3D Schrödinger FEM simulation on a unit cube:\n", .{});
    std.debug.print("    FE space = H1 order {}, nodes per axis = {}, true dofs = {}, timesteps = {}\n", .{
        fem_order,
        nodes_per_axis,
        simulation.ndofs,
        Nt,
    });
    std.debug.print("    mesh elements = {}\n", .{cm.CMFEM_Mesh_GetNE(simulation.mesh)});
    std.debug.print("    packet radius = {d:.3}, center = ({d:.3}, {d:.3}, {d:.3})\n", .{
        packet_radius,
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
    std.debug.print("    potential: V(x,y,z) = -g/sqrt(r^2 + a^2), center = ({d:.3}, {d:.3}, {d:.3})\n", .{
        potential_center_x,
        potential_center_y,
        potential_center_z,
    });
    std.debug.print("    g = {e:.6}, a = {e:.6}, V(r=0.25) = {e:.6}, V(r=0) = {e:.6}\n", .{
        potential_strength,
        potential_core_radius,
        -potential_strength / @sqrt(potential_reference_radius * potential_reference_radius + potential_core_radius2),
        -center_potential_abs,
    });
    std.debug.print("    Bohr radius 1/g = {e:.3}, softening a = {d:.2} node spacings\n", .{
        bohr_radius,
        potential_core_radius / node_spacing,
    });
    std.debug.print("    nodes per wavelength: incident packet = {d:.2}, potential center = {d:.2}\n", .{
        packet_nodes_per_wavelength,
        core_nodes_per_wavelength,
    });
    if (stopBandInPacketSpectrum()) |band| {
        std.debug.print("    WARNING: element stop band at k = {d:.1} lies inside the packet spectrum [{d:.1}, {d:.1}], change elements_per_axis\n", .{
            band,
            packet_wavenumber - packet_wavenumber_halfwidth,
            packet_wavenumber + packet_wavenumber_halfwidth,
        });
    }
    if (packet_nodes_per_wavelength < min_nodes_per_wavelength) {
        std.debug.print("    WARNING: incident packet has fewer than {d:.1} nodes per wavelength, expect mesh artifacts\n", .{min_nodes_per_wavelength});
    } else if (core_nodes_per_wavelength < min_nodes_per_wavelength) {
        // Only a small ball around the nucleus is affected, which limits the damage to large deflections.
        std.debug.print("    note: fewer than {d:.1} nodes per wavelength within r < {d:.4} of the potential center, wide-angle scattering is approximate\n", .{
            min_nodes_per_wavelength,
            underResolvedCoreRadius(),
        });
    }
    std.debug.print("    ARKODE method = explicit classical RK4 (ERK), spectral radius of H ~= {e:.4}\n", .{spectral_radius});
    std.debug.print("    internal fixed substeps per output step = {}, step = {e:.4}\n", .{ internal_substeps, hfixed });

    // Configure ARKODE for fixed-step explicit evolution.
    var arkode_mem: ?*anyopaque = a.ARKStepCreate(Rhs, null, T0, sunvec_y, sunctx) orelse {
        std.debug.print("ERROR: ARKStepCreate failed\n", .{});
        return error.SetupFailed;
    };
    defer a.ARKodeFree(&arkode_mem);

    if (a.ARKodeSetUserData(arkode_mem.?, &simulation) != 0) {
        std.debug.print("ERROR: ARKodeSetUserData failed\n", .{});
        return error.SetupFailed;
    }
    if (a.ARKStepSetTableNum(arkode_mem.?, arkode_dirk_none, a.ARKODE_KUTTA_RK4a_4_4) != 0) {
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

    const y = a.N_VGetCVec(sunvec_y);
    var diagnostics = simulation.computeDiagnostics(y);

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
    simulation.save(0, tcur);

    var stepping_seconds: f64 = 0;
    var diagnostic_seconds: f64 = 0;
    var saving_seconds: f64 = 0;
    // Advance one output interval at a time, saving diagnostics after each interval.
    for (1..frames + 1) |step| {
        // Computing each output time directly avoids accumulated rounding, and the stop
        // time makes ARKODE end exactly on it instead of stepping past and interpolating
        // back. ARKODE clears the stop time once reached, so it is set every interval.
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
        diagnostics = simulation.computeDiagnostics(y);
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

        // An explicit step beyond the stability limit shows up as a runaway norm.
        if (!(@abs(diagnostics.norm - 1.0) < 0.5)) {
            std.debug.print("ERROR: norm left [0.5, 1.5], time integration is unstable\n", .{});
            return error.EvolveFailed;
        }

        const save_start = std.Io.Timestamp.now(init.io, .awake);
        simulation.save(step, tcur);
        saving_seconds += elapsedSeconds(init.io, save_start);
    }

    std.debug.print("Timing: stepping {d:.3}s, diagnostics {d:.3}s, saving {d:.3}s, total {d:.3}s\n", .{ stepping_seconds, diagnostic_seconds, saving_seconds, elapsedSeconds(init.io, run_start) });
    // Close with final solver counters and packet diagnostics.
    std.debug.print("-----------------------------------------------------------------------------------------------------------------\n", .{});
    ARKStepStats(arkode_mem.?);
    std.debug.print("    Expected steps = {} ({} outputs x {} substeps)\n", .{ frames * internal_substeps, frames, internal_substeps });
    std.debug.print("Wrote ParaView output under schrodinger3d/\n", .{});
    std.debug.print("Final packet center: ({d:.6}, {d:.6}, {d:.6}), norm = {d:.6}\n\n", .{
        diagnostics.x_mean,
        diagnostics.y_mean,
        diagnostics.z_mean,
        diagnostics.norm,
    });
}
