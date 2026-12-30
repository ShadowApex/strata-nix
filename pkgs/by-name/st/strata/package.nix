# Strata: the inference engines, their Python server and the image encoders, assembled over a model
# package. One derivation per stage so the expensive ones cache on their own, and the model package is
# passed in: an engine release never re-runs a model's pack, and a model change rebuilds nothing
# compiled.
#
# Since v0.2.33 the source tree is engine/ (the CMake project) + terminal/ (the Python tree), and one
# build carries the main `strata` engine plus `strata-device` and the two picture readers. v0.2.34 dropped
# the Qwen4-35B-A3B shape engine strata-q4-lite: the Qwen4 builds run the main engine over the conversion
# their model package builds (the dense GGUF, the pack, the expert profile and the draft layer), compiled at
# the q4_lite geometry the shape's kernels are built for. The DeepSeek-V4.1-Flash binary (strata-dsv41) was
# gone upstream since v0.2.33; v0.2.46 restores the source behind STRATA_BUILD_DSV41 (off by default, which
# this package leaves off) and still has no tools/dsv41, so the DSV41_* model packages stay unserved.
#
#   pkgs.callPackage ./pkgs/by-name/st/strata/package.nix { backend = "hip"; hipArchs = [ "gfx1201" ]; model = pkgs.strata-model-qwen4-35b-a3b-balanced; mtp = null; }
#
# backend is "hip" (AMD, ROCm from nixpkgs, default) or "cuda" (NVIDIA, cudaPackages): it picks the
# compiler, the GPU libraries and the architecture list (hipArchs = gfx targets, cudaArchs = sm
# targets). model and mtp reach the config and the closure: pass mtp = null for the Qwen4 family, whose
# draft layer ships inside its model package.

