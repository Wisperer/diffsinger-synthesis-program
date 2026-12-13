#!/usr/bin/env bash
# auto-compile.sh — one-shot build of the DiffScope dssp CUDA synthesis backend.
#
# Builds the DiffSinger Synthesis Program (dssp) synthesis backend with GPU
# (ONNX Runtime CUDA) support from source and stages a portable package tree.
#
# Usage:
#   ./auto-compile.sh [options]
#
# GPU mode (the choice) — --cuda static12 | system   (default: static12):
#
#   static12  Pinned prebuilt ONNX Runtime CUDA 12.x payload (the vcpkg
#             onnxruntime-builds port). Fully self-contained: no system CUDA
#             toolkit required at build time, and the runtime libs (incl. the
#             CUDA 12 runtime) ship inside the package. Runs on any
#             sufficiently new NVIDIA driver — CUDA 12 and CUDA 13 systems
#             alike (driver backward compatibility). This is the verified path.
#
#   system    Compiles ONNX Runtime (baseline vcpkg port, 1.31.0) from source
#             against the SYSTEM CUDA toolkit and supporting libraries, whatever
#             their version (CUDA 12 or 13): the vcpkg `cuda` port locates the
#             system toolkit, and the system cuDNN provides the supporting libs.
#             Requires a system CUDA toolkit (nvcc) and system cuDNN. The staged
#             package's ORT runtime libs are replaced with the source-built ones
#             (+ their lib dependencies are bundled). First run is long: ORT is
#             a large C++ project.
#
# Other options:
#   --src DIR            dssp source tree (dir containing scripts/vcpkg-workspace.cmake).
#                        Default: auto-detected (see below).
#   --out DIR            Output directory (default: <src>/../auto-build).
#   --jobs N             Parallel build jobs (default: nproc).
#   --bundle-dir DIR     Extra directory of runtime libs to bundle into the
#                        package (e.g. a CUDA 12 runtime lib dir). Default:
#                        ~/.local/lib/diffscope-cuda12 when it exists.
#   --plugins DIR        Extra inference-interpreter plugin tree to merge into
#                        the package (files are added only if missing, *.bak*
#                        skipped). Use this when your voicebanks need custom
#                        interpreter plugins the dssp build does not ship
#                        (e.g. a custom G2P plugin): point it at an existing
#                        install's .../plugins/synth/dssp/lib/plugins dir.
#   --no-patch           Skip the synthrt ORT-warning-filter patch (popups will
#                        appear in the GUI on every CUDA session).
#   --verify             After building, start the staged server on --verify-port
#                        and run an end-to-end synthesis check (needs an
#                        installed voicebank in the package store).
#   --verify-port PORT   Port for the --verify server (default: 13712).
#   -h, --help           Show this help.
#
# Source auto-detection order:
#   1. --src DIR
#   2. <script-dir>/dssp-src        (source-zip layout)
#   3. <script-dir>                 (script placed at the source tree root)
#   4. <script-dir>/..              (script placed in a tools/ subdir)
#
# Requirements: Linux x86_64, cmake >= 3.20, ninja, C++20 compiler, ~10 GB
# free disk for the vcpkg buildtree. static12 needs no system CUDA toolkit;
# system mode needs one (nvcc) plus system cuDNN.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
log()  { printf '\n==> %s\n' "$*"; }

usage() { sed -n '/^# Usage:/,/^# Requirements:/p' "$0" | sed 's/^# \{0,1\}//'; }

# ------------------------------- arguments --------------------------------
CUDA_MODE=""          # static12 | system  (empty = default)
SRC=""
OUT=""
BUNDLE_DIR=""
PLUGINS_DIR=""
JOBS="$(nproc 2>/dev/null || echo 4)"
DO_PATCH=1
DO_VERIFY=0
VERIFY_PORT=13712

