# strata-nix

A Nix flake that builds [Strata](https://github.com/Niko1221/Strata) v0.2.46 — an OpenAI- and
Anthropic-compatible model server that runs a large MoE model on one GPU plus system RAM.
The default backend is AMD HIP (ROCm from nixpkgs; default targets `gfx1100`, `gfx1151`,
`gfx1201` — `gfx1201` is the Radeon RX 9070 / 9070 XT). NVIDIA is supported too: build with
`backend = "cuda"` (see below), which compiles the same engines with `cudaPackages`.
Every model download is hash-pinned, so the build is reproducible and fetches nothing at
configure time.

Requires Linux `x86_64`, Nix with flakes enabled, a GPU covered by the target list, and the
disk and RAM listed in the model table below.

The model files carry their vendors' licenses — the Qwen Community License for the Qwen4 and
older sizes, the Mistral 5 Ecosystem Open-Weight License for NemoChonk — all unfree and
redistributable, so building them needs unfree packages allowed. This flake allows it for
itself; your own configuration needs `nixpkgs.config.allowUnfree = true`. The engine and its
tools stay MIT.

## Models

Each size is a package of its own (`strata-model-<size>`): its GGUF shards, the pack and
tokenizer cut from them, and the image encoder for the family — or, for the Qwen4-35B-A3B
builds, the `.strata` file with its PLE table and MTP sidecar, converted for the main engine
at build time (v0.2.34 dropped the separate `strata-q4-lite` shape engine) — or, for the
NemoChonk-Nano-95B-A7B Ultra build, the `.strata` pack with the DMTP5 draft shard and the raw
tokenizer folder, which the `strata-nemochonk` engine reads as it is.
`nix build .#strata-model-qwen4-35b-a3b-balanced`
(or `...-ultra`, or `.#strata-model-nemochonk-nano-95b-a7b-ultra`) builds that payload alone —
downloads, no engine — which is how to warm the cache before switching a machine over. The
default size everywhere is `QWEN4_35B_A3B_BALANCED`.

| size | download | memory | notes |
| --- | --- | --- | --- |
| `QWEN4_35B_A3B_BALANCED` | 36.8 GB | 24 GB card (the rest of the experts run from RAM on a smaller card) | Strata's own `.strata` build, run by the main `strata` engine over the build-time conversion; the default |
| `QWEN4_35B_A3B_ULTRA` | 40.0 GB | 32 GB card or more (on a smaller one the experts that do not fit run from RAM) | Strata's own `.strata` build, the best quality of the three; same main-engine route |
| `NEMOCHONK_NANO_95B_A7B_ULTRA` | 51.8 GB | 16 GB RAM minimum (the engine plans the video-memory / RAM / SSD tiers by itself) | Mistral 5 NemoChonk-Nano-95B-A7B Ultra: Strata's own `.strata` pack plus the DMTP5 draft shard, run by the `strata-nemochonk` engine; text only, no picture readers |
| `Q2_0` | 66.4 GB | 48 GB RAM | 2-bit, the fastest; not built by default |
| `IQ2_XS` | 68.0 GB | 48 GB RAM | 2-bit i-quant, a little better quality, close in speed; not built by default |
| `IQ3_XXS` | 75.8 GB | 60 GB RAM | 3-bit i-quant, better quality, slower; not built by default |
| `IQ3_S` | 83.6 GB | 62 GB RAM | 3.5-bit, the best quality, the slowest; wants a 64 GB PC; not built by default |
| `Gyro-S` | 58.5 GB | 27.6 GB GPU+RAM | trellis TQ1_0, the smallest; not built by default |
| `Gyro-M` | 92.0 GB | 35 GB GPU+RAM | trellis TQ2_0; not built by default |

The older GSQ-RCO / Gyro sizes stay in `pkgs/by-name/st/` but are commented out of the flake
outputs, so nothing builds or downloads them; uncomment a line in `flake.nix` (and pick the
size in the service) to build one again. The `DSV41_*` DeepSeek-V4.1-Flash sets are kept in the
tree as well, but v0.2.33 removed the `strata-dsv41` engine, so they can no longer be served.

## Build and run

```sh
nix build .#strata                        # ~2 minutes of compile; downloads fetched once
nix run .#strata -- --help                # the engine's usage, from the store
nix shell .#strata --command strata-server  # OpenAI + Anthropic APIs on 127.0.0.1:8080
curl http://127.0.0.1:8080/health         # from another shell
```

`strata-server` forwards remaining flags to the server (`--port`, `--host`, `--api-key`,
`--gpu 0,1`, `--config <file>`):

```sh
nix shell .#strata --command strata-server --port 9000 --host 0.0.0.0 --api-key <a long random secret>
```

Serving other devices needs `--host 0.0.0.0` **together with** `--api-key`. If a card is not
found, run `nix shell .#strata --command strata-device --list-devices` to see what the machine
exposes.

For another card, backend or size, pass the engine package's `callPackage` parameters —
`backend` (`"hip"` default, `"cuda"` for NVIDIA), `hipArchs` / `cudaArchs`, `model` (a model
package) and `mtp` (`null` for the Qwen4 and NemoChonk families, whose draft layers ship in
the model package):

```sh
nix build --impure --expr 'let f = builtins.getFlake (toString ./.); pkgs = import f.inputs.nixpkgs { system = "x86_64-linux"; config.allowUnfree = true; }; p = f.packages.x86_64-linux; in pkgs.callPackage ./pkgs/by-name/st/strata/package.nix { backend = "hip"; hipArchs = [ "gfx1201" ]; model = p.strata-model-qwen4-35b-a3b-balanced; mtp = null; }'
# NVIDIA: the same assembly on CUDA, `nix build .#strata-cuda`
```

Use the flake's locked nixpkgs, not `<nixpkgs>`: another nixpkgs means another ROCm or CUDA.

## NixOS service

Deploy straight from GitHub, pinned to a specific commit so the service does not move under
you. The last path element of the input URL is the full commit sha — take it from the repo's
commits page (`https://github.com/sydarn/strata-nix/commits/main`, or
`git ls-remote https://github.com/sydarn/strata-nix.git`), and after changing it refresh the
lock with `nix flake update strata-nix`. Omit the sha (`github:sydarn/strata-nix`) to track
the default branch instead.

