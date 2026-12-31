# The Strata service: the engine and its Python server as a systemd unit.
#
# The package is self-contained, so the service adds only what a service has to know: the GPU device nodes,
# a writable stateDir, and its own settings merged into the package's etc/strata/strata.json. Import it from
# the flake (nixosModules.strata), then:
#
#   services.strata.enable = true;
#   services.strata.apiKeyFile = "/run/secrets/strata/apikeys";  # or apiKey, or environment.STRATA_API_KEY
#   services.strata.host = "0.0.0.0";                           # only if other devices should reach it
#
# A keyless server answers only requests whose Host is a loopback name (DNS-rebinding protection), so one
# reached under another name needs extraConfig.allowed_hosts = [ "that.name" ]. A key in the Nix config lands
# in the store, which is why apiKey defaults to null: give services.strata.apiKeyFile instead (one key per
# line, read at start through a systemd credential) and the server reads $STRATA_API_KEY.

{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.strata;
  types = lib.types;

  # The by-name packages take their pins as arguments rather than importing them, so building the default
  # package here means passing them in. The GGUF model lines run the packs from the strata-tools pin; the
  # Qwen4-35B-A3B package runs no pack and needs none; the NemoChonk package ships its raw .strata pack and
  # takes no arguments.
  strataLlamaCpp = import ../../pkgs/by-name/st/strata/llama.cpp.nix {
    inherit (pkgs) fetchurl stdenvNoCC;
  };
  strataTools = pkgs.callPackage ../../pkgs/by-name/st/strata-tools/package.nix { };
  strataModelArgs = {
    inherit strataTools strataLlamaCpp;
  };
  # the Qwen4 package converts its tokenizer with strata_tokenizer.py from the tools pin; no pack, no llama.cpp
  qwen4ModelArgs = {
    inherit strataTools;
  };

  # services.strata.model names a size and this picks the by-name package carrying it and its family. The
  # engine package takes a model package rather than a string - a by-name package may only use its arguments -
  # so the choice lands here, and the family decides whether services.strata.mtp is used at all. The DSV41_*
  # sets are not listed: the engine package builds no strata-dsv41, so those packages cannot be served here.
  modelPackages = {
    QWEN4_35B_A3B_BALANCED = {
      package = "strata-model-qwen4-35b-a3b-balanced";
      family = "qwen4";
    };
    QWEN4_35B_A3B_ULTRA = {
      package = "strata-model-qwen4-35b-a3b-ultra";
      family = "qwen4";
    };
    NEMOCHONK_NANO_95B_A7B_ULTRA = {
      package = "strata-model-nemochonk-nano-95b-a7b-ultra";
      family = "nemochonk";
    };
    Q2_0 = {
      package = "strata-model-q2-0";
      family = "qwen35_ista";
    };
    IQ2_XS = {
      package = "strata-model-iq2-xs";
      family = "qwen35_ista";
    };
    IQ3_XXS = {
      package = "strata-model-iq3-xxs";
      family = "qwen35_ista";
    };
    IQ3_S = {
      package = "strata-model-iq3-s";
      family = "qwen35_ista";
    };
    Gyro-S = {
      package = "strata-model-gyro-s";
      family = "qwen35moe";
    };
    Gyro-M = {
      package = "strata-model-gyro-m";
      family = "qwen35moe";
    };
  };
  family = modelPackages.${cfg.model}.family;
  qwen4 = family == "qwen4";
  nemochonk = family == "nemochonk";

  # The longest context the model was trained on. Past it the rotary angles have to be rescaled, and
  # setup.py's answer is yarn at the final-over-trained factor.
  trainedContext = 262144;

  # The engine's performance switches as typed options. They reach the config as engine environment
  # variables, and services.strata.env is applied after them, so setting the same variable there wins. A null
  # option leaves the key out rather than writing an empty value: the engine reads an unset one as its
  # default for the architecture.
  perfEnv =
    (lib.optionalAttrs (cfg.hipWmma != null) { STRATA_HIP_WMMA = if cfg.hipWmma then "1" else "0"; })
    // (lib.optionalAttrs (cfg.coldOverlap != null) { STRATA_COLD_OVERLAP = toString cfg.coldOverlap; })
    // (lib.optionalAttrs (cfg.ioPrefetch != null) {
      STRATA_IO_PREFETCH = if cfg.ioPrefetch then "1" else "0";
    })
    # read by the server rather than the engine: +5 on an APU so the desktop keeps its CPU share
    // (lib.optionalAttrs (cfg.engineNice != null) {
      STRATA_ENGINE_NICE = toString cfg.engineNice;
    });

  # A server-side switch rather than engine environment: strata_control/hipblaslt_tuning.py reads this config
  # key when bin/strata-server picks the table for the card it finds.
  tuningCfg = lib.optionalAttrs (cfg.hipblasltTable != null) {
    hipblaslt_table = cfg.hipblasltTable;
  };

  # The config is written at build time, with the package as an input, so the store paths inside it are real
  # dependencies rather than text read out of the store at eval time and written back out. The jq program is
  # strata-service-config.jq beside this module - a file, not a quoted shell string, so its text needs no escaping.
  confFile =
    pkgs.runCommand "strata-service-config.json"
      {
        srcs = [ cfg.package ];
      }
      ''
        ${pkgs.jq}/bin/jq -n \
          --slurpfile base ${cfg.package}/etc/strata/strata.json \
          --arg cwd "${cfg.stateDir}" \
          --arg log "${cfg.stateDir}/strata-engine.log" \
          --argjson env '${builtins.toJSON (perfEnv // cfg.env)}' \
          --argjson extra '${builtins.toJSON (tuningCfg // cfg.extraConfig)}' \
          --argjson args '${builtins.toJSON cfg.engineArgs}' \
          --argjson model '${builtins.toJSON cfg.modelName}' \
          --argjson roles '${builtins.toJSON cfg.gpuRoles}' \
          --argjson ctx '${builtins.toJSON cfg.maxContext}' \
          --arg ctxflag '${if nemochonk then "--ctx" else "--max-context"}' \
          --argjson rope '${if qwen4 || nemochonk then "false" else "true"}' \
          --argjson trained '${toString trainedContext}' \
          --argjson ready '${builtins.toJSON cfg.engineReady}' \
          --from-file ${./strata-service-config.jq} > $out
      '';

  # strata-server passes its own --config first; argparse takes the last one, so this one wins
  serverArgs = [
    "--config"
    confFile
  ]
  ++ lib.optionals (cfg.host != null) [
    "--host"
    cfg.host
  ]
  ++ [
    "--port"
    (toString cfg.port)
  ]
  ++ lib.optionals (cfg.apiKey != null) [
    "--api-key"
    cfg.apiKey
  ]
  ++ lib.optionals (cfg.gpu != null) [
    "--gpu"
    (toString cfg.gpu)
  ]
  ++ cfg.extraArgs;

  # With services.strata.apiKeyFile the unit gets the file as a systemd credential (LoadCredential below),
  # and this wrapper reads it at start and exports STRATA_API_KEY - the server's own alternative to
  # --api-key - so the key never enters the Nix store or the unit's command line. The file holds one key
  # per line; the server takes several keys as a comma-separated list (key_list).
  apiKeyWrapper = pkgs.writeShellScript "strata-server-apikey" ''
    keys=""
    while IFS= read -r line || [ -n "$line" ]; do
      line="''${line%$'\r'}"
      line="''${line#"''${line%%[![:space:]]*}"}"
      line="''${line%"''${line##*[![:space:]]}"}"
      [ -n "$line" ] && keys="''${keys:+$keys,}$line"
    done < "$CREDENTIALS_DIRECTORY/apikeys"
    if [ -z "$keys" ]; then
      echo "strata: $CREDENTIALS_DIRECTORY/apikeys holds no API key" >&2
      exit 1
    fi
    export STRATA_API_KEY="$keys"
    exec ${cfg.package}/bin/strata-server "$@"
  '';

  execProgram = if cfg.apiKeyFile != null then apiKeyWrapper else "${cfg.package}/bin/strata-server";
in
{
  options.services.strata = {
    enable = lib.mkEnableOption "the Strata model server (OpenAI- and Anthropic-compatible APIs)";

    package = lib.mkOption {
      type = types.package;
      default = pkgs.callPackage ../../pkgs/by-name/st/strata/package.nix {
        inherit (cfg)
          backend
          hipArchs
          cudaArchs
          mtp
          ;
        model = pkgs.callPackage ../../pkgs/by-name/st/${modelPackages.${cfg.model}.package}/package.nix (
          if qwen4 then qwen4ModelArgs else if nemochonk then { } else strataModelArgs
        );
      };
      description = "The Strata package to serve: the engines, the two picture readers and the server, assembled
        over the model package services.strata.model selects and services.strata.mtp. Set this to a package built
        for the card in the machine, or to the flake's own package.";
    };

    backend = lib.mkOption {
      type = types.enum [
        "hip"
        "cuda"
      ];
      default = "hip";
      description = "The GPU backend the default package is built for: \"hip\" for AMD (ROCm from nixpkgs, the
        default) and \"cuda\" for NVIDIA (cudaPackages, the sm targets of services.strata.cudaArchs). Only used to
        build the default package, so override services.strata.package for a hand-built one.";
    };

    hipArchs = lib.mkOption {
      type = types.listOf types.str;
      default = [
        "gfx1100"
        "gfx1151"
        "gfx1201"
      ]; # the package's own default
      example = [ "gfx1201" ];
      description = "The HIP target list the default package is compiled for, one gfx architecture per entry
        (backend \"hip\"). gfx1201 is the Radeon RX 9070 / 9070 XT; the list is validated by the source's own
        engine/cmake/hip_backend.cmake - gfx1100 and gfx1201 by the maintainers, gfx1101 / gfx1200 / gfx1151 by
        their owners, the rest build with a warning. Only used to build the default package, so override
        services.strata.package when the machine's card is a different one.";
    };

    cudaArchs = lib.mkOption {
      type = types.listOf types.str;
      default = [
        "80"
        "90"
        "120"
      ]; # the package's own default
      example = [ "89" ];
      description = "The CUDA target list (sm_ numbers) the default package is compiled for when
        services.strata.backend is \"cuda\". Only used to build the default package.";
    };

    model = lib.mkOption {
      type = types.enum (lib.attrNames modelPackages);
      default = "QWEN4_35B_A3B_BALANCED";
      example = "IQ3_S";
      description = "Which model to serve. It picks the model package the default package is assembled over -
        pkgs/by-name/st/strata-model-<size>/, carrying that size's pinned files (the pack and tokenizer cut
        from the GGUF shards, the Qwen4 .strata file with its PLE table, MTP sidecar and tokenizer, or the
        NemoChonk .strata pack with its DMTP5 draft shard and raw tokenizer) - so switching size keeps the
        engines cached. QWEN4_35B_A3B_BALANCED wants a 24 GB card (on a smaller one the experts that do not
        fit run from system RAM) and ~37 GB of disk; QWEN4_35B_A3B_ULTRA, the best quality of the two, wants
        a card of 32 GB or more and ~40 GB of disk; the older sizes want IQ2_XS 48 GB of RAM, IQ3_XXS 60,
        IQ3_S 62, Gyro-S 27.6 and Gyro-M 35 of VRAM and RAM together; NEMOCHONK_NANO_95B_A7B_ULTRA is the
        Mistral 5 NemoChonk-Nano-95B-A7B Ultra: ~52 GB of disk, 16 GB of RAM the minimum (the engine plans
        the video-memory / RAM / SSD tiers by itself at start), served by the strata-nemochonk engine, and no
        picture readers. The DSV41_* sizes are not offered: the engine package builds no strata-dsv41. To
        serve a model package the flake does not carry, set services.strata.package to one assembled over
        it.";
    };

    mtp = lib.mkOption {
      type = types.nullOr types.package;
      default =
        if qwen4 || nemochonk then
          null
        else
          pkgs.callPackage ../../pkgs/by-name/st/strata-mtp/package.nix strataModelArgs;
      description = "The MTP draft layer the engine speculates with (pkgs/by-name/st/strata-mtp/). It is
        size-independent, so switching services.strata.model keeps it cached, and it is used for the Flash-Next
        and Gyro sizes only: the Qwen4-35B-A3B builds draft from the MTP sidecar their own model package
        carries, and the NemoChonk build drafts from the DMTP5 shard its own model package carries, so the
        default is null for them rather than fetching ~55 GB the engine never reads.";
    };

    port = lib.mkOption {
      type = types.port;
      default = 8080;
      description = "The port the API listens on.";
    };

    hipWmma = lib.mkOption {
      type = types.nullOr types.bool;
      default = null;
      example = false;
      description = "Whether the prompt path's attention runs on the GPU's matrix cores (STRATA_HIP_WMMA). Null:
        the engine's choice for the card, on for RDNA4 (gfx1200/gfx1201) and off for RDNA3. True forces it on,
        which is how a gfx11 card gets it at all; the matrix cores accumulate differently, so the text changes
        slightly, which is why the engine leaves it off there. For the per-prompt choice set STRATA_HIP_WMMA=auto
        in services.strata.env instead.";
    };

    coldOverlap = lib.mkOption {
      type = types.nullOr types.ints.unsigned;
      default = null;
      example = 0;
      description = "How many layers' experts the engine computes straight out of the page cache instead of
        copying them first (STRATA_COLD_OVERLAP): 4 is its default, 0 turns it off. Null: the engine's default. It
        only applies to experts read in place from the model file, so with this package's resident mode - whose
        experts come from pack/experts.bin - it changes nothing until services.strata.engineArgs replaces
        --resident-experts with --mmap-experts.";
    };

    ioPrefetch = lib.mkOption {
      type = types.nullOr types.bool;
      default = null;
      example = false;
      description = "Whether the engine reads the experts it will need next on separate I/O threads while the
        current layer computes (STRATA_IO_PREFETCH). Null: on for a model read in place from the file on Linux,
        off for a pack's experts.bin. Like services.strata.coldOverlap it is about the file, so this package's
        resident-experts config makes it a no-op until services.strata.engineArgs replaces --resident-experts
        with --mmap-experts.";
    };

    hipblasltTable = lib.mkOption {
      type = types.nullOr types.bool;
      default = null;
      example = true;
      description = "Whether the prompt's dense matrix products run on one of the measured hipBLASLt solution
        tables the package ships in bin/tuning (the server's hipblaslt_table, which bin/strata-server applies at
        start). Null: automatic, which upstream enables on gfx1151 only - and nixpkgs' hipBLASLt has no gfx1151
        table, so nothing is used until this is true. True: the table for the card. False: never. A table changes
        which hipBLASLt solution runs, so answers can differ in the last digits; the engine checks the table's
        architecture and hipBLASLt version against the card and falls back to plain hipBLAS for anything it does
        not cover. The tables sit in the assembly's bin and bin/strata is a symlink into an engine store path with
        none beside it, so only this option reaches them. To use a table of your own, set STRATA_HIPBLASLT_TUNING
        to its path in services.strata.env.";
    };

    host = lib.mkOption {
      type = types.nullOr types.str;
      default = "127.0.0.1";
      description = "The address to listen on. 127.0.0.1 is this machine only; 0.0.0.0 also serves
        other devices on the network, and then an API key is required.";
    };

    apiKey = lib.mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "a long random secret";
      description = "The key required on /v1/* (Authorization: Bearer or x-api-key). Null: the server
        uses $STRATA_API_KEY from the service environment instead, which is how to keep the key out of
        the Nix configuration. Mutually exclusive with services.strata.apiKeyFile; prefer that one, so
        the key stays out of the store.";
    };

    apiKeyFile = lib.mkOption {
      type = types.nullOr types.path;
      default = null;
      example = "/run/secrets/strata/apikeys";
      description = "A file with the API keys the server requires, one key per line (the server takes
        several as a comma-separated list). The unit receives it as a systemd credential
        (LoadCredential) and a wrapper exports it as STRATA_API_KEY at start, so the keys never
        enter the Nix store - point this at a secret managed outside the configuration, e.g. a
        sops-nix or agenix path under /run/secrets. Mutually exclusive with services.strata.apiKey.";
    };

    gpu = lib.mkOption {
      type = types.nullOr (
        types.oneOf [
          types.int
          types.str
        ]
      );
      default = null;
      example = "0,1";
      description = "The GPU (or the layer split across several, as \"0,1\") the engine runs on. Null: the
        engine's own choice. With several cards the server puts the faster one last - the Main card, which holds
        the last layers - and never puts built-in graphics last. This flag wins over services.strata.gpuRoles.";
    };

    gpuRoles = lib.mkOption {
      type = types.nullOr (
        types.attrsOf (
          types.enum [
            "main"
            "helper"
            "off"
          ]
        )
      );
      default = null;
      example = lib.literalExpression ''
        { "1" = "main"; "0" = "helper"; }
      '';
      description = "What each graphics card is for on a machine with more than one: Main holds the last layers,
        the draft layer and the final check of every window, a Helper holds a share of the layers and of the expert
        cache, and an Off card gets no process at all. The keys are the card numbers the engine reports. This
        replaces services.strata.gpu rather than adding to it - the server reads a card list it did not write as a
        hand-edited order and ignores the roles. Null: the server's recommendation, which starts the fastest card
        as Main and a card of 8 GB or less as Off.";
    };

    engineNice = lib.mkOption {
      type = types.nullOr types.ints.unsigned;
      default = null;
      example = 0;
      description = "The nice value the server starts the engine process with (STRATA_ENGINE_NICE). Null: +5 on a
        PC whose graphics is part of the CPU, because the engine's CPU pool would otherwise compete with the
        desktop. 0 turns that off, which is what a headless machine wants.";
    };

    stateDir = lib.mkOption {
      type = types.str;
      default = "/var/lib/strata";
      description = "The engine's working directory: the only place it can write, since the package
        itself is a read-only store path. Created by StateDirectory.";
    };

    maxContext = lib.mkOption {
      type = types.nullOr types.ints.positive;
      default = null;
      example = 32768;
      description = "The context window in tokens: how much one request can hold (the conversation, the files,
        the tool output). Null: the package's own - 131072 for every size. It rewrites the context flag
        (--max-context, or --ctx for a NemoChonk size) inside the package's own argument list and leaves the
        rest as they are, so it composes with services.strata.engineArgs, which it is applied after. Past the
        262144 positions the model was trained on, the Flash-Next and Gyro sizes also get yarn rope scaling,
        as setup.py writes it; an explicit --rope-scaling in engineArgs is left alone. A Qwen4 or NemoChonk
        size gets no rope scaling - both are native to 1048576 positions and no rope flags are ever added
        for them.";
    };

    engineReady = lib.mkOption {
      type = types.nullOr types.ints.unsigned;
      default = null;
      example = 7200;
      description = "How long the server waits for the engine to say READY before it stops waiting (the config's
        `engine_ready_s`). Null: the package's own - the server's 900 for the main engine's families; a
        NemoChonk config names none and the server raises its own window to 1800 for that family. Raise it on
        a slow disk; STRATA_ENGINE_READY_S in services.strata.env does the same thing, and 0 there waits for
        ever. The wait only delays the first request - it never cancels the load.";
    };

    engineArgs = lib.mkOption {
      type = types.nullOr (types.listOf types.str);
      default = null;
      example = lib.literalExpression ''
        # start from the package's own args and swap the resident mode for the file tier
        (lib.remove "--resident-experts" (builtins.fromJSON (builtins.readFile "''${cfg.package}/etc/strata/strata.json").args))
        ++ [ "--mmap-experts" ]
      '';
      description = "The engine's arguments, replacing the package's list entirely: write out every flag the run
        needs, not only the ones you change, and read --pack, --native and --ple-gguf out of the package's
        etc/strata/strata.json rather than retyping them. services.strata.maxContext is the cheaper way to move one
        flag. Null: the package's own, unchanged.";
    };

    modelName = lib.mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "The model name the API reports. Null: the package's.";
    };

    env = lib.mkOption {
      type = types.attrsOf types.str;
      default = { };
      example = {
        STRATA_RESIDENT_PIN = "1";
      };
      description = "Engine environment, added to what the package's config carries. Applied after the
        typed switches above, so a variable set here wins over them.";
    };

    extraConfig = lib.mkOption {
      type = types.attrsOf types.anything;
      default = { };
      example = {
        api_monitor = true;
        idle_unload_s = 300;
        allowed_hosts = [ "that.name" ];
        vision = null;
      };
      description = "Anything else the server's config accepts (sampling, aliases, mcp_servers,
        cors_origins, allowed_hosts, engine_silence_s, ...), merged into the generated config. The package's
        config has a `vision` entry for the image encoder, so setting it to null turns image support off for this
        machine. Its `exe` is the GPU reader and `cpu_exe` the fallback the server switches to by itself when the GPU
        reader does not start, so a smaller card needs nothing here - to ask for the CPU reader outright, point exe
        at bin/strata-vision and set gpu false. Since v0.2.3 `drafting` picks the alternative DFlash2 drafter, which
        wants a pack this package does not ship: the server says so and starts with the MTP layer.";
    };

    extraArgs = lib.mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [
        "--api-monitor"
        "--fit-max-tokens"
      ];
      description = "Extra flags for serve.server (--api-monitor, --idle-unload ...). --lazy is
        refused while the config has a vision entry, so turn images off with extraConfig first.";
    };

    user = lib.mkOption {
      type = types.str;
      default = "strata";
      description = "The user the service runs as.";
    };

    group = lib.mkOption {
      type = types.str;
      default = "strata";
      description = "The group the service runs as.";
    };

    openFirewall = lib.mkOption {
      type = types.bool;
      default = false;
      description = "Open the port in the firewall. Only meaningful when host is not 127.0.0.1.";
    };

    startTimeout = lib.mkOption {
      type = types.str;
      default = "infinity";
      description = "systemd's start timeout. Loading the model takes minutes on the first start, so
        the default does not cut the service off in the middle of it.";
    };

    generatedConfigFile = lib.mkOption {
      type = types.path;
      internal = true;
      default = confFile;
      description = "The engine config the service runs with: the package's, with the service's
        settings merged in. Internal, so a test or a debug shell can read it.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !(cfg.apiKey != null && cfg.apiKeyFile != null);
        message = "services.strata.apiKey and services.strata.apiKeyFile are both set: keep one of the two - apiKeyFile is the one that keeps the key out of the Nix store.";
      }
    ]
    # a gpu_roles the server cannot read is ignored rather than refused, so the shape is checked here
    ++ lib.optionals (cfg.gpuRoles != null) [
      {
        assertion = cfg.gpu == null;
        message = "services.strata.gpu and services.strata.gpuRoles both choose cards, and --gpu wins: the server reads a card list it did not write as the person's order and ignores the roles. Keep one of the two.";
      }
      {
        assertion = lib.all (k: builtins.match "[0-9]+" k != null) (builtins.attrNames cfg.gpuRoles);
        message = "services.strata.gpuRoles keys are card numbers as strings, as { \"1\" = \"main\"; \"0\" = \"helper\"; }.";
      }
      {
        assertion = lib.any (r: r != "off") (builtins.attrValues cfg.gpuRoles);
        message = "services.strata.gpuRoles sets every card to off, which the server ignores (it falls back to the engine's own choice), and this engine cannot start without a card. Name one card main or helper.";
      }
      {
        assertion =
          builtins.length (builtins.attrValues (lib.filterAttrs (_: r: r == "main") cfg.gpuRoles)) <= 1;
        message = "services.strata.gpuRoles names one Main card at most; the others are helper or off.";
      }
    ];

    users.users.${cfg.user} = {
      group = cfg.group;
      isSystemUser = true;
    };
    users.groups.${cfg.group} = { };

    systemd.services.strata = {
      description = "Strata model server";
      after = [ "network.target" ];
      wantedBy = [ "multi-user.target" ];

      serviceConfig = {
        User = cfg.user;
        Group = cfg.group;
        StateDirectory = "strata";
        ExecStart = lib.escapeShellArgs ([ execProgram ] ++ serverArgs);
        # the API keys file, handed to the wrapper above as a credential under $CREDENTIALS_DIRECTORY
        LoadCredential = lib.optionals (cfg.apiKeyFile != null) [ "apikeys:${cfg.apiKeyFile}" ];
        Restart = "on-failure";
        RestartSec = 10;
        # the card is reached through the kernel driver, so /dev/kfd and /dev/dri stay visible (no
        # PrivateDevices) and the unit needs these groups
        SupplementaryGroups = [
          "render"
          "video"
        ];
        # the resident experts pin memory, and ROCm wants an unlimited memlock for that
        LimitMEMLOCK = "infinity";
        TimeoutStartSec = cfg.startTimeout;
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        # ProtectSystem=strict makes the hierarchy read-only, and the image encoder's tempfile.mkdtemp()
        # falls back to the process's cwd - a read-only store path - when /tmp is not writable
        PrivateTmp = true;
        ReadWritePaths = [ cfg.stateDir ];
      };
    };

    networking.firewall.allowedTCPPorts = lib.optionals cfg.openFirewall [ cfg.port ];
  };
}
