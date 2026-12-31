{
  description = "Strata: an OpenAI- and Anthropic-compatible model server on one GPU plus system RAM (Linux; AMD via ROCm from nixpkgs by default, NVIDIA via cudaPackages with backend = \"cuda\"); the engine package is assembled over a model package (the Qwen4-35B-A3B and Mistral 5 NemoChonk-Nano-95B-A7B Strata builds, and the older GSQ-RCO, Gyro and DeepSeek-V4.1-Flash sizes) and an MTP draft-layer package, every download a pinned fetchurl";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    # the project source is not an input: the packages fetch it themselves with pkgs.fetchFromGitHub,
    # pinned to the v0.2.48 tag (the `version` in the engine package; the separate tools pins in
    # pkgs/by-name/st/strata-tools/ and pkgs/by-name/st/strata-dsv41-tools/ move only when the files their
    # packs run change). To track main or bump the version, change those fetches.
  };

  outputs =
    { self, nixpkgs }:
    let
      # allowUnfree because the model packages say what they are: the GGUF files carry the Qwen Community
      # License, so their meta is unfreeRedistributable and nixpkgs refuses to evaluate them otherwise. A
      # consumer building these packages from their own flake or NixOS configuration needs the same switch
      # (nixpkgs.config.allowUnfree = true); the engine, the image readers and the tools pin stay MIT.
      pkgs = import nixpkgs {
        system = "x86_64-linux";
        config.allowUnfree = true;
      };

      # The two pins the by-name packages take as arguments rather than importing: the llama.cpp pin the old
      # model packages name in STRATA_GGUF_PY (since 0.2.16 the engine builds no ggml - it vendors
      # engine/third_party/strata-ggml for its tests - and the tools use the vendored
      # engine/third_party/strata-gguf-py inside the strata-tools tree), and the Strata tools tree the packs
      # and the draft-layer extract run. The model layer gets both from here, which is what keeps its
      # derivations free of the engine's source pin.
      strataLlamaCpp = import ./pkgs/by-name/st/strata/llama.cpp.nix {
        inherit (pkgs) fetchurl stdenvNoCC;
      };
      strataTools = pkgs.callPackage ./pkgs/by-name/st/strata-tools/package.nix { };
      # The DeepSeek-V4.1 pack tool, pinned apart from the Flash-Next tools tree for the same reason: one
      # release's change to tools/dsv41/ must not re-run ~67 GB of Flash-Next packing, and vice versa.
      strataDsv41Tools = pkgs.callPackage ./pkgs/by-name/st/strata-dsv41-tools/package.nix { };
      modelArgs = {
        inherit strataTools strataLlamaCpp;
      };
      # The Qwen4 package runs no pack of its own; it converts the .strata tier for the main engine with
      # the tools pin (the dense GGUF, the pack, the expert profile, the draft layer), so it takes
      # strataTools alone.
      qwen4ModelArgs = {
        inherit strataTools;
      };
      # A by-name package may only be given the arguments its lambda declares, so the DeepSeek sizes get
      # their own argument set: their pack runs the dsv41 tool pin and needs no llama.cpp (pack_gguf.py is
      # stdlib-only and reads the GGUF metadata itself), and the Flash-Next sizes never see that pin.
      ds4ModelArgs = {
        inherit strataDsv41Tools;
      };

      # One package per model size (pkgs/by-name/st/strata-model-<size>/): its GGUF shards, the pack cut from
      # shard 1 with the tokenizer derived from its metadata, and the family's image encoder - or, for the
      # Qwen4-35B-A3B builds (Balanced and Ultra), the .strata file itself with the PLE table and the MTP
      # sidecar, converted for the main engine at build time (v0.2.34 dropped strata-q4-lite) - or, for the
      # NemoChonk-Nano-95B-A7B Ultra build, the .strata pack with the DMTP5 draft shard and the raw
      # tokenizer folder, which the strata-nemochonk engine reads as it is (no conversion at build time).
      # Keyed by package name, which is also the flake output name
      # (`nix build .#strata-model-nemochonk-nano-95b-a7b-ultra`). Each carries its payload description in
      # passthru.strata.
      # The older sizes stay in the tree but are not flake outputs, so nothing builds or downloads them;
      # uncomment a line to build its payload again (the DSV41_* sets additionally need an engine with
      # strata-dsv41, which no package in this flake builds).
      models = {
        #strata-model-iq2-xs = pkgs.callPackage ./pkgs/by-name/st/strata-model-iq2-xs/package.nix modelArgs;
        #strata-model-q2-0 = pkgs.callPackage ./pkgs/by-name/st/strata-model-q2-0/package.nix modelArgs;
        #strata-model-iq3-xxs = pkgs.callPackage ./pkgs/by-name/st/strata-model-iq3-xxs/package.nix modelArgs;
        #strata-model-iq3-s = pkgs.callPackage ./pkgs/by-name/st/strata-model-iq3-s/package.nix modelArgs;
        #strata-model-gyro-s = pkgs.callPackage ./pkgs/by-name/st/strata-model-gyro-s/package.nix modelArgs;
        #strata-model-gyro-m = pkgs.callPackage ./pkgs/by-name/st/strata-model-gyro-m/package.nix modelArgs;
        #strata-model-ds4-iq1-m = pkgs.callPackage ./pkgs/by-name/st/strata-model-ds4-iq1-m/package.nix ds4ModelArgs;
        #strata-model-ds4-iq2-xxs = pkgs.callPackage ./pkgs/by-name/st/strata-model-ds4-iq2-xxs/package.nix ds4ModelArgs;
        #strata-model-ds4-iq2-xs = pkgs.callPackage ./pkgs/by-name/st/strata-model-ds4-iq2-xs/package.nix ds4ModelArgs;
        #strata-model-ds4-ud-q8-k-xl = pkgs.callPackage ./pkgs/by-name/st/strata-model-ds4-ud-q8-k-xl/package.nix ds4ModelArgs;
        strata-model-qwen4-35b-a3b-balanced = pkgs.callPackage ./pkgs/by-name/st/strata-model-qwen4-35b-a3b-balanced/package.nix qwen4ModelArgs;
        strata-model-qwen4-35b-a3b-ultra = pkgs.callPackage ./pkgs/by-name/st/strata-model-qwen4-35b-a3b-ultra/package.nix qwen4ModelArgs;
        # NemoChonk needs no tools pin: the raw .strata pack ships as it is and the server converts the
        # tokenizer at start.
        strata-model-nemochonk-nano-95b-a7b-ultra =
          pkgs.callPackage ./pkgs/by-name/st/strata-model-nemochonk-nano-95b-a7b-ultra/package.nix
            { };
      };

      # The MTP draft layer for the Flash-Next and Gyro sizes: size-independent, pinned to the original
      # checkpoint's shards and the tools pin. The Qwen4 family drafts from the sidecar its own model package
      # carries, and NemoChonk drafts from the DMTP5 shard its own model package carries, so both are given
      # no mtp.
      mtp = pkgs.callPackage ./pkgs/by-name/st/strata-mtp/package.nix modelArgs;

      # The engine and its assembly (pkgs/by-name/st/strata/package.nix: the source pin, the build, the
      # config the server reads) over a model package. backend ("hip" default, "cuda" for NVIDIA), hipArchs
      # (default [ "gfx1100" "gfx1151" "gfx1201" ] - gfx1201 is the RX 9070 / 9070 XT), cudaArchs, model and
      # mtp are its parameters; for another card, callPackage it yourself:
      #   pkgs.callPackage ./pkgs/by-name/st/strata/package.nix { backend = "hip"; hipArchs = [ "gfx1201" ]; model = ...; mtp = null; }
      # In a NixOS configuration, services.strata.backend, services.strata.hipArchs, services.strata.cudaArchs
      # and services.strata.model (a size string the module maps to the matching model package) do the same.
      # The HIP target list is validated by the source's own engine/cmake/hip_backend.cmake (gfx1100 +
      # gfx1201 maintainer-validated, gfx1101 + gfx1200 + gfx1151 by their owners, the rest build with a
      # warning), and is recorded in the package's bin/BUILD.json.
      strataFor =
        model: backend:
        pkgs.callPackage ./pkgs/by-name/st/strata/package.nix {
          inherit model backend;
          mtp =
            if
              (model.passthru.strata.family or "") == "qwen4"
              || (model.passthru.strata.family or "") == "nemochonk"
            then
              null
            else
              mtp;
        };
      strata = strataFor models.strata-model-qwen4-35b-a3b-balanced "hip";
      # the same assembly built for NVIDIA (CUDA): sm targets by default, see cudaArchs
      strata-cuda = strataFor models.strata-model-qwen4-35b-a3b-balanced "cuda";
    in
    {
      # Packages exposed in this flake, each under its package name: the HIP engine assembled over
      # Qwen4-35B-A3B Balanced (strata-cuda is the same over CUDA), and the pieces it is assembled from. A
      # model package builds its payload alone - its downloads, no engine - which is how to warm that cache
      # before switching a service to it. A configuration asks for one by size: services.strata.model.
      packages.x86_64-linux = {
        strata = strata;
        default = strata;
        strata-cuda = strata-cuda;
        strata-tools = strataTools;
        strata-dsv41-tools = strataDsv41Tools;
        strata-mtp = mtp;
      }
      // models;

      # the service module (modules/services/strata.nix): import it in a NixOS configuration as
      # nixosModules.strata, then services.strata.enable = true
      nixosModules.strata = import ./modules/services/strata.nix;
    };
}
