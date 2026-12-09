# Schrodinger

3D time-dependent Schrödinger simulation on a unit cube with a Gaussian wave packet scattering off
a central attractive Coulomb potential (an electron passing a proton).

![3D Simulation Demo](doc/demo3d.webp)


### Program Details

- Evolves a complex wave function `psi(x, y, z, t)` with an order-4 `H1` finite-element
  discretization built on MFEM (Gauss–Lobatto lumped mass and collocated stiffness).
- Uses a structured `40 × 40 × 40` hexahedral grid (64,000 cubic elements, 160 nodes per axis,
  4,096,000 unknowns) on `[0, 1]^3`, about 6.4 nodes per packet wavelength.
- Identifies opposite cube faces periodically in the `x`, `y`, and `z` directions.
- Uniform refinement of the base grid is disabled in the current configuration
  (`base_uniform_refs = 0`).
- Uses an initial Gaussian packet near `(0.2, 0.5, 0.5)` traveling in the positive `x` direction.
- Uses a soft-core Coulomb potential `V(r) = -g / sqrt(r^2 + a^2)` centered at `(0.5, 0.5, 0.5)`,
  with `r` the minimum-image distance.
- The strength is `g = 125` (`V(r = 0.25) ≈ -5.0e2`). With `hbar = m = 1` and unit charges the
  Bohr radius is `1 / g = 0.008`, so the box is about 66 Å wide and the packet is a 21 eV electron.
- The softening length `a = 0.006` (about one node spacing) is a numerical cutoff standing in for a
  point nucleus. Probability scattered into angle `θ` from the incident direction matches a point
  nucleus within about 16% up to `θ ≈ 18°`; beyond that it is increasingly under-estimated (about
  40% of the true value at 60°, about 10% straight back).
- Integrates in time with SUNDIALS ARKODE (explicit classical RK4, fixed step sized from the
  estimated spectral radius of the discrete Hamiltonian).
- Applies the Hamiltonian as one double-precision Vulkan stencil dispatch; ARKODE stage vectors
  stay on the GPU.
- Checks the GPU shader or host stencil against MFEM's collocated partial-assembly operator on a
  random vector at startup (relative tolerance `1e-10`).
- Writes raw appended Float32 rectilinear `.vtr` files using `vtu-writer`, with periodic faces
  duplicated at 1.0. The `.pvd` collection is atomically updated after every frame.


## Build

### Requirements

- Zig 0.17.1
- Slang's `slangc` shader compiler on `PATH` at build time; not required at runtime
- Vulkan development headers and loader, with `shaderFloat64` for the GPU backend
- zlib is built automatically from `vtu-writer`'s pinned Zig package dependency

### Instructions

```bash
zig build -Doptimize=fast
```

Binary output:

- `zig-out/bin/schrodinger`


## Run

```bash
zig build -Doptimize=fast run
# With options after --:
zig build -Doptimize=fast run -- --frames=10
```

Options:

- `--backend=gpu`: Vulkan stencil; the default when the device supports double precision.
- `--backend=stencil`: the same stencil on the CPU; the default otherwise. It is also about
  twice as fast as `gpu` when the only Vulkan device is a software one such as llvmpipe.
- `--backend=cpu`: MFEM operator, much slower.
- `--frames=N`: stop after `N` of the 100 output intervals.
- `--no-output`: do not write files.
- `--all-fields`: also write `psi_real`, `psi_imag`, and `potential`, not just
  `probability_density`.

The console shows the norm, packet center, widths, and peak amplitude for each frame.

A full run writes 101 frames (about 1.7 GB, or 6.7 GB with `--all-fields`) to `schrodinger3d/`
in the current directory, overwriting any earlier frames there. To keep earlier results, run from
a different directory.


## View

Open `schrodinger3d/schrodinger3d.pvd` in ParaView. The collection is rewritten after every frame,
so it can be opened while the run is still going.