Keep each machine's configuration in its own host file: `flake.nix` only declares the input and
points every `nixosConfigurations` entry at the machine's file, and the `services.strata.*`
settings live in that file next to the rest of the host's configuration.

```text
flake.nix             # inputs + nixosConfigurations, one entry per host
hosts/mymachine.nix   # this machine's configuration, services.strata included
```

`flake.nix`:

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    strata-nix.url = "github:sydarn/strata-nix/8d07134c20520c0f2ecfd41c3d4e8a2dd54a8a7e"; # pin a commit
  };

  outputs =
    { self, nixpkgs, strata-nix, ... }:
    {
      nixosConfigurations.mymachine = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          { nixpkgs.config.allowUnfree = true; } # the model files are Qwen-licensed
          strata-nix.nixosModules.strata         # the service module, imported for every host
          ./hosts/mymachine.nix                 # the machine itself
        ];
      };
      # another machine: another entry, pointing at its own host file
      # nixosConfigurations.otherbox = nixpkgs.lib.nixosSystem { ... modules = [ ... ./hosts/otherbox.nix ]; };
    };
}
```

`hosts/mymachine.nix`:

```nix
{ ... }:
{
  networking.hostName = "mymachine";
  # ... the rest of the machine's configuration ...

  services.strata = {
    enable = true;
    backend = "hip";                              # "cuda" for an NVIDIA card
    hipArchs = [ "gfx1100" "gfx1151" "gfx1201" ]; # the card in the machine (gfx1201: RX 9070)
    model = "QWEN4_35B_A3B_BALANCED";            # a size from the table above, e.g. "QWEN4_35B_A3B_ULTRA"
    apiKeyFile = "/run/secrets/strata/apikeys"; # one key per line; or apiKey, or null + environment.STRATA_API_KEY
  };
}
```

Then deploy:

```sh
nixos-rebuild switch --flake .#mymachine   # from the config repo, or on the host itself
```

A host that does not run the server leaves `services.strata.enable` unset and can drop the
module from its `modules` list.

`services.strata.apiKeyFile` points at a file of API keys (one per line, e.g. a sops-nix or
agenix secret under `/run/secrets`): the unit receives it as a systemd credential and exports it as
`STRATA_API_KEY` at start, so the keys stay out of the Nix store. It is mutually exclusive with
`services.strata.apiKey`, which puts the key itself in the store. `apiKeyFile` exists from commit
`8d07134` on; against an older pin the option does not exist and evaluation fails with
"The option `services.strata.apiKeyFile' does not exist" — move the pin forward and run
`nix flake update strata-nix`, or use `apiKey` (or `$STRATA_API_KEY`) on the old one.

The unit runs as the `strata` user with the `render` and `video` groups, keeps `/dev/kfd` and
`/dev/dri` visible, allows unlimited memlock, and has no start timeout — loading the model takes
minutes. Its working directory, `/var/lib/strata` (`services.strata.stateDir`), is the only
writable place. Other useful options, set in the host file the same way: `services.strata.package`
(any assembled package),
`services.strata.maxContext`, `services.strata.port`/`host`, `services.strata.gpu` or
`services.strata.gpuRoles`, `services.strata.env` for anything else the engine reads from the
environment, and `services.strata.extraConfig` for the config the server reads.
