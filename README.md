# Schrodinger

3D time-dependent Schrödinger simulation in a periodic box with a Gaussian wave packet scattering off
a simple cubic lattice of atoms that it cannot get through (an
electron reflected by a crystal's band gap).

![3D Simulation Demo](doc/demo3d.webp)


### Program Details

- Evolves a complex wave function `psi(x, y, z, t)` with an order-4 `H1` finite-element
  discretization built on MFEM (Gauss–Lobatto lumped mass and collocated stiffness).
- Uses a structured `144 × 48 × 48` hexahedral grid (331,776 cubic elements, `576 × 192 × 192`
  nodes, 21,233,664 unknowns) on a `3.6 × 1.2 × 1.2` box, about 9 nodes per packet wavelength.
- Identifies opposite box faces periodically in the `x`, `y`, and `z` directions.
- Uses an initial Gaussian packet centered at `(0.9, 0.6, 0.6)`, traveling in the positive `x`
  direction, with radius `0.4` along `x` and `0.25` across it.
- The crystal is a slab of `16 × 24 × 24` hydrogen atoms on a simple cubic lattice, filling
  `x = 2.0` to `2.8`. It continues seamlessly through the periodic `y` and `z` faces, with vacuum
  in front of and behind it.
- Each atom is neutral and rigid: `V(r) = -g (1/r + g) exp(-2 g r)`, the static potential of a
  ground-state hydrogen atom. The electron does not excite, polarize or displace the atoms.
- With `hbar = m = 1` and unit charges the Bohr radius is `1 / g = 0.008`, so the box is about
  238 × 79 × 79 Å, the packet is a 10.5 eV electron (wavelength 3.8 Å), and the lattice constant
  `0.05` is 3.3 Å.
- Rigid atoms absorb nothing, so depth alone does not stop an electron: at most energies it crosses
  any thickness of a perfect crystal. This packet is tuned to a band gap (about `k = 106` to `115`
  at normal incidence), where no wave can travel through the lattice and the electron is reflected.
  The packet is long and wide so that its momentum spread fits in the gap.
- `V` is infinite at a nucleus, so the mesh node there uses a calibrated value (`-1.70e5`, see
  `AGENTS.md`). Changing the mesh or Bohr radius requires recalibration (enforced at compile time).
- Integrates in time with SUNDIALS ARKODE (explicit classical RK4, fixed step sized from the
  estimated spectral radius of the discrete Hamiltonian).
- Applies the Hamiltonian as one double-precision Vulkan stencil dispatch; ARKODE stage vectors
  stay on the GPU. A vectorized, multithreaded CPU version of the stencil is the fallback.
- Checks the GPU shader or host stencil against MFEM's collocated partial-assembly operator on a
  random vector at startup (relative tolerance `1e-10`).
- Writes raw appended Float32 rectilinear `.vtr` files using `vtu-writer`, with periodic faces
  duplicated. The `.pvd` collection is atomically updated after every frame.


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

A full run writes 101 frames (about 8.7 GB, or 35 GB with `--all-fields`) to `schrodinger3d/`
in the current directory, overwriting any earlier frames there. To keep earlier results, run from
a different directory.


## View

Open `schrodinger3d/schrodinger3d.pvd` in ParaView. The collection is rewritten after every frame,
so it can be opened while the run is still going.
