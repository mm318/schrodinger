# Agent Notes

## Validation

Build with `zig build -Doptimize=fast`, with `slangc` on `PATH`. Shaders are compiled and embedded
during the build; `slangc` is not required at run time. Run from a scratch
directory, so existing `schrodinger3d/` frames are not overwritten. The program prints its diagnostics
to stderr.

### Unit tests

`zig build test` runs the 4 spectral-table and stencil tests and the 2 time-step tests.

### Startup checks

Every run prints these during setup and exits with an error if a limit is exceeded:

- `max stiffness row sum = 1.751e-11` (limit `1e-8`)
- `<backend> / MFEM collocated operator relative error = 2.234e-14` (limit `1e-10`), for `gpu`
  and `stencil` only
- spectral radius `4.3144e5`, 38 internal substeps per output, step `5.5263e-6`

### Backend agreement

Run `schrodinger --backend=B --frames=2` with `B` set to `gpu`, `stencil` and `cpu`. All three must
print exactly these diagnostic rows (`cpu` has only been checked for one frame):

```
    0  0.000000  1.0000000000  1.300000  0.600000  0.600000  0.282843  0.176020  0.176020  2.682049
    1  0.000210  0.9999651639  1.323111  0.600000  0.600000  0.282768  0.176022  0.176022  2.683851
    2  0.000420  0.9999479299  1.346208  0.600000  0.600000  0.282732  0.176026  0.176026  2.684274
```

The `gpu` backend takes its RK4 steps in `src/hamiltonian.slang`; the other two use ARKODE's RK4, so
this comparison also checks the GPU's time stepping.

Stepping takes about 4.4 s per output with `gpu`, 32 s with `stencil` and 270 s with `cpu` (MFEM),
so don't use `cpu` for full runs. A full `stencil` run has not been compared with a full `gpu` run
on this mesh.

### Fallbacks

- With only a software Vulkan device (`VK_DRIVER_FILES=/usr/share/vulkan/icd.d/lvp_icd.json`), a run
  without `--backend` must warn, switch to `stencil` and print the same rows. Step at least one
  frame: SUNDIALS remembers the failed allocation, which only shows up in the first step.
- `--mean-free-path=0.5` must stay stable (59 substeps per output).

### Probability balance

A full run with default options must end with `Unaccounted probability` near `-2.8e-7`, limit `1e-5`.
It compares the norm with the losses to the crystal and the ends. Runs of a few frames show about
`-3e-6`, because the losses at launch change quickly.
The program itself aborts if the norm exceeds 1.5. The run should report 3,800 steps
and 15,200 RHS evaluations. On the Radeon 890M (Mesa RADV), a full GPU run takes about 10 min
(115-127 ms per step, about 1 min of setup) and has a peak resident size of 13 GB.

### Reflection

Before the ends were opened (box 3.6 long, periodic in `x`), a full run with
`--mean-free-path=inf` ended with the probability before / inside / beyond the crystal at `0.99010 / 0.00960 / 0.00030` (GPU, 2026-12-25).

### Open ends

- Continuum, one dimension, both strips back to back: reflected and transmitted fractions are below
  1e-6 for `k = 80` to `140` and below 1e-7 at `k = 110`.
- Free packet of radius 0.4 on the solver's one-dimensional mesh, after travelling once around the
  box: 1.9e-10, 2.1e-9 and 1.1e-7 of it left for `k = 80`, `95` and `110`. At `k = 125` it is
  7.6e-4, because of the element stop band at `k = 125.7`.
- The tail of the initial packet wraps around the box, so about 2e-6 of the probability starts out
  in the right-hand strip. Do not read transmission below that.

A full run with default options ends with (GPU, 2026-12-25):

- in the box, before / inside / beyond the crystal: `0.4516522 / 0.0020681 / 0.0000918`
- lost to the left end / crystal / right end: `0.0000066 / 0.5461132 / 0.0000019`
- lost to the ends at launch: `0.0000665`. The tails of the initial packet start out inside the
  strips; losses there count as launch losses until the packet's center reaches the crystal.
- reflected / through: `0.4516588 / 0.0000937`; unaccounted: `-2.79e-7`

The GPU's previous time stepping (ARKODE's RK4 with a separate Hamiltonian kernel) gave the same
digits, and its 101 saved frames differ from these by at most 5.3e-9 of the frame's peak.

At that time the reflected packet has not left yet (center `x = 1.43`), and the 0.2% still inside
the crystal is still leaking out, so the transmitted part would grow in a longer run.

### Absorption

Before the ends were opened, a full run with the default mean free path ended with the probability before / inside / beyond the
crystal / absorbed at `0.45158 / 0.00209 / 0.00020 / 0.54613` (GPU, 2026-12-25).

One lattice column at normal incidence, 98 Å mean free path (measured 2026-12-25):

- mesh operator: 54.5% absorbed, 45.5% reflected; independent Fourier split-step solution: 54.2%
  and 45.7%.
- with the atomic potential removed: 41.2% absorbed when the run ends; `1 - exp(-52.9 / 98.2)` is
  41.7%.
- with the same loss spread evenly through the crystal instead of following the electron clouds:
  only 15.6% absorbed. The shape of `W` is an assumption and is the main uncertainty.

### Crystal accuracy

`nucleus_potential` in `src/main.zig` was calibrated against converged Fourier split-step solutions
of one lattice column with the exact potential, at normal incidence (measured 2026-12-24).

- `k = 157`, fraction deflected, mesh / reference: 29.3% / 29.6% for 10 layers.
- `k = 104`, `110`, `117` with 16 layers, percent beyond / inside the crystal at `t = 2.3 / k`:
  mesh 3.2 / 47.8, 0.02 / 0.26, 9.1 / 66.0; reference 2.7 / 46.2, 0.05 / 0.28, 9.7 / 65.4.

The value that makes the mesh integral of `V` exact (`-2.5e5`) deflects 51% in the first case, so do
not use it.

## Dependencies

During development the dependency manifests may point to sibling repositories. Update the release
pins in dependency order (kompute → arkode-zig → mfem → schrodinger, and vtu-writer →
schrodinger) after those changes are pushed.

Zig's own `--fork` option builds with a local copy of a dependency, including an indirect one such
as `arkode-zig`, without editing any manifest: `zig build -Doptimize=fast --fork=../arkode-zig`.
