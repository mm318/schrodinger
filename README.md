# Schrodinger

3D time-dependent Schrödinger simulation on a unit cube with a Gaussian wave packet scattering off a central attractive Coulomb potential (an electron passing a proton).

![3D Simulation Demo](doc/demo3d.webp)


### Program Details

- Evolves a complex wave function `psi(x, y, z, t)` with an order-4 `H1` finite-element discretization built on MFEM (row-sum lumped mass, matrix-free partial-assembly stiffness).
- Uses a structured `40 × 40 × 40` hexahedral grid (64,000 cubic elements, 160 nodes per axis, 4,096,000 unknowns) on `[0, 1]^3`, about 6.4 nodes per packet wavelength.
- Identifies opposite cube faces periodically in the `x`, `y`, and `z` directions.
- Uniform refinement of the base grid is disabled in the current configuration (`base_uniform_refs = 0`).
- Uses an initial Gaussian packet near `(0.2, 0.5, 0.5)` traveling in the positive `x` direction.
- Uses a soft-core Coulomb potential `V(r) = -g / sqrt(r^2 + a^2)` centered at `(0.5, 0.5, 0.5)`, with `r` the minimum-image distance.
- The strength is `g = 125` (`V(r = 0.25) ≈ -5.0e2`). With `hbar = m = 1` and unit charges the Bohr radius is `1 / g = 0.008`, so the box is about 66 Å wide and the packet is a 21 eV electron.
- The softening length `a = 0.006` (about one node spacing) is a numerical cutoff standing in for a point nucleus. Probability scattered into angle `θ` from the incident direction matches a point nucleus within about 16% up to `θ ≈ 18°`; beyond that it is increasingly under-estimated (about 40% of the true value at 60°, about 10% straight back).
- Integrates in time with SUNDIALS ARKODE (explicit classical RK4, fixed step sized from the estimated spectral radius of the discrete Hamiltonian).
- Writes ParaView output under `schrodinger3d/` using MFEM's `ParaViewDataCollection`.


## Build

### Requirements

- Zig 0.17.1
- Slang's `slangc` shader compiler on `PATH` (used by Kompute)
- Vulkan development headers and loader (used by Kompute)

### Instructions

```bash
zig build -Doptimize=fast
```

Binary output:

- `zig-out/bin/schrodinger`


## Run

```bash
zig build -Doptimize=fast run
```

Run output includes:

- console diagnostics (norm, packet center, widths, peak amplitude)
- `schrodinger3d/`, holding the probability density for 101 frames

Open `schrodinger3d/schrodinger3d.pvd` in ParaView to view the time sequence.

A full run writes about 37 GB (101 frames of about 370 MB each) to `schrodinger3d/` under the directory the program runs from, overwriting frames from any earlier run there. Check free disk space first, and to keep earlier results, run `zig-out/bin/schrodinger` from a different directory.