norm_mode() {
    case "$1" in
        static12|static-cuda12|static|12|cuda12) echo static12 ;;
        system|sys|system-cuda)                   echo system ;;
        *) return 1 ;;
    esac
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --cuda)        CUDA_MODE="$(norm_mode "${2:?--cuda needs static12|system}" || exit 1)"; shift 2 ;;
        --cuda=*)      CUDA_MODE="$(norm_mode "${1#*=}" || exit 1)"; shift ;;
        --src)         SRC="${2:?--src needs a path}"; shift 2 ;;
        --src=*)       SRC="${1#*=}"; shift ;;
        --out)         OUT="${2:?--out needs a path}"; shift 2 ;;
        --out=*)       OUT="${1#*=}"; shift ;;
        --bundle-dir)  BUNDLE_DIR="${2:?--bundle-dir needs a path}"; shift 2 ;;
        --bundle-dir=*) BUNDLE_DIR="${1#*=}"; shift ;;
        --plugins)     PLUGINS_DIR="${2:?--plugins needs a path}"; shift 2 ;;
        --plugins=*)   PLUGINS_DIR="${1#*=}"; shift ;;
        --jobs)        JOBS="${2:?--jobs needs a number}"; shift 2 ;;
        --jobs=*)      JOBS="${1#*=}"; shift ;;
        --no-patch)    DO_PATCH=0; shift ;;
        --verify)      DO_VERIFY=1; shift ;;
        --verify-port) VERIFY_PORT="${2:?--verify-port needs a port}"; shift 2 ;;
        -h|--help)     usage; exit 0 ;;
        *)              die "unknown option: $1 (see --help)" ;;
    esac
done
CUDA_MODE="${CUDA_MODE:-static12}"

# ---------------------------- source discovery ------------------------------
if [[ -n "$SRC" ]]; then
    [[ -f "$SRC/scripts/vcpkg-workspace.cmake" ]] || die "no scripts/vcpkg-workspace.cmake under --src '$SRC'"
    SRC="$(cd "$SRC" && pwd)"
else
    for cand in "$SCRIPT_DIR/dssp-src" "$SCRIPT_DIR" "$SCRIPT_DIR/.."; do
        if [[ -f "$cand/scripts/vcpkg-workspace.cmake" ]]; then
            SRC="$(cd "$cand" && pwd)"
            break
        fi
    done
fi
[[ -n "$SRC" ]] || die "could not locate the dssp source tree; pass --src DIR"
log "source tree: $SRC"

OUT="${OUT:-$SRC/../auto-build}"
OUT="$(mkdir -p "$OUT" && cd "$OUT" && pwd)"
log "output dir:  $OUT"
log "GPU mode:    $CUDA_MODE"

if [[ -z "$BUNDLE_DIR" && -d "$HOME/.local/lib/diffscope-cuda12" ]]; then
    BUNDLE_DIR="$HOME/.local/lib/diffscope-cuda12"
    log "bundle dir:  $BUNDLE_DIR (CUDA 12 runtime libs)"
fi

# ---------------------------- mode preflight --------------------------------
NVCC_VER=""
CUDA_ROOT=""
if [[ "$CUDA_MODE" == "system" ]]; then
    command -v nvcc >/dev/null 2>&1 || die "system mode requires a system CUDA toolkit (nvcc not on PATH); use --cuda static12 instead (self-contained, no toolkit needed)"
    NVCC_VER="$(nvcc --version | sed -n 's/.*release \([0-9][0-9.]*\).*/\1/p' | head -1)"
    [[ -n "$NVCC_VER" ]] || die "could not determine system CUDA version from nvcc"
    # Toolkit root: prefer CUDA_ROOT/CUDACXX hints, else derive from nvcc's location.
    if [[ -n "${CUDA_ROOT:-}" && -d "$CUDA_ROOT" ]]; then
        CUDA_ROOT="$(cd "$CUDA_ROOT" && pwd)"
    else
        nvcc_bin="$(command -v nvcc)"
        CUDA_ROOT="$(cd "$(dirname "$nvcc_bin")/.." && pwd)"
    fi
    log "system CUDA toolkit: $CUDA_ROOT (nvcc $NVCC_VER)"
    # ORT's CUDA EP needs cuDNN; the vcpkg cudnn port requires a system install.
    ldconfig -p 2>/dev/null | grep -q libcudnn || die "system mode requires system cuDNN (ONNX Runtime CUDA EP dependency); install it via your package manager, or use --cuda static12 (self-contained payload)"
    log "system cuDNN: found"
