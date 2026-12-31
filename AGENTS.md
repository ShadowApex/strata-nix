# Agent Instructions

## Code Guidelines

- After changing any `.nix` file, verify that the package still builds. Fix any
  errors or warnings. Iterate until the build is clean, then run `nixfmt` to
  ensure formatting is consistent.
- Do not deeply nest code. Keep it flat and easy to read where possible.
- Do not add superfluous comments. Basic doc comments are fine. Explanatory
  comments should be reserved for complex or non-intuitive logic. In those cases,
  keep comments short.
- Keep implementation as simple as possible.
- After making changes, review your code and look for opportunities to simplify
  or otherwise improve your changes.

Nix-specific:

- If `nixfmt` is not installed on the host, run it through nixpkgs:
  `nix shell nixpkgs#nixfmt --command nixfmt <file>`. The tree is not currently
  nixfmt-clean, so formatting a file you did not otherwise change produces
  unrelated churn — format the files you touched, or do formatting in its own
  commit.
- Every source is a hash-pinned `fetchurl`/`fetchFromGitHub`. Any change to a
  pin (version, tag, HF revision, llama.cpp commit) means re-pinning the hash:
  the first build reports the mismatch, or use
  `nix-prefetch-url --unpack <archive url>`.
- Keep the build network-free. Nothing may fetch at configure or build time; if
  a dependency is needed, pin it as a store path and pass the path in.

## Repository Structure

```text
flake.nix                          # wires the pins together and exposes packages.* (strata, strata-cuda, strata-tools, strata-dsv41-tools, strata-mtp and one strata-model-<size> per size) and nixosModules.strata
pkgs/by-name/st/strata/            # the engines and the assembly, in nixpkgs' by-name layout (this directory is what would move to nixpkgs)
  package.nix                      # the source pin, the builds, and the config the server reads; backend, hipArchs, cudaArchs, model and mtp are its parameters
  llama.cpp.nix                    # pinned llama.cpp, source-only store path, named in STRATA_GGUF_PY by the old GGUF model packages (since 0.2.16 the engine and tools vendor their own ggml/gguf-py)
pkgs/by-name/st/strata-tools/      # the pinned Strata tools tree (terminal/tools/ + the vendored gguf-py) the packs, the Qwen4 main-route conversion and the draft-layer extract run, at its own rev
pkgs/by-name/st/strata-dsv41-tools/  # the same at 0.2.4.2, pruned to tools/dsv41: the DeepSeek packs (kept for the unbuilt DSV41_* packages; 0.2.33 has no tools/dsv41)
pkgs/by-name/st/strata-mtp/        # the MTP draft layer: the pinned checkpoint shards plus the extract
pkgs/by-name/st/strata-model-<size>/  # one per size: qwen4-35b-a3b-balanced/ultra (the .strata file, PLE table, MTP sidecar - converted for the main engine at build time), nemochonk-nano-95b-a7b-ultra (the .strata pack, the DMTP5 draft shard, the raw tokenizer - no build-time conversion) and the older GGUF sizes (iq2-xs, q2-0, iq3-xxs, iq3-s, gyro-s, gyro-m, ds4-*): their GGUF files, their pack/tokenizer, their family mmproj
modules/services/strata.nix        # the services.strata NixOS module (the service as a systemd unit)
README.md                          # build/run/service usage, and the layout table
```

Since v0.2.33 the Strata source tree is `engine/` (the CMake project) + `terminal/` (the Python
tree: serve/, tools/, strata_control/, strata_cli/, data/, setup.py); the packages below read
those paths, never a root-level CMakeLists.txt or serve/.

The engine package is one output whose closure is the whole package — engines, Python server, model,
tokenizer, MTP draft layer, image encoders, GPU runtime. It is the assembly: real content for the
Python tree the server runs from (`terminal/` copied to the root), symlinks into the store paths the
stage derivations and the model package produce. With this output layout:

