# Schrodinger

3D time-dependent Schrödinger simulation with a Gaussian wave packet scattering off
a simple cubic lattice of atoms that it cannot get through (an
electron reflected by a crystal's band gap).

![3D Simulation Demo](doc/demo3d.webp)


### Program Details

- Evolves a complex wave function `psi(x, y, z, t)` with an order-4 `H1` finite-element
  discretization built on MFEM (Gauss–Lobatto lumped mass and collocated stiffness).
- Uses a structured `176 × 48 × 48` hexahedral grid (405,504 cubic elements, `704 × 192 × 192`
  nodes, 25,952,256 unknowns) on a `4.4 × 1.2 × 1.2` box, about 9 nodes per packet wavelength.
- Periodic in `y` and `z`. The `x` ends are open: the electron leaves through them into free space.
  A strip `0.4` wide at each end absorbs it with a loss rate that rises smoothly from zero. (The
  mesh is periodic in `x` too, but almost nothing gets through the strips to come back around.)
- Uses an initial Gaussian packet centered at `(1.3, 0.6, 0.6)`, traveling in the positive `x`
  direction, with radius `0.4` along `x` and `0.25` across it.
- The crystal is a slab of `16 × 24 × 24` hydrogen atoms on a simple cubic lattice, filling
  `x = 2.4` to `3.2`. It continues seamlessly through the periodic `y` and `z` faces, with vacuum
  in front of and behind it.
- Each atom is neutral and rigid: `V(r) = -g (1/r + g) exp(-2 g r)`, the static potential of a
  ground-state hydrogen atom. The atoms do not move or polarize.
- Absorption: an imaginary potential `-i W(r)` removes the probability that the electron excites an
  atom and so loses energy. It represents `1s-2s` and `1s-2p` excitation, the only ones possible at
  this energy, with the calculated strength for single hydrogen atoms (Callaway, 1994): a mean free
  path of about 98 Å. `W` is assumed to follow each atom's electron cloud. The result depends
  strongly on that assumption (see `AGENTS.md`). The norm falls below 1 by the fraction absorbed here or gone
  through the ends; the run reports each separately when it finishes.
- With `hbar = m = 1` and unit charges the Bohr radius is `1 / g = 0.008`, so the box is about
  291 × 79 × 79 Å, the packet is a 10.5 eV electron (wavelength 3.8 Å), and the lattice constant
  `0.05` is 3.3 Å.
- Without absorption, depth alone does not stop an electron: at most energies it crosses any
  thickness of a perfect crystal. This packet is tuned to a band gap (about `k = 106` to `115`
  at normal incidence), where no wave can travel through the lattice and the electron is reflected.
  The packet is long and wide so that its momentum spread fits in the gap.
- `V` is infinite at a nucleus, so the mesh node there uses a calibrated value (`-1.70e5`, see
  `AGENTS.md`). Changing the mesh or Bohr radius requires recalibration (enforced at compile time).
- Integrates in time with SUNDIALS ARKODE (explicit classical RK4, fixed step sized from the
  estimated spectral radius of the discrete Hamiltonian and the strongest absorption).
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

- `--backend=gpu`: Vulkan stencil; the default when the device supports double precision and
  storage buffers of at least 416 MB (software devices such as llvmpipe allow only 134 MB).
- `--backend=stencil`: the same stencil on the CPU; the default otherwise.
- `--backend=cpu`: MFEM operator, much slower.
- `--frames=N`: stop after `N` of the 100 output intervals.
- `--mean-free-path=L`: absorption strength, as a distance in Å; `inf` turns absorption off.
- `--closed-ends`: make the box periodic in `x` instead of open, so that nothing leaves it.
- `--no-output`: do not write files.
- `--all-fields`: also write `psi_real`, `psi_imag`, and `potential`, not just
  `probability_density`.

The console shows the norm, packet center, widths, and peak amplitude for each frame.

A full run writes 101 frames (about 11 GB, or 43 GB with `--all-fields`) to `schrodinger3d/`
in the current directory, overwriting any earlier frames there. To keep earlier results, run from
a different directory.


## View

Open `schrodinger3d/schrodinger3d.pvd` in ParaView. The collection is rewritten after every frame,
so it can be opened while the run is still going.