else
    log "static12 mode: using the pinned prebuilt ONNX Runtime CUDA 12.x payload (no system toolkit required)"
fi

# ------------------------- preflight tool checks ---------------------------
command -v cmake >/dev/null || die "cmake not found"
command -v ninja >/dev/null || die "ninja not found"
command -v patch >/dev/null || die "patch not found"
log "cmake $(cmake --version | head -1 | awk '{print $3}'), ninja $(ninja --version), jobs=$JOBS"

# ------------------------- 1. vcpkg dependencies ---------------------------
log "installing vcpkg dependencies (cuda12 feature) — first run downloads and builds everything, later runs are incremental"
( cd "$SRC" && VCPKG_BUILD_TYPE=release cmake -P scripts/vcpkg-workspace.cmake install -- --x-feature=cuda12 )

# ------------- 1b. system mode: compile ORT against the system toolkit ------
ORT_SRC_LIBDIR="$SRC/deps/vcpkg/installed/x64-linux/lib"
if [[ "$CUDA_MODE" == "system" ]]; then
    log "building ONNX Runtime 1.31.0 from source against system CUDA $NVCC_VER (long first run)"
    CUDA_ROOT="$CUDA_ROOT" CUDACXX="$(command -v nvcc)" \
    VCPKG_OVERLAY_TRIPLETS="$SRC/deps/vcpkg-overlay/triplets;$SRC/scripts/vcpkg-overrides/triplets" \
    VCPKG_BUILD_TYPE=release \
    "$SRC/deps/vcpkg/vcpkg" install "onnxruntime[cuda]:x64-linux" \
        || die "ONNX Runtime source build failed against system CUDA $NVCC_VER — check the vcpkg error output above; fall back to --cuda static12 if your toolkit version is not supported by ORT"
    ls "$ORT_SRC_LIBDIR"/libonnxruntime*.so* >/dev/null 2>&1 \
        || die "source-built ONNX Runtime libs not found under $ORT_SRC_LIBDIR"
fi

# --------------------- 2. synthrt warning-filter patch ---------------------
PATCH_MARKER="VerifyEachNodeIsAssignedToAnEp"
PATCH_FILE=""
for p in "$SCRIPT_DIR/patches/synthrt-onnxruntime-warning-filter.patch" \
         "$SRC/../patches/synthrt-onnxruntime-warning-filter.patch" \
         "$SRC/patches/synthrt-onnxruntime-warning-filter.patch"; do
    [[ -f "$p" ]] && { PATCH_FILE="$p"; break; }
done