```text
bin/strata            the main engine (HIP or CUDA, per backend), the exe of every config but a
                      NemoChonk one: that assembly names bin/strata-nemochonk (the ncx target of
                      engine/src/nemochonk, built as its own stage) instead
bin/strata-device     the device probe (--list-devices); every assembly links it - serve runs it beside
                      the engine it starts
bin/strata-server     the Python server wrapper
bin/strata-vision     the image encoder (Strata's own vision tower), on the CPU: the fallback reader
bin/strata-vision-hip / bin/strata-vision-cuda   the same encoder on the GPU, the reader the config names
bin/BUILD.json        the engine version, backend, arch list, model size and family, picture readers and
                      hipBLASLt version actually compiled
bin/tuning/           the hipBLASLt prompt tables matching that version, for the archs that have one (HIP only)
etc/strata/strata.json  the config the server reads
pack/<name>           the packed model and the tokenizer derived from its GGUF metadata (symlink); absent for qwen4 and nemochonk
main/<build>/         the qwen4 conversion (symlink into the model package): <Tier>.gguf, pack/ (with
                      tokenizer/), profile.bin, mtp/rt/ — what the qwen4 config names
models/<name>         the pinned payload files (symlink); for qwen4 the .strata file, PLE table and MTP sidecar,
                      for nemochonk the .strata pack, the DMTP5 shard and the raw tokenizer/ folder
vision/               the pinned mmproj the image encoder reads (symlink); absent for qwen4 and nemochonk
mtp/rt                the packed MTP draft layer (symlink); absent for qwen4 (its draft layer is in main/)
                      and nemochonk (its DMTP5 shard is in models/)
data/expert-profile.bin
serve/ tools/ strata_control/ strata_cli/ strata.py requirements.txt
                      the upstream terminal/ Python tree, run from the store (real copies)
```

## Key Invariants

- The Strata source is **not** a flake input: the package fetches it itself with
  `fetchFromGitHub`, pinned to the tag matching `version`. A flake input named
  `strata` once shadowed the derivation built from it inside its own definition
  and recursed; do not reintroduce one.
- The tag and the engine's version are different numbers: v0.2.34 builds engine 0.1.84, and
  `bin/BUILD.json` carries the engine's, which the assembly reads out of `engine/CMakeLists.txt`'s
  `project(strata VERSION ...)` rather than hardcoding it. The server reads that file as the engine's
  version, and `setup.py` compares it against per-model minimums, so a hardcoded package version there
  would be wrong. The packages pin the tag, not the newest tag: pin a release only when it touches
  something this build copies or runs.
- `configurePhase = "true"` is deliberate: stdenv's default configure would run cmake with no flags, and
  the engine project must be configured with the backend flags in buildPhase (the ggml FetchContent days
  are over — the vendored tree makes a bare configure harmless but still wrong).
- The build is one derivation per stage so the expensive stages cache on their own. The engine and
  GPU-reader stages must stay `stdenv.mkDerivation`s with `propagatedBuildInputs = gpuLibs` (the ROCm or
  CUDA packages), which is what patches the RPATH; a `runCommand` would not.
- The NemoChonk engine (`engine/src/nemochonk`, the `ncx` target) builds as its own stage from the
  family's standalone CMake project — `engine/src/nemochonk/hip/` on HIP (`-DNC_HIP_ARCH`, the binary
  `strata-nemochonk` via its OUTPUT_NAME) and `engine/src/nemochonk/` on CUDA
  (`-DCMAKE_CUDA_ARCHITECTURES`, `-DNCX_FLEET_RPATH=OFF`, the binary `ncx`, renamed at install) — not
  through the main project's `NEMOCHONK_HIP` option: that path's `ncx_vision` links `CUDA::cudart`
  unconditionally, which cannot configure under HIP. Both projects read their version from
  `engine/CMakeLists.txt`'s `project(strata VERSION ...)` themselves. The assembly links
  `bin/strata-nemochonk` and the main engine stage's `bin/strata-device` (serve probes it beside the
  engine it starts), stages no hipBLASLt tables (ncx links hipBLAS, not hipBLASLt) and no vision
  binaries.