{
  lib,
  stdenv,
  runCommand,
  cmake,
  ninja,
  fetchFromGitHub,
  rocmPackages,
  cudaPackages,
  python3,
  backend ? "hip",
  hipArchs ? [
    "gfx1100"
    "gfx1151"
    "gfx1201"
  ],
  cudaArchs ? [
    "80"
    "90"
    "120"
  ],
  model,
  mtp ? null,
}:
let
  rocm = rocmPackages;
  cuda = cudaPackages;

  backendName =
    assert lib.assertMsg (
      backend == "hip" || backend == "cuda"
    ) "strata: backend must be \"hip\" or \"cuda\", got \"${backend}\"";
    backend;
  isHip = backendName == "hip";

  # The repository tag. The engine's own version is a separate number, read out of engine/CMakeLists.txt
  # below and carried in BUILD.json, because that is what the server compares against a model's minimum.
  version = "0.2.46";

  # A ";"-joined string is accepted too, the form CMake and the source's scripts take. The HIP list is
  # validated by the source's own engine/cmake/hip_backend.cmake: gfx1100 and gfx1201 (RX 9070 / 9070
  # XT) by the maintainers, gfx1101 / gfx1200 / gfx1151 by their owners, the rest build with a warning.
  archList =
    let
      raw = if isHip then hipArchs else cudaArchs;
    in
    if builtins.typeOf raw == "string" then lib.splitString ";" raw else raw;
  archString = lib.concatStringsSep ";" archList;

  # Pinned to the tag matching version. A tag change means re-pinning the unpacked archive's hash: the
  # first build reports the mismatch, or use nix-prefetch-url --unpack <archive url>.
  src = fetchFromGitHub {
    owner = "Niko1221";
    repo = "Strata";
    rev = "v${version}";
    hash = "sha256-rlf+sVqvUsJdxXKgMapM0fdUL9P0WsQlkJ0fOHIoWVY=";
  };

  # What the server imports outside the stdlib: the runtime set of terminal/requirements.txt (jinja2 chat
  # templates, regex tokenizer, psutil RAM telemetry, pillow image formats, jsonschema response_format,
  # truststore host CAs, numpy/pyyaml/tqdm/requests/zstandard for the control and tooling modules). rich
  # and textual are absent on purpose - only the terminal's dashboards import them.
  python = python3.withPackages (p: [
    p.jinja2
    p.regex
    p.psutil
    p.pillow
    p.jsonschema
    p.truststore
    p.numpy
    p.pyyaml
    p.tqdm
    p.requests
    p.zstandard
  ]);

  # ---- the payload: the model package and the MTP draft layer --------------------------------
  m =
    model.passthru.strata
      or (throw "the model passed to the Strata package must be one of the strata-model-* packages: it carries no passthru.strata, so the assembly cannot name its files");

  # The Qwen4-35B-A3B family runs the main engine over its model package's conversion; the Flash-Next /
  # Gyro families run it over their pack. This build carries no strata-q4-lite and no strata-dsv41.
  family =
    let
      f = m.family or "qwen35_ista";
    in
    if f == "deepseek41" then
      throw "this Strata package builds no strata-dsv41 engine: the DSV41_* model packages stay in the tree but cannot be served at this version"
    else
      f;
  isQwen4 = family == "qwen4";

  # Refused rather than quietly dropped, so a caller who pairs a draft layer with the wrong family finds out.
  mtpLink =
    if mtp == null then
      ""
    else if isQwen4 then
      throw "${m.size} is Qwen4-35B-A3B: its draft layer (Qwen4-35B-A3B-MTP.strata) ships inside the model package, so pass mtp = null to the Strata package"
    else
      ''
        mkdir -p $out/mtp
        ln -s ${mtp} $out/mtp/rt
      '';

  # The context setup.py writes for the family: qwen4_fit.DEFAULT_CONTEXT for a .strata tier, the
  # Flash-Next default otherwise. The server's own READY default (900) fits both.
  maxContext = 131072;
  engineReady = 900;

  # The substitutions below run for both config shapes, and a GGUF model package carries none of the
  # conversion names, so they have to resolve to empty strings rather than nulls.
  orEmpty = v: if v == null then "" else v;
  shard1 = orEmpty (m.shard1 or null);
  plePath = orEmpty (m.ple or null);
  mmprojName = orEmpty (m.mmprojName or null);
  mainBuild = orEmpty (m.build or null);
  mainGguf = orEmpty (m.ggufName or null);

  # The payload links and the staged profile, per family. Nix builds the script text rather than bash
  # testing it: a `${null}` inside a branch bash would skip is still interpolated. The expert profile is
  # copied out rather than left in the pack folder, because $out/pack is a symlink into the read-only
  # model package and the config can only name it with --expert-profile.
  payloadLinks =
    (lib.optionalString isQwen4 ''
      ln -s ${model}/main $out/main
    '')
    + (lib.optionalString (!isQwen4) ''
      ln -s ${model}/pack $out/pack/${m.packName}
      mkdir -p $out/data
      cp ${src}/terminal/data/expert-profile.bin $out/data/
    '')
    + (lib.optionalString ((m.mmprojDir or null) != null && !isQwen4) ''
      ln -s ${m.mmprojDir} $out/vision
    '')
    + mtpLink;

  # BUILD.json's picture-reader section: the keys setup.py writes for a GPU engine with a GPU reader, and
  # the server reads vision_archs to decide whether that reader covers the card it found. The Qwen4
  # package fetches no Vision shard, so its config names no reader.
  buildJsonVision = lib.optionalString (!isQwen4) ''
    "vision": "gpu",
    "vision_archs": [${lib.concatStringsSep ", " (map (a: "\"${a}\"") archList)}],
    "vision_gpu": "${if isHip then "strata-vision-hip" else "strata-vision-cuda"}",
    "vision_cpu": "strata-vision",
  '';

  # ---- the backend: HIP from rocmPackages, CUDA from cudaPackages ----------------------------
  # nixpkgs has no single /opt/rocm prefix: each ROCm package is its own store path, found by CMake's
  # find_package(... CONFIG) through CMAKE_PREFIX_PATH. clr carries the HIP compiler (bin/amdclang++)
  # and the hip CMake config; rocBLAS stays out of the engine (engine/cmake/backends/hip.cmake treats
  # "not found" as a status, it is only the gfx103x solution table).
  rocmLibs = [
    rocm.clr
    rocm.hipblas
    rocm.hipblaslt
    rocm.hipblas-common
    rocm.rocm-core
    rocm.rocm-comgr
    rocm.rocm-runtime
    rocm.hip-common
  ];
  cudaLibs = [
    cuda.cuda_cudart
    cuda.libcublas
  ];
  gpuLibs = if isHip then rocmLibs else cudaLibs;
  # nvcc's host compiler must be one it supports: the CUDA stages build with cudaPackages.backendStdenv.
  gpuStdenv = if isHip then stdenv else cuda.backendStdenv;

  engineFlags = [
    "-DCMAKE_BUILD_TYPE=Release"
    "-DSTRATA_BUILD_TESTS=OFF"
    # the build machine is not the target PC, so no -march=native baked into the store path
    "-DSTRATA_PORTABLE=ON"
    # the optional shape engines this flake never serves
    "-DSTRATA_BUILD_INKLING=OFF"
    "-DSTRATA_BUILD_INKLING2=OFF"
  ]
  # the Qwen4 tiers are the q4_lite geometry: the kernels are compiled for one shape and an engine built for
  # Flash-Next refuses their GGUF at load; q4_lite also compiles the .strata (Q4S) expert route in
  ++ lib.optionals isQwen4 [ "-DSTRATA_GEOMETRY=q4_lite" ]
  ++ (
    if isHip then
      [
        "-DSTRATA_ENABLE_HIP=ON"
        "-DSTRATA_ENABLE_CUDA=OFF"
        # the HIP driver, for the .cu sources hip_backend.cmake relabels to the HIP language
        "-DCMAKE_HIP_COMPILER=${rocm.clr}/bin/amdclang++"
        # quoted: the ";" list separator is a bash command separator in buildPhase
        "-DCMAKE_HIP_ARCHITECTURES='${archString}'"
        "-DCMAKE_PREFIX_PATH=${lib.makeSearchPath ":" rocmLibs}"
      ]
    else
      [
        "-DSTRATA_ENABLE_CUDA=ON"
        "-DSTRATA_ENABLE_HIP=OFF"
        "-DCMAKE_CUDA_ARCHITECTURES='${archString}'"
        "-DCUDAToolkit_ROOT=${cuda.cudatoolkit}"
        "-DCMAKE_PREFIX_PATH=${lib.makeSearchPath ":" ([ cuda.cudatoolkit ] ++ cudaLibs)}"
      ]
  );
  cmakeFlags = builtins.concatStringsSep " " engineFlags;

  # ---- the engine: what the target list reaches, together with the device probe --------------
  engine = gpuStdenv.mkDerivation {
    pname = "strata-engine";
    inherit version src;
    nativeBuildInputs = [
      cmake
      ninja
    ]
    ++ lib.optionals (!isHip) [
      cuda.cudatoolkit
      cuda.cuda_nvcc
    ];
    # deliberate: stdenv's default configure would run cmake with no flags, so everything happens in buildPhase
    configurePhase = "true";
    buildPhase = ''
      cmake -S engine -B build -G Ninja ${cmakeFlags}
      ninja -C build strata strata-device
    '';
    installPhase = ''
      mkdir -p $out/bin
      for exe in strata strata-device; do
        install -m 755 build/$exe $out/bin/$exe
      done
    '';
    # stdenv patches the GPU store paths into the RPATH here, which is what the engine needs at run time
    propagatedBuildInputs = gpuLibs;
  };

  # ---- the image encoders: since 0.2.16 Strata's own vision tower, no llama.cpp inside ----------
  # Built without a GPU target list for the CPU reader, so the arch list does not rebuild it; the GPU
  # reader (HIP or CUDA, one program) is a separate stage. CMake refuses STRATA_VISION_CUDA and
  # STRATA_VISION_HIP in one build, which is what keeps the CPU reader non-GPU.
  visionFlags = [
    "-DCMAKE_BUILD_TYPE=Release"
    "-DSTRATA_PORTABLE=ON"
    "-DSTRATA_VISION_CUDA=OFF"
    "-DSTRATA_VISION_HIP=OFF"
  ];
  visionGpuName = if isHip then "strata-vision-hip" else "strata-vision-cuda";
  visionGpuFlags =
    visionFlags
    ++ (
      if isHip then
        [
          "-DSTRATA_VISION_HIP=ON"
          "-DSTRATA_VISION_HIP_ARCHS='${archString}'"
          "-DCMAKE_HIP_COMPILER=${rocm.clr}/bin/amdclang++"
          "-DCMAKE_PREFIX_PATH=${lib.makeSearchPath ":" rocmLibs}"
        ]
      else
        [
          "-DSTRATA_VISION_CUDA=ON"
          "-DCMAKE_CUDA_ARCHITECTURES='${archString}'"
          "-DCUDAToolkit_ROOT=${cuda.cudatoolkit}"
          "-DCMAKE_PREFIX_PATH=${lib.makeSearchPath ":" ([ cuda.cudatoolkit ] ++ cudaLibs)}"
        ]
    );

  visionBin = stdenv.mkDerivation {
    pname = "strata-vision-engine";
    inherit version src;
    nativeBuildInputs = [
      cmake
      ninja
    ];
    configurePhase = "true";
    buildPhase = ''
      cmake -S terminal/tools/vision -B build -G Ninja ${builtins.concatStringsSep " " visionFlags}
      ninja -C build strata-vision
    '';
    installPhase = ''
      mkdir -p $out/bin
      install -m 755 build/bin/strata-vision $out/bin/strata-vision
    '';
  };

  # The GPU picture reader: the same project with STRATA_VISION_HIP / STRATA_VISION_CUDA, whose output
  # is renamed (strata-vision-hip) or installed under the cuda name. propagatedBuildInputs is what puts
  # the GPU libraries in its RPATH.
  visionGpu = gpuStdenv.mkDerivation {
    pname = "strata-vision-gpu";
    inherit version src;
    nativeBuildInputs = [
      cmake
      ninja
    ]
    ++ lib.optionals (!isHip) [
      cuda.cudatoolkit
      cuda.cuda_nvcc
    ];
    configurePhase = "true";
    buildPhase = ''
      cmake -S terminal/tools/vision -B build -G Ninja ${builtins.concatStringsSep " " visionGpuFlags}
      ninja -C build strata-vision
    '';
    installPhase = ''
      mkdir -p $out/bin
      install -m 755 build/bin/${
        if isHip then "strata-vision-hip" else "strata-vision"
      } $out/bin/${visionGpuName}
    '';
    propagatedBuildInputs = gpuLibs;
  };

  # The config the server reads. The @...@ tokens are substituted with sed below so the store paths inside
  # the file are dependencies of this derivation rather than text.
  jsonList =
    items: "[\n        " + lib.concatStringsSep ",\n        " (map (a: "\"${a}\"") items) + "\n      ]";

  configJson =
    if isQwen4 then
      # setup.py's install_qwen4_main for a .strata tier (qwen4_family.main_engine_args): --pack,
      # --native and --native-dense-gguf (the model package's conversion), --ple-gguf, --expert-profile,
      # the main route's fixed run arguments, --kv int8, --spec 2 and --max-context. The MTP draft layer
      # is config keys the server turns into --mtp <dir> and the route's own --spec at the start
      # (serve/qwen4_kind.py), and --kv-grow is stripped or re-added per card at start the same way, so
      # the config names it and the server decides. The engine takes no pictures here: the model packages
      # fetch no Vision shard.
      ''
        {
          "exe": "@OUT@/bin/strata",
          "args": ${
            jsonList [
              "--pack"
              "@OUT@/main/@BUILD@/pack"
              "--native"
              "@OUT@/main/@BUILD@/@GGUF@"
              "--native-dense-gguf"
              "@OUT@/main/@BUILD@/@GGUF@"
              "--ple-gguf"
              "@OUT@/models/@MODEL@/@PLE@"
              "--expert-profile"
              "@OUT@/main/@BUILD@/profile.bin"
              "--ple-io"
              "direct"
              "--expert-cache"
              "auto"
              "--kv-grow"
              "--prefill"
              "4096"
              "--kv"
              "int8"
              "--spec"
              "2"
              "--max-context"
              "@MAXCTX@"
            ]
          },
          "cwd": "@OUT@",
          "tokenizer": "@OUT@/main/@BUILD@/pack/tokenizer",
          "model_name": "@MODEL_NAME@",
          "arch": "qwen4exp_q4_lite",
          "backend": "@BACKEND@",
          "drafting": "off",
          "env": { "STRATA_PREFILL_CPU_SHARE": "auto" },
          "qwen4_mtp": "@OUT@/main/@BUILD@/mtp/rt",
          "qwen4_mtp_mode": "auto",
          "qwen4_mtp_spec": 2,
          "engine_ready_s": @READY@
        }
      ''
    else
      # setup.py's config shape for the low-RAM resident mode: the experts the GPU does not hold live in
      # RAM, the PLE n-gram table stays on disk, and the KV cache is int8 at the full context. Images
      # need both halves: the "vision" section makes the server spawn the encoder, and "--vision" in args
      # is what makes the engine accept the requests it sends. "model" is shard 1, with shard 2 beside it
      # under its published names - how the engine resolves a split GGUF. JSON, so nothing in it may be
      # commented.
      ''
        {
          "exe": "@OUT@/bin/strata",
          "args": [
            "--pack", "@OUT@/pack/@PACK@",
            "--native", "@OUT@/models/@MODEL@/@S1@",
            "--ple-gguf", "@OUT@/models/@MODEL@/@PLE@",
            "--expert-profile", "@OUT@/data/expert-profile.bin",
            "--expert-cache", "auto",
            "--prefill", "auto",
            "--spec", "4",
            "--spec-min-p", "0.5",
            "--mtp", "@OUT@/mtp/rt",
            "--max-context", "@MAXCTX@",
            "--kv", "int8",
            "--resident-experts",
            "--vision"
          ],
          "cwd": "@OUT@",
          "tokenizer": "@OUT@/pack/@PACK@/tokenizer",
          "model_name": "@MODEL_NAME@",
          "backend": "@BACKEND@",
          "env": { "STRATA_RESIDENT_PIN": "0" },
          "vision": {
            "exe": "@OUT@/bin/${visionGpuName}",
            "cpu_exe": "@OUT@/bin/strata-vision",
            "mmproj": "@OUT@/vision/@MMPROJ@",
            "model": "@OUT@/models/@MODEL@/@S1@",
            "gpu": true,
            "max_tokens": 1024
          }
        }
      '';