synthrt_target="$(find "$SRC/deps/vcpkg/buildtrees/synthrt/src" -maxdepth 2 -type d -name "*.clean" 2>/dev/null | head -1 || true)"
onnx_src=""
PATCH_APPLIED=0
if [[ -n "$synthrt_target" ]]; then
    onnx_src="$synthrt_target/dsinfer/plugins/inferencedrivers/onnxdriver/Runtime/OnnxRuntime.cpp"
    if [[ -f "$onnx_src" ]] && grep -q "$PATCH_MARKER" "$onnx_src"; then
        log "synthrt warning-filter patch: already applied"
        PATCH_APPLIED=1
    elif [[ "$DO_PATCH" == "1" && -n "$PATCH_FILE" ]]; then
        log "applying synthrt warning-filter patch ($PATCH_FILE)"
        patch -d "$synthrt_target" -p1 < "$PATCH_FILE"
        PATCH_APPLIED=1
        bt_build="$SRC/deps/vcpkg/buildtrees/synthrt/x64-linux-rel"
        if [[ -f "$bt_build/build.ninja" ]]; then
            log "rebuilding libonnxdriver.so with the warning filter"
            ninja -C "$bt_build" out/lib/plugins/dsinfer/inferencedrivers/onnx/libonnxdriver.so
            installed_so="$ORT_SRC_LIBDIR/plugins/dsinfer/inferencedrivers/onnx/libonnxdriver.so"
            if [[ -f "$installed_so" ]]; then
                cp "$bt_build/out/lib/plugins/dsinfer/inferencedrivers/onnx/libonnxdriver.so" "$installed_so"
                log "updated installed libonnxdriver.so"
            else
                warn "installed libonnxdriver.so not found at $installed_so — the dssp build will pick up the buildtree copy if it links from there"
            fi
        else
            warn "no ninja build dir at $bt_build — synthrt will be rebuilt on the next vcpkg run; re-run auto-compile.sh to apply the filter"
        fi
    else
        warn "synthrt source is unpatched and no patch file was found — GUI popups will appear on every CUDA session; place synthrt-onnxruntime-warning-filter.patch next to this script (patches/ subdir) and re-run"
    fi
else
    warn "synthrt buildtree not found at $SRC/deps/vcpkg/buildtrees/synthrt — skipping patch step (it will be available after a successful vcpkg install; re-run if the patch did not apply)"
fi

# ------------------------- 3. configure + build ----------------------------
OVERLAY_TRIPLETS="$SRC/scripts/vcpkg-overrides/triplets;$SRC/deps/vcpkg-overlay/triplets"
log "configuring dssp (Release, CUDA on, tests off)"
cmake -B "$OUT/build" -S "$SRC" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$OUT/staging" \
    -DCMAKE_TOOLCHAIN_FILE="$SRC/deps/vcpkg/scripts/buildsystems/vcpkg.cmake" \
    -DVCPKG_TARGET_TRIPLET=x64-linux \
    "-DVCPKG_OVERLAY_TRIPLETS=$OVERLAY_TRIPLETS" \
    "-DCMAKE_INSTALL_RPATH=\$ORIGIN/../lib" \
    -DDSSP_ENABLE_CUDA=ON \
    -DDSSP_BUILD_TESTS=OFF

log "building (jobs=$JOBS)"
cmake --build "$OUT/build" --parallel "$JOBS"

log "installing to $OUT/staging"
cmake --install "$OUT/build"

# ------------------------- 4. stage package layout -------------------------
PKG="$OUT/package"
log "staging portable package at $PKG"
rm -rf "$PKG"
mkdir -p "$PKG/dssp" "$PKG/bin"
cp -a "$OUT/staging/bin" "$OUT/staging/lib" "$OUT/staging/share" "$PKG/dssp/"

cat > "$PKG/bin/start-dssp.sh" <<'STARTSH'
#!/usr/bin/env bash
# Start the bundled DiffSinger Synthesis Program (dssp) as a standalone
# synthesis server with CUDA acceleration.
#
# Usage: ./start-dssp.sh [port]        (default port: 13711)
#
# Voicebanks are NOT bundled. The server uses the standard package store
# (~/.local/share/OpenVPI/DiffScope_packages), so install voicebanks with
# `dspm install` (or the DiffScope app's package manager) before synthesizing.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PORT="${1:-13711}"

exec "$HERE/dssp/bin/dssp" serve \
    --host 127.0.0.1 \
    --port "$PORT" \
    --execution-provider cuda
STARTSH
chmod +x "$PKG/bin/start-dssp.sh"