- The pack and the draft-layer extract are not stages of the engine package at all: they live in the model
  packages and `strata-mtp`, which take a pinned `strata-tools` store path as an argument and never see the
  engine's source. Nix is input-addressed, so a stage reading `${src}/terminal/tools/iq_pack.py` re-runs over
  ~67 GB on every engine release even when the script is byte-identical. Bumping `version` in the engine
  package leaves the model drvPaths, the pack drvPath and the mtp drvPath byte-identical; only the engines,
  the readers and the assembly change. `strata-tools` (v0.2.33) carries the `terminal/tools/` files the
  Flash-Next and Gyro packs, the Qwen4 main-route conversion and the checkpoint extract run (`iq_pack.py`,
  `strata_tokenizer.py`, `exit_with_parent.py`, the `qwen4_*` conversion tools,
  `gguf_reader.py`, `_paths.py` + the `strata_gguf*` modules, `mtp_*`), plus `terminal/data/`
  (draft_vocab.bin, qwen4_strp_ranks.bin), `terminal/strata_control/`
  (netpolicy, tls — `mtp_fetch.py` imports them at module level) and the vendored
  `engine/third_party/strata-gguf-py` that `_paths.py` probes for; the tree mirrors the source layout
  (`$out/terminal/...`, `$out/engine/...`) so those relative lookups resolve. The Qwen4 model package runs
  its main-route conversion from this pin (v0.2.34 dropped strata-q4-lite). `strata-dsv41-tools`
  stays at v0.2.4.2, the last tag with `tools/dsv41/`, for the kept-but-unbuilt DSV41_* packages.
- v0.2.34 has no `strata-dsv41` and no `strata-q4-lite` in any package (the release notes: all Qwen4
  tiers run the main engine): the engine stage builds `strata` + `strata-device` from `engine/`, and the
  Qwen4 config's `exe` is the main engine over the conversion its model package builds. The engine stage
  compiles it at `-DSTRATA_GEOMETRY=q4_lite` for a Qwen4 model: the kernels are compiled for one geometry
  (`engine/cmake/strata_geometry.cmake`), a Flash-Next-built engine refuses the Qwen4 GGUF at load
  (geometry mismatch, exit 1), and q4_lite is what compiles the `.strata` (Q4S) expert route, the loop
  adapter and the q4_opt paths in. The DSV41_* model packages stay in the tree but the assembly throws for
  `family = "deepseek41"`.
- The package passes no `-march`/`-mcpu` for the CPU kernels: `STRATA_PORTABLE=ON` turns off the
  `-march=native` detection, the AVX-512 and AVX2 kernels carry their own per-file `COMPILE_OPTIONS` and
  dispatch at runtime, and stdenv's default `-march=native` would bake the build machine into the store
  path. Since 0.2.16 a release engine links no ggml at all (it vendors `engine/third_party/strata-ggml` for
  its tests only), so there is no `-DSTRATA_GGML_DIR` and no `FetchContent`: `configurePhase = "true"` plus
  everything in buildPhase is still what keeps configure network-free.
