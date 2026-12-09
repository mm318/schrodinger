# Agent Notes

## Validation

Build with `zig build -Doptimize=fast`, with `slangc` on `PATH`. Shaders are compiled and embedded
during the build; `slangc` is not required at run time. Run from a scratch directory or pass
`--no-output`, so existing `schrodinger3d/` frames are not overwritten. The program prints its
diagnostics to stderr.

### Unit tests

`zig build test` runs the 3 spectral-table tests.

### Startup checks

Every run prints these during setup and exits with an error if a limit is exceeded:

- `max stiffness row sum = 1.751e-11` (limit `1e-8`)
- `<backend> / MFEM collocated operator relative error = 1.020e-14` (limit `1e-10`), for `gpu`
  and `stencil` only
- spectral radius `4.3118e5`, 11 internal substeps per output, step `5.4545e-6`

### Backend agreement

Run `zig-out/bin/schrodinger --backend=B --frames=2 --no-output` with `B` set to `gpu`, `stencil`,
and `cpu`. All three must print exactly these diagnostic rows:

```
    0  0.000000  1.0000000000  0.200000  0.500000  0.500000  0.070711  0.070711  0.070711  13.401012
    1  0.000060  0.9999999837  0.209402  0.500000  0.500000  0.070714  0.070711  0.070711  13.500524
    2  0.000120  0.9999999675  0.218803  0.500000  0.500000  0.070722  0.070713  0.070713  13.435037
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

Expected: about `1.60e-6`, limit `1e-5`. The norm falls by about `1.6e-8` per output interval.
The program itself aborts if the norm leaves `[0.5, 1.5]`. The run should report 1,100 steps
and 4,400 RHS evaluations. On the Radeon 890M (Mesa RADV), a full GPU run takes 80-90 s.

Known limitation: moving the packet and nucleus together by 0.0084 per axis relative to the mesh
changed the density by about 1.4% (L2) at frame 40 and 0.9% at frame 60, and the packet widths by
up to 0.4% (measured 2026-12-04).

## Dependencies

During development the dependency manifests may point to sibling repositories. Update the release
pins in dependency order (kompute → arkode-zig → mfem → schrodinger, and vtu-writer →
schrodinger) after those changes are pushed.