in
runCommand "strata-${m.size}-${version}-${backendName}"
  {
    meta = with lib; {
      description = "The Strata ${backendName} engine (${archString}), the Python server and the image encoders, with the ${m.size} model (~${m.download} GB)${
        if isQwen4 then
          ": its .strata file, PLE table and MTP sidecar, converted for the main engine at build time"
        else
          ": its pack, the MTP draft layer (~55 GB) and the mmproj vision encoder (~0.9 GB)"
      }: the assembly of the stage derivations above and the model package, whose closure is the whole package";
      homepage = "https://github.com/Niko1221/Strata";
      license = licenses.mit;
      platforms = [ "x86_64-linux" ];
      # `nix run .#strata -- --help` prints the engine's usage without a GPU
      mainProgram = "strata";
    };
    # the compile stages on their own, so a version bump can be checked without the model downloads
    # (nix build .#strata.passthru.engine)
    passthru = {
      inherit engine;
      vision = visionBin;
      visionGpu = visionGpu;
      inherit model mtp;
    };
  }
  ''
    # serve/server.py resolves symlinks for its ROOT (Path(__file__).resolve().parents[1]), so the Python
    # tree it runs from is real content here; only the payloads are links into their own store paths.
    mkdir -p $out/bin $out/etc/strata $out/models $out/pack
    cp -a ${src}/terminal/serve ${src}/terminal/tools ${src}/terminal/strata_control ${src}/terminal/strata_cli ${src}/terminal/strata.py ${src}/terminal/requirements.txt $out/
    ln -s ${model}/shards $out/models/${m.size}
    ${payloadLinks}
    ln -s ${engine}/bin/strata $out/bin/strata
    ln -s ${engine}/bin/strata-device $out/bin/strata-device
    # only the families with an mmproj have a picture reader to link: a Qwen4 tier names none, and the
    # GPU reader's BLAS library would ride along in a package that can never start it.
    ${lib.optionalString (!isQwen4) ''
      ln -s ${visionBin}/bin/strata-vision $out/bin/strata-vision
      ln -s ${visionGpu}/bin/${visionGpuName} $out/bin/${visionGpuName}
    ''}

    cat > $out/etc/strata/strata.json <<'EOF'
    ${configJson}
    EOF
    sed -i -e "s|@OUT@|$out|" -e "s|@MODEL@|${m.size}|" -e "s|@PACK@|${m.packName or m.size}|" -e "s|@MODEL_NAME@|${m.modelName}|" -e "s|@S1@|${shard1}|" -e "s|@PLE@|${plePath}|" -e "s|@BUILD@|${mainBuild}|" -e "s|@GGUF@|${mainGguf}|" -e "s|@MMPROJ@|${mmprojName}|" -e "s|@MAXCTX@|${toString maxContext}|" -e "s|@READY@|${toString engineReady}|" -e "s|@BACKEND@|${backendName}|" $out/etc/strata/strata.json
    # "version" is the engine's own number, read out of the source it was built from rather than this
    # package's version, because the two move apart. setup.py compares it against a model's minimum and
    # reads up to four components.
    engineVersion=$(sed -n 's/^[[:space:]]*project(strata VERSION \([0-9.]*\).*/\1/p' ${src}/engine/CMakeLists.txt | head -1)
    # the same check setup.py makes before writing a config: fail the build rather than ship an engine
    # that reads a newer pack as noise.
    if [ "$(printf '%s\n%s\n' "$engineVersion" "${m.minEngine}" | sort -V | head -1)" != "${m.minEngine}" ]; then
      echo "the engine is $engineVersion but the ${m.size} pack needs at least ${m.minEngine}" >&2
      exit 1
    fi
    cat > $out/bin/BUILD.json <<'EOF'
    {
      "version": "@ENGINE_VERSION@",
      "backend": "${backendName}",
      "archs": [${lib.concatStringsSep ", " (map (a: "\"${a}\"") archList)}],
      "model": "${m.size}",
      "family": "${family}",
      ${buildJsonVision}
      "engine": "strata"
    }
    EOF
    sed -i "s|@ENGINE_VERSION@|$engineVersion|" $out/bin/BUILD.json
    # A table's solution ids are valid for one architecture family and one hipBLASLt version, so upstream's
    # own staging script reads the version from the headers built against and copies only matching tables.
    # Keep them out of the engine derivation: bin/strata is a symlink, so the engine's search beside the
    # executable it was started as resolves into the engine stage's bin, and tables there would silently turn
    # one on.
    ${lib.optionalString isHip ''
      PYTHONDONTWRITEBYTECODE=1 ${python}/bin/python3 ${src}/tools/packaging/stage_tuning.py --stage $out/bin --archs "${archString}" --rocm ${rocm.hipblaslt}
    ''}
    # The card is only known at start, so the wrapper asks the server's own chooser which shipped table fits.
    # Opt-in: STRATA_HIPBLASLT_TABLE=on, or "hipblaslt_table": true in the config.
    cat > $out/bin/strata-server <<'EOF'
    #!/bin/sh
    export STRATA_ROOT="@OUT@"
    export PYTHONNOUSERSITE=1
    cd "$STRATA_ROOT"
    CONF="$STRATA_ROOT/etc/strata/strata.json"
    prev=
    for a in "$@"; do
      case "$a" in
        --config=*) CONF="''${a#--config=}" ;;
        *) [ "$prev" = "--config" ] && CONF="$a" ;;
      esac
      prev=$a
    done
    export STRATA_CONFIG="$CONF"
    TABLE=$("@PY@/bin/python3" -c 'import json,os,sys; r=os.environ["STRATA_ROOT"]; cfg=json.load(open(os.environ["STRATA_CONFIG"])); sys.path.insert(0,r); from strata_control import hipblaslt_tuning as ht; d=ht.resolve(r+"/bin", ht.present_archs(cfg), cfg=cfg); d.message and print(d.message, file=sys.stderr); print(d.path or "")')
    [ -n "$TABLE" ] && export STRATA_HIPBLASLT_TUNING="$TABLE"
    exec "@PY@/bin/python3" -m serve.server --engine strata --config "$CONF" "$@"
    EOF
    sed -i -e "s|@OUT@|$out|" -e "s|@PY@|${python}|" $out/bin/strata-server
    chmod +x $out/bin/strata-server
  ''