- The config shape differs per family, and the model package decides it through its contract (`family`
  and the file names). A Qwen4 config is setup.py's `install_qwen4_main` for a .strata tier (v0.2.34's
  main route): `exe` at `bin/strata`, `args` with `--pack`/`--native <Tier>.gguf`/`--native-dense-gguf`
  /`--ple-gguf`/`--expert-profile` (all inside the model package's `main/<build>/` conversion), the main
  route's fixed run arguments `--ple-io direct --expert-cache auto --kv-grow --prefill 4096`, `--kv int8`,
  `--spec 2` and `--max-context 131072`, `arch qwen4exp_q4_lite` (the family's arch name, unchanged on
  the main route), the tokenizer folder at `main/<build>/pack/tokenizer`, and the draft layer as the
  config keys `qwen4_mtp` (the `main/<build>/mtp/rt` dir) + `qwen4_mtp_mode: "auto"` + `qwen4_mtp_spec: 2`
  (serve/qwen4_kind.py turns them into `--mtp <dir>` and the route's own `--spec` at the start, and
  strips or re-adds `--kv-grow` per card it finds at start — the config names it, the server decides).
  `drafting: "off"` is what setup writes into every Qwen4 config; it is not the MTP switch (the MTP is
  the mode word `qwen4_mtp_mode`). No vision section: the model packages
  fetch no Vision shard. A NemoChonk config is setup.py's `install_nemochonk` for an official pack:
  `exe` at `bin/strata-nemochonk`, `args` with `--model <pack>`/`--ctx`/`--dmtp5 <shard>` in
  `nemochonk_fit.pack_args`' order (ncx plans the tiers, the KV and the experts by itself and ignores
  unknown flags, so the RAM/VRAM split and the worker count are not named —
  `nemochonk_kind.engine_args` computes them at start), the raw tokenizer folder as `tokenizer` (the
  server's conversion fallback writes it under /tmp at start, the store being read-only), `sampling` the
  model card's three keys, the draft shard also as `nemochonk_dmtp5`, `drafting: "off"`, and no
  `engine_ready_s`: the server raises its own READY window to 1800 for this family. A Flash-Next / Gyro config
  is the resident-mode shape: `--pack`/`--native`/`--ple-gguf`/`--expert-profile`/`--mtp`/`--vision` and
  the `vision` section naming the GPU reader with the CPU one as `cpu_exe`. `--rope-scale`/`--yarn` are
  main-engine-only: the service writes no rope scaling for a qwen4 or nemochonk config — both models are
  native to 1048576 positions and no rope flags are ever added for them.
- The assembly keeps the `terminal/` Python tree as real copies (`serve/ tools/ strata_control/
  strata_cli/ strata.py requirements.txt`): `serve/server.py` takes `Path(__file__).resolve().parents[1]`
  as its root, so a symlinked `serve/` would point it at the wrong store path. Only the payloads are links,
  and the closure still contains them. The Python environment is terminal/requirements.txt's runtime set
  (jinja2, regex, psutil, pillow, jsonschema, truststore, numpy, pyyaml, tqdm, requests, zstandard); only the
  terminal's dashboards want `rich`/`textual`, which the server never imports.
- Store paths inside generated files must be real dependencies, not text. The
  package substitutes `@OUT@`/`@PY@` with `sed`; the service module builds its
  config with `runCommand` (a string read from the store at eval time carries no
  context and cannot be written back out).
- `etc/strata/strata.json` is read with plain `json.loads`, so nothing in it may
  be a comment; the explanation of the `vision` section lives in the Nix source.
- Images need both halves of the config, as `setup.py` writes them: the `vision` section makes the server
  spawn the encoder, and `--vision` in `args` is what makes the engine accept the `GENI` requests it sends.
  The server passes the config's `args` unchanged, so the flag belongs in the package's file.
- Since 0.2.16 the picture readers are Strata's own vision tower (`terminal/tools/vision`, no llama.cpp,
  mtmd or ggml inside): `bin/strata-vision` built plain (CPU, the fallback reader) and the GPU one built with
  `-DSTRATA_VISION_HIP=ON -DSTRATA_VISION_HIP_ARCHS="<the target list>"` (`bin/strata-vision-hip`) or
  `-DSTRATA_VISION_CUDA=ON -DCMAKE_CUDA_ARCHITECTURES="..."` (installed as `bin/strata-vision-cuda`). The
  config names the GPU one as `exe` with the CPU one as `cpu_exe`; `serve/vision_reader.py` falls back to the
  CPU reader when the GPU one cannot start, and `BUILD.json`'s `vision_archs` is how it knows the card is not
  covered. The GPU reader links hipBLAS (`roc::hipblas`, from `rocm.hipblas`) on HIP and cuBLAS on CUDA;
  the engine stage itself treats rocBLAS "not found" as a status (only the gfx103x solution table wants it),
  so rocBLAS stays out of `rocmLibs`.
- nixpkgs has no single `/opt/rocm` prefix: each ROCm package is its own store
  path, found through `CMAKE_PREFIX_PATH`, and the HIP compiler is
  `rocm.clr/bin/amdclang++`.
- On HIP the AMD engine package carries hipBLASLt prompt tables, and the assembly stages them with the
  source's own `tools/packaging/stage_tuning.py`: it reads the hipBLASLt version out of the headers it builds
  against (`${rocm.hipblaslt}`), copies `terminal/tools/hip/<arch>-hipblaslt-<version>.txt` for the target
  archs into `bin/tuning/`, and writes that version to `BUILD.json` as `hipblaslt_version`. Do not
  hand-copy the tables: a table's solution ids are valid for one architecture family and one hipBLASLt
  version, and the engine refuses a mismatch; an arch without a table keeps plain hipBLAS (the script says
  so, it is not an error). The server looks for `tuning/` only for a config whose `exe` is
  `component:strata-engine`, which this package does not use, so `bin/strata-server` asks
  `strata_control/hipblaslt_tuning.py` which table fits the card it finds and exports
  `STRATA_HIPBLASLT_TUNING`. It stays off unless the run config says `"hipblaslt_table": true`
  (`services.strata.hipblasltTable` writes it; a `STRATA_HIPBLASLT_TABLE` environment switch overrides the
  config), because a table changes the prompt's floating-point sums. The engine also searches for `tuning/`
  beside the executable it was started as (`/proc/self/exe`) — keep the tables out of the engine and
  GPU-reader derivations: their `bin/` entries are symlinks in the assembly, so that search resolves to the
  stage's own bin and staging tables there would silently turn the opt-in on.
- `backend`, `hipArchs`, `cudaArchs`, `model` and `mtp` are the caller-visible knobs. `backend` is `"hip"`
  (default, ROCm) or `"cuda"` (NVIDIA, `cudaPackages`; the CUDA stages build with
  `cudaPackages.backendStdenv` because nvcc needs its supported host gcc). `hipArchs` is a list (or a
  `;`-joined string) validated by the source's own `engine/cmake/hip_backend.cmake` — gfx1100 and gfx1201
  (RX 9070 / 9070 XT) by the maintainers, gfx1101 / gfx1200 / gfx1151 by their owners, the rest build with
  a warning — and `cudaArchs` the sm_ list for CUDA; both are recorded in `bin/BUILD.json`. Nothing patches
  hip_backend.cmake: the arch list this repository used to carry in `hip_backend.patch` landed upstream in
  `v0.1.40`. The GGML MMQ prompt path is gone as a knob: since 0.2.16 every CUDA/HIP build compiles Strata's
  own prompt kernels, so there is no `prefillMmq` parameter anymore.
- Each size is its own by-name package. `services.strata.model` is a size string (`"QWEN4_35B_A3B_BALANCED"`)
  and the module maps it to `pkgs/by-name/st/strata-model-qwen4-35b-a3b-balanced/` — the engine package takes a
  model *package*, never a string, because a by-name package may only use its function arguments and cannot
  go looking for its siblings. Each model package carries its own pins and exposes `passthru.strata` as the
  contract the assembly reads: `size`, `packName`, `modelName`, `minEngine`, `ram`, `download`,
  `memoryNote`, `shard1`, `ple`, the `shards` store path, plus `family` — and for the GGUF lines the
  `pack`/`mmprojName`/`mmprojDir` paths, for the qwen4 line `mtpFile` and the conversion's `build`
  (the `main/<build>/` element) and `ggufName` (`<Tier>.gguf`, what `build_of_converted_file` reads),
  for the nemochonk line `dmtp5File`.
  A model package with no `family` is a
  Flash-Next one. The assembly links `${model}/shards` (and `${model}/pack`, `${model}/mmproj` for the GGUF
  lines) and `${mtp}` when given, and fails the build when the engine is older than `minEngine` (setup.py's
  `MIN_ENGINE`). It refuses an `mtp` beside a qwen4 or nemochonk model rather than fetching the 55 GB
  checkpoint extract the engine never reads (the Qwen4 sidecar and the NemoChonk DMTP5 shard are in the
  model packages), and throws for `deepseek41`. Switching size
  rebuilds the assembly alone: the engines, both encoders and the draft layer stay cached.
