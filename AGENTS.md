# Agent Notes

## Validation

Build with `zig build -Doptimize=fast`, with `slangc` on `PATH`. Shaders are compiled and embedded
during the build; `slangc` is not required at run time. Run from a scratch directory or pass
`--no-output`, so existing `schrodinger3d/` frames are not overwritten. The program prints its
diagnostics to stderr.

### Unit tests

`zig build test` runs the 4 spectral-table and stencil tests.

### Startup checks

Every run prints these during setup and exits with an error if a limit is exceeded:

- `max stiffness row sum = 1.751e-11` (limit `1e-8`)
- `<backend> / MFEM collocated operator relative error = 2.516e-14` (limit `1e-10`), for `gpu`
  and `stencil` only
- spectral radius `4.3136e5`, 38 internal substeps per output, step `5.5263e-6`

### Backend agreement

Run `zig-out/bin/schrodinger --backend=B --frames=2 --no-output` with `B` set to `gpu`, `stencil`,
and `cpu`. All three must print exactly these diagnostic rows:

```
    0  0.000000  1.0000000000  0.900000  0.600000  0.600000  0.282843  0.176020  0.176020  2.682049
    1  0.000210  0.9999999946  0.923087  0.600000  0.600000  0.282843  0.176022  0.176022  2.683851
    2  0.000420  0.9999999901  0.946174  0.600000  0.600000  0.282843  0.176026  0.176026  2.684274
```

The `cpu` (MFEM) backend takes about 13 s of stepping per output, so don't use it for full runs.
A full `stencil` run has matched every row of a full `gpu` run.

### Norm drift

Do a full run and take the largest deviation of the norm (third column) from 1:

```bash
zig-out/bin/schrodinger --no-output 2>&1 | tee run.log
awk '$1 ~ /^[0-9]+$/ && NF == 10 { d = $3 - 1; if (d < 0) d = -d; if (d > m) m = d }
     END { printf "max |norm - 1| = %.3g\n", m }' run.log
```

Expected: about `1.3e-7`, limit `1e-5`.
The program itself aborts if the norm leaves `[0.5, 1.5]`. The run should report 3,800 steps
and 15,200 RHS evaluations. On the Radeon 890M (Mesa RADV), a full GPU run takes 25-40 min,
depending on other load, and needs about 10 GB of free memory during setup and 6 GB after it.

### Reflection

A full run ends with the probability before / inside / beyond the crystal at
`0.99010 / 0.00960 / 0.00030` (GPU, 2026-12-25).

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