# -------- 4a-bis. merge extra interpreter plugins (--plugins DIR) ----------
# Voicebanks can require inference-interpreter plugins the dssp build does not
# ship (custom G2P plugins, etc.). Merge a tree from an existing install into
# the package: add files only where the package lacks them; skip *.bak* files.
if [[ -n "$PLUGINS_DIR" ]]; then
    [[ -d "$PLUGINS_DIR" ]] || die "--plugins '$PLUGINS_DIR' is not a directory"
    PLUGINS_DIR="$(cd "$PLUGINS_DIR" && pwd)"
    DEST="$PKG/dssp/lib/plugins"
    added=0
    while IFS= read -r -d '' rel; do
        rel="${rel#./}"
        case "$rel" in *".bak"*) continue ;; esac
        if [[ ! -e "$DEST/$rel" ]]; then
            mkdir -p "$(dirname "$DEST/$rel")"
            cp -a "$PLUGINS_DIR/$rel" "$DEST/$rel"
            added=$((added+1))
        fi
    done < <(cd "$PLUGINS_DIR" && find . -type f -print0)
    log "merged $added extra plugin file(s) from $PLUGINS_DIR"
fi

# -------- 4b. system mode: swap in the source-built ORT runtime libs -------
ORT_RUNTIME_DIR="$(find "$PKG" -type d -path "*inferencedrivers/onnx/runtime/cuda" | head -1 || true)"
[[ -n "$ORT_RUNTIME_DIR" ]] || die "could not locate the staged ONNX runtime dir under $PKG"
if [[ "$CUDA_MODE" == "system" ]]; then
    log "replacing staged ORT runtime libs with the source-built (system CUDA $NVCC_VER) ones"
    swapped=0
    for so in "$ORT_SRC_LIBDIR"/libonnxruntime.so* "$ORT_SRC_LIBDIR"/libonnxruntime_providers_*.so*; do
        [[ -e "$so" ]] || continue
        base="$(basename "$so")"
        if [[ -e "$ORT_RUNTIME_DIR/$base" ]]; then
            cp -a "$so" "$ORT_RUNTIME_DIR/$base"
            swapped=$((swapped+1))
        fi
    done
    [[ "$swapped" -gt 0 ]] || warn "no source-built ORT libs matched names in $ORT_RUNTIME_DIR — inspect manually"
    log "swapped $swapped lib(s)"
fi

# -------- 4c. bundle unresolved runtime dependencies (both modes) ----------
# The shipped binaries NEED libraries that cmake --install does not copy
# (third-party C++ libs from vcpkg, and the CUDA/cuDNN runtime for the ORT
# provider). Resolve every unresolved NEEDED dep and bundle it next to its
# consumer (the dssp binary has RUNPATH $ORIGIN/../lib; the ORT CUDA provider
# has $ORIGIN), so the package is self-contained. Basic system libs (libc &
# friends) are never bundled. Anything unresolved is reported.
bundle_dir_libs() {
    local dir="$1"; shift
    local -a search=("$@")
    local pass base src sp dep so new resolved_total=0
    local -A missing=()
    for pass in 1 2 3 4 5 6; do
        local -A todo=()
        while read -r so; do
            while read -r dep; do
                case "$dep" in
                    linux-vdso.so*|libc.so*|libm.so*|libdl.so*|librt.so*|libpthread.so*|libstdc++.so*|libgcc_s.so*|ld-linux*) continue ;;
                esac
                base="$(basename "$dep")"
                [[ -e "$dir/$base" ]] || todo["$base"]=1
            done < <(objdump -p "$so" 2>/dev/null | awk '/NEEDED/{print $2}')
        done < <(find "$dir" "$dir/../bin" -maxdepth 1 -type f \( -name "*.so*" -o -name "dssp" \) 2>/dev/null)
        [[ "${#todo[@]}" -eq 0 ]] && break
        new=0
        for base in "${!todo[@]}"; do
            src=""
            for sp in "${search[@]}"; do
                [[ -n "$sp" && -e "$sp/$base" ]] && { src="$sp/$base"; break; }
            done
            if [[ -z "$src" ]]; then
                src="$(ldconfig -p 2>/dev/null | awk -v n="$base" '$1 == n {print $NF; exit}')"
            fi
            if [[ -n "$src" && -e "$src" ]]; then
                src="$(readlink -f "$src")"
                cp -a "$src" "$dir/$base"
                new=$((new+1)); resolved_total=$((resolved_total+1))
            else
                missing["$base"]=1
            fi
        done
        [[ "$new" -eq 0 ]] && break
    done
    if [[ "${#missing[@]}" -gt 0 ]]; then
        warn "unresolved runtime deps in $dir:"
        printf '    %s\n' "${!missing[@]}" | sort
        warn "  fix: place them in $dir, or provide them via a search dir and re-run"
    fi
    return 0
}