- What differs between the model lines is written in each model package, mirroring `setup.py`'s
  `FAMILIES`/`MODELS`/`QWEN4_FAMILIES`: the repository and its pinned revision, the published file names
  (the qwen4 .strata tiers and the PTQ sidecar are published under their `-v3` / `-ptq-` names and pinned
  under their local ones), and any extra pack flag. It repeats per file rather than living in one shared
  table because a `by-name` package may only use its function arguments; the mmproj pin repeats the same
  way and collapses to one store path. Shard 2 is byte-identical in every GSQ-RCO size (the PLE table alone),
  so every size pins the same file. Gyro (agentionai's trellis TQ quants) is one GGUF that holds the n-gram
  table, so `--ple-gguf` points at the same file as `--native`, its pack needs `--compat-bf16`, and its
  `experts.bin` is marked v5 with a `hadamard.txt` beside it. The qwen4-35b-a3b-balanced package pins
  `Qwen4-35B-A3B-Balanced-v3.strata`, `Qwen4-35B-A3B-PLE-Q4.gguf` (setup's default table) and
  `Qwen4-35B-A3B-MTP-ptq-e45bb9529f2e.strata` from
  `strata-engine/Qwen4-35B-A3B-Strata`, all at the revision `strata_control/qwen4_family.py` pins; the
  Vision shard and the Loop file are opt-in upstream and unused here, so they are not
  fetched. The package converts the tier for the main engine at build time, the steps of setup.py's
  `qwen4_main_prepare` (Q4S_ROT=0): `qwen4_strata_to_gguf.py --strata ... --hf-dir ... --ple-gguf ...`
  writes the dense half as `<Tier>.gguf` (the experts stay in the .strata, whose absolute path the GGUF
  carries in `qwen4exp.strata_experts`), `iq_pack.py --compat-bf16` cuts the pack (its `tokenizer/` comes
  from the converted GGUF via `strata_tokenizer.py`, so the standalone extract_hf step is gone; the four
  published tokenizer files ride in as the `--hf-dir`, laid out per `qwen4_family.HF_DIR_LAYOUT`),
  `qwen4_strata_pack_fix.py --q4s --strata ...` rewrites `native_experts.txt` in the v6 Q4S layout,
  `terminal/data/qwen4_strp_ranks.bin` is the calibrated profile, and `qwen4_mtp_strata_rt.py` builds the
  draft layer (`mtp/rt/`). The output is `main/<build>/` in the layout `qwen4_family.main_paths` names,
  and the package takes `strataTools` for the conversion and nothing else.
- The DSV41_* packages stay in the tree for reference but are commented out of the flake outputs and out of
  the module's `services.strata.model` enum: v0.2.33 removed the engine they need.
- `llama.cpp.nix` is `import`ed by the flake and the service module and passed to the old GGUF model
  packages as `strataLlamaCpp` (their `STRATA_GGUF_PY` env). Since 0.2.16 the engine and the tools no
  longer read it — the engine vendors `engine/third_party/strata-ggml` and the tools pin carries
  `engine/third_party/strata-gguf-py` — so it is a leftover reference, kept because the by-name rule says
  a package may only use its function arguments, so it would have to become its own `by-name` entry to be
  upstreamed. `strata-tools`, `strata-mtp` and the model packages already follow that rule: they take
  `strataTools` and `strataLlamaCpp` as arguments, which the flake and the module pass in.
- The model and draft-layer packages carry `unfreeRedistributable` meta (the Qwen Community License, and
  DeepSeek's model license for the `ds4-*` packages), so anything building them needs unfree allowed; this
  flake imports nixpkgs with `config.allowUnfree = true` and a consumer's configuration needs the same. The
  engine, the readers and the tools pins stay MIT.
- The output is read-only: the service can write only to `services.strata.stateDir`
  (`/var/lib/strata`). The service's generated config adds a `log` key under `stateDir`
  (`strata-engine.log`), the engine's stderr - its reason for any start failure, which the server's
  EngineDied then quotes - instead of `/dev/null`; `extraConfig.log = null` turns it off. The GPU is
  reached through the kernel driver, so the unit keeps `/dev/kfd` and `/dev/dri` visible (no
  `PrivateDevices`), needs the `render`/`video` groups and unlimited memlock, and has no start timeout.
- `x86_64-linux` only: the flake defines no other system and the package's
  `platforms` say so.

```sh
nix build .#strata                 # the HIP assembly: engines + server, plus the model's ~37 GB of downloads
nix build .#strata-cuda            # the same assembly for NVIDIA (CUDA)
nix build .#strata.passthru.engine # the compile stages alone (also .vision, .visionGpu): no model downloads
nix build .#strata --dry-run       # does this change invalidate the derivation? (nothing printed = cached)
nix run .#strata -- --help         # the engine's usage, from the store (no GPU needed)
nix flake check --no-build         # eval only: checks the derivations and the NixOS module

# the server's own plumbing without a GPU or a model: --engine mock answers from the config's tokenizer
nix shell .#strata --command strata-server --engine mock --port 8321
```

Plain `nix flake check` builds the package, so use `--no-build` for the quick
check.

A change to a GGUF model package's recipe re-runs its pack over ~67 GB of model data; a change to a pin
re-downloads. An engine release touches neither: the packs, the Qwen4 conversion and the extract run the
tools pin, which is pinned apart from the engine's tag. Check with `--dry-run` before starting a rebuild.

```sh
# another card or NVIDIA: backend, hipArchs/cudaArchs are callPackage parameters of the engine package.
# Use the flake's locked nixpkgs, not <nixpkgs>: another nixpkgs means another ROCm/CUDA, and a hipBLASLt
# table is valid for one version only.
nix build --impure --expr 'let f = builtins.getFlake (toString ./.); pkgs = import f.inputs.nixpkgs { system = "x86_64-linux"; config.allowUnfree = true; }; p = f.packages.x86_64-linux; in pkgs.callPackage ./pkgs/by-name/st/strata/package.nix { backend = "hip"; hipArchs = [ "gfx1201" ]; model = p.strata-model-qwen4-35b-a3b-balanced; mtp = null; }'

# another model size: the payload alone (its downloads and its pack, no engine), then assemble over it
nix build .#strata-model-qwen4-35b-a3b-balanced
nix build --impure --expr 'let f = builtins.getFlake (toString ./.); pkgs = import f.inputs.nixpkgs { system = "x86_64-linux"; config.allowUnfree = true; }; p = f.packages.x86_64-linux; in pkgs.callPackage ./pkgs/by-name/st/strata/package.nix { model = p.strata-model-iq3-s; mtp = p.strata-mtp; }'

# re-pin a hash after changing a pin
nix-prefetch-url --unpack https://github.com/Niko1221/Strata/archive/v<version>.tar.gz

# formatting
nix shell nixpkgs#nixfmt --command nixfmt flake.nix pkgs/by-name/st/strata/package.nix
```

There are no tests or CI in this repository. The NixOS module is exercised by
evaluating it in a consumer flake (`nixosModules.strata` +
`services.strata.enable = true`); runtime behaviour needs a real GPU.
