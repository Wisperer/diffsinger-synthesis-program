# Building the DiffScope dssp CUDA backend from source

Reproduces the `diffscope-dssp-cuda-0.1.0-linux-x86_64` portable package:
the DiffSinger Synthesis Program (`dssp`) synthesis backend built for
NVIDIA GPU inference (ONNX Runtime), plus the Finnish G2P plugin.

## Contents

This repo IS the dssp source tree (upstream `diffscope/diffsinger-synthesis-program`), plus the local additions below:

- `scripts/vcpkg-overrides/ports/pffft/` — a pffft port override needed for
  the Linux build.
- `auto-compile.sh` — one-shot build script (repo root). The GPU choice is
  `--cuda static12` (default) or `--cuda system`. See below.
- `patches/synthrt-onnxruntime-warning-filter.patch` — patch to the
  `synthrt` dependency's `OnnxRuntime.cpp` (fetched by vcpkg from
  `github.com/diffscope/synthrt`). It filters ORT's benign GPU warnings
  (VerifyEachNodeIsAssignedToAnEp, transformer_memcpy.cc) at the source so
  the DiffScope GUI does not surface them as synthesis popups. The build
  script applies it automatically.
- `verify/cuda-synth-test.py` — end-to-end synthesis check against a running
  dssp server (`python3 cuda-synth-test.py [port]`).

## The GPU choice: `--cuda static12` vs `--cuda system`

| | `static12` (default) | `system` |
|---|---|---|
| ONNX Runtime | pinned prebuilt CUDA 12.x payload (vcpkg `onnxruntime-builds` port) | compiled from source (baseline vcpkg `onnxruntime[cuda]`, 1.31.0) against your system CUDA |
| Needs system CUDA toolkit at build time | **no** | **yes** (nvcc, any version — 12 or 13) + system cuDNN |
| Needs CUDA libs on target at runtime | **no** — the CUDA 12 runtime libs are bundled into the package | the source-built libs + their deps are bundled the same way |
| First-run build time | short (payload download) | long (ORT is a large C++ project) |
| Status | verified end-to-end | works if your toolkit/cuDNN are supported by ORT 1.31 |

Both modes produce the same package layout; only `BUILD-INFO.json` records
which mode was used (`gpu_mode`, `system_nvcc`).

## Quick start (auto-compile.sh)

```sh
git clone https://github.com/Wisperer/diffsinger-synthesis-program.git
cd diffscope-synthesis-program
git checkout add-pffft-vcpkg-port   # or merge to main once reviewed
./auto-compile.sh --cuda static12            # or: --cuda system
```

The script auto-detects the source tree (it lives at the repo root), installs
the vcpkg dependencies, applies the synthrt warning-filter patch, builds, and
stages a portable package at `<out>/package/` (default `<src>/../auto-build`).

Useful options (see `./auto-compile.sh --help`):

- `--cuda static12|system` — the GPU choice (above).
- `--src DIR` — point at a dssp source tree explicitly.
- `--out DIR` — output directory (default `<src>/../auto-build`).
- `--bundle-dir DIR` — extra directory of runtime libs to bundle into the
  package (e.g. a CUDA 12 lib dir). Default: `~/.local/lib/diffscope-cuda12`
  when it exists. Anything the build machine cannot resolve is reported as a
  warning with the exact list.
- `--verify` / `--verify-port PORT` — start the staged server and run
  `verify/cuda-synth-test.py` against it.
- `--no-patch` — skip the synthrt warning-filter patch.

## Manual build (what the script does)

1. Vcpkg deps:
   ```sh
   cd <this repo>
   VCPKG_BUILD_TYPE=release cmake -P scripts/vcpkg-workspace.cmake install -- --x-feature=cuda12
   ```
2. Apply the synthrt patch to the extracted synthrt source
   (`deps/vcpkg/buildtrees/synthrt/src/<hash>.clean/`) and rebuild
   `libonnxdriver.so` (the script does this automatically; re-run if vcpkg
   re-extracts and drops it).
3. Configure/build/install the backend (Release, `DSSP_ENABLE_CUDA=ON`,
   vcpkg toolchain, overlay triplets from `scripts/vcpkg-overrides/triplets`
   and `deps/vcpkg-overlay/triplets`).

## Notes

- Voicebanks are NOT part of the source or the binary package; install them
  separately (`dspm install`, or the DiffScope app's package manager).
- The binary package (`diffscope-dssp-cuda-0.1.0-linux-x86_64.zip`) contains
  the built `dssp/` tree, `bin/start-dssp.sh`, `install.sh`, and README.
- On multi-GPU machines, pick the device with `CUDA_VISIBLE_DEVICES`.
- `system` mode with a CUDA 13 toolkit: ORT 1.31's CUDA support is the
  baseline vcpkg port's; if it rejects your toolkit version, fall back to
  `static12` (the payload is driver-version-agnostic — any sufficiently new
  NVIDIA driver runs it).