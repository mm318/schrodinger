# Schrodinger

3D time-dependent Schrödinger simulation with a Gaussian wave packet scattering off
a simple cubic lattice of atoms that it cannot get through (an
electron reflected by a crystal's band gap).

![3D Simulation Demo](doc/demo3d.webp)


### Program Details

- The electron starts as a 10.5 eV Gaussian wave packet (wavelength 3.8 Å) and travels in the `x`
  direction toward a slab of `16 × 24 × 24` hydrogen atoms spaced 3.3 Å apart.
- Its energy lies in a band gap of the crystal, where no wave can travel through the lattice, so it is
  reflected.
- The atoms are neutral and fixed. They also absorb part of the packet, which stands for the electron
  losing energy by exciting an atom. The amount depends strongly on an assumption described in
  `AGENTS.md`.
- The box is about 291 × 79 × 79 Å (one length unit in the output is 66 Å). It is periodic in `y` and
  `z`, and the electron can leave through the open `x` ends.
- Space is discretized with fourth-order MFEM finite elements (26 million unknowns), and time with
  fixed-step RK4 through SUNDIALS ARKODE.
- Runs on the GPU with Vulkan, or on the CPU as a fallback.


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

- `--backend=gpu`: Vulkan kernel; the default when the device supports double precision and
  storage buffers of at least 416 MB (software devices such as llvmpipe allow only 134 MB).
- `--backend=stencil`: the same operator on the CPU; the default otherwise, about 7 times slower.
- `--backend=cpu`: MFEM operator, much slower.
- `--frames=N`: stop after `N` of the 100 output intervals.
- `--mean-free-path=L`: absorption strength, as a distance in Å; `inf` turns absorption off.

The console shows the norm, packet center, widths, and peak amplitude for each frame.

A full run writes 101 frames of `probability_density` (about 11 GB) to `schrodinger3d/` in the
current directory, overwriting any earlier frames there. To keep earlier results, run from a
different directory.


## View

Open `schrodinger3d/schrodinger3d.pvd` in ParaView. The collection is rewritten after every frame,
so it can be opened while the run is still going.