VCPKG_LIBDIR="$SRC/deps/vcpkg/installed/x64-linux/lib"
log "bundling third-party runtime deps into the package lib/"
bundle_dir_libs "$PKG/dssp/lib" "$VCPKG_LIBDIR"
log "bundling ORT runtime dependencies into the package"
if [[ -n "$BUNDLE_DIR" ]]; then
    bundle_dir_libs "$ORT_RUNTIME_DIR" "$BUNDLE_DIR" "$VCPKG_LIBDIR"
else
    bundle_dir_libs "$ORT_RUNTIME_DIR" "$VCPKG_LIBDIR"
fi

SRC_COMMIT="$(git -C "$SRC" rev-parse --short HEAD 2>/dev/null || echo unknown)"
cat > "$PKG/BUILD-INFO.json" <<INFO
{
  "built_utc": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "gpu_mode": "$CUDA_MODE",
  "system_nvcc": "${NVCC_VER:-none}",
  "system_cuda_root": "${CUDA_ROOT:-none}",
  "ort": $([[ "$CUDA_MODE" == "system" ]] && echo '"source-built baseline vcpkg onnxruntime[cuda] against system CUDA"' || echo '"pinned prebuilt ONNX Runtime CUDA 12.x payload (onnxruntime-builds port)"'),
  "source_commit": "$SRC_COMMIT",
  "warning_filter_patch": $([[ "$PATCH_APPLIED" == "1" ]] && echo true || echo false),
  "triplet": "x64-linux",
  "cmake": "$(cmake --version | head -1 | awk '{print $3}')",
  "ninja": "$(ninja --version)"
}
INFO

log "done. package tree: $PKG"
printf '    %s\n' "run it:        $PKG/bin/start-dssp.sh [port]"
printf '    %s\n' "build info:    $PKG/BUILD-INFO.json"

# ------------------------------- verify ----------------------------------
if [[ "$DO_VERIFY" == "1" ]]; then
    VERIFY_SCRIPT=""
    for v in "$SCRIPT_DIR/verify/cuda-synth-test.py" "$SRC/../verify/cuda-synth-test.py"; do
        [[ -f "$v" ]] && { VERIFY_SCRIPT="$v"; break; }
    done
    if [[ -z "$VERIFY_SCRIPT" ]]; then
        warn "--verify requested but no cuda-synth-test.py found; skipping"
    else
        log "starting staged server on port $VERIFY_PORT for verification"
        "$PKG/bin/start-dssp.sh" "$VERIFY_PORT" &
        SRV=$!
        trap 'kill "$SRV" 2>/dev/null || true' EXIT
        for _ in $(seq 1 60); do
            curl -sf -o /dev/null "http://127.0.0.1:$VERIFY_PORT/v1/arch" && break
            sleep 1
        done
        log "running synthesis check"
        if python3 "$VERIFY_SCRIPT" "$VERIFY_PORT"; then
            log "verification PASSED"
        else
            warn "verification FAILED (check GPU memory: LM Studio or other consumers can cause cudaErrorMemoryAllocation)"
        fi
        kill "$SRV" 2>/dev/null || true
        wait "$SRV" 2>/dev/null || true
        trap - EXIT
    fi
fi