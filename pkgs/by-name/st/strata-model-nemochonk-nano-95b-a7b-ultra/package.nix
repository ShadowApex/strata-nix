# Strata's own Mistral 5 NemoChonk-Nano-95B-A7B "Ultra" build: the .strata v3.1 pack, the DMTP5 draft
# shard and the tokenizer folder, pinned from the strata-engine/NemoChonk-Nano-95B-A7B-Preview-Strata
# repository at the revision nemochonk_family.py's pins (FILES / TOKENIZER_FILES) name. The engine reads
# the pack as it is - no conversion at build time: the raw tokenizer/ files ship beside it and the server
# converts them at start into its own writable folder.
#
# One by-name package per build, so a build is a package: services.strata.model takes one, and switching
# build costs the engines and the server nothing.
#
# The output is one link, so the payload stays in its own store path and the assembly can point at it:
#   shards/   the pinned files under their published names, with the tokenizer/ subfolder
#
# What the assembly needs is in passthru.strata: the size, the local file names, the model_name the API
# reports, and the first engine version that can run it.

{
  lib,
  runCommand,
  linkFarm,
  fetchurl,
}:
let
  # The Hugging Face repository nemochonk_family.py names as the source of the packs, and the revision
  # its pins were taken at (HF_REVISION, checked against the repo's SHA256SUMS.txt files).
  repo = "strata-engine/NemoChonk-Nano-95B-A7B-Preview-Strata";
  rev = "d3b310494081437ae27c6617e733d733ce43a098"; # 2026-12
  size = "nemochonk-nano-95b-a7b-ultra";
  hf =
    name: sha256:
    fetchurl {
      url = "https://huggingface.co/${repo}/resolve/${rev}/${name}";
      inherit sha256;
    };

  # The full-quality build (47.22 GiB) and the one DMTP5 draft shard every build drafts with
  # (nemochonk_family.FILES). The Vision shard (the Pixtral picture encoder, 1.62 GiB) is not fetched:
  # this package serves text only, and the config names no picture reader.
  modelFile = "NemoChonk-Nano-95B-A7B-Ultra.strata";
  model = hf modelFile "ee07f145f15acf958082bae3028c328d13b88d1acc2140597dc1cffc2c84eb1c"; # 50,699,124,736 B
  dmtp5File = "NemoChonk-Nano-95B-A7B-DMTP5.strata";
  dmtp5 = hf dmtp5File "af6e03223b72cf7533fee38bd378751f35c94bb081b6051ea75d68ab227aa86a"; # 1,075,544,064 B

  # The eight published tokenizer files (nemochonk_family.TOKENIZER_FILES' pins), under tokenizer/:
  # tekken.json is the engine's tokenizer, tokenizer.json + chat_template.jinja the Python side's, and
  # the rest are for the people and the Vision reader this package does not serve.
  tokenizerFiles = {
    "tekken.json" =
      hf "tokenizer/tekken.json" "27aeaa4a09f008272de4fb4636d39e11822ac0fe6b6c7431344a191d8f1bb70c";
    "tokenizer.json" =
      hf "tokenizer/tokenizer.json" "d1a79d6979bfe8037c6ef5cb42812ce9e0740261cdcdcd3e42e6e0d7d81547e3";
    "chat_template.jinja" =
      hf "tokenizer/chat_template.jinja" "e4e23e1b23855c04f60e1b70371cf91e6d1f925e7e720b816a5df4ec5bcbf093";
    "tokenizer_config.json" =
      hf "tokenizer/tokenizer_config.json" "2d171e0b4de9e8064a80bd6a4e3b50e419d32dff0bc2b1a84581bfda941e9347";
    "generation_config.json" =
      hf "tokenizer/generation_config.json" "cb53cc295b30798eca63e152db641fd89ef51bc06908fb1d99327d1a90998906";
    "config.json" =
      hf "tokenizer/config.json" "3fd9a94bfee93cfed66adb442b2913a5d5e63e38f86b3abd17476aa395ce4ef6";
    "params.json" =
      hf "tokenizer/params.json" "71eac6d54e6636845b090254b840e7950992e0be5ff4a0fe0ef5e8fa03b4a297";
    "preprocessor_config.json" =
      hf "tokenizer/preprocessor_config.json" "68d5667bc45bbb31d39b02bd73f6a566e16876c082246c10c9dda89b66da125e";
  };

  # stdenv `source`s every bare file in buildInputs (its "setup hook" mechanism), so the payload enters as
  # a linkFarm directory. The tokenizer names carry the tokenizer/ subfolder - the layout the server's
  # tokenizer fallback looks in, the folder beside the pack.
  shards = linkFarm "strata-shards-${size}" (
    [
      {
        name = modelFile;
        path = model;
      }
      {
        name = dmtp5File;
        path = dmtp5;
      }
    ]
    ++ lib.mapAttrsToList (name: path: {
      name = "tokenizer/${name}";
      inherit path;
    }) tokenizerFiles
  );
in
runCommand "strata-model-${size}"
  {
    meta = {
      description = "The Strata NemoChonk-Nano-95B-A7B Ultra model: its pinned .strata pack (~50.7 GB), the DMTP5 draft shard (~1.1 GB) and the tokenizer folder (~51.8 GB in all)";
      homepage = "https://huggingface.co/${repo}";
      # Mistral's terms for the model files (nemochonk_family.LICENSE_NOTE)
      license = lib.licenses.unfreeRedistributable;
      platforms = [ "x86_64-linux" ];
    };
    # the contract the Strata assembly reads: see the header
    passthru.strata = {
      inherit size;
      modelName = "nemochonk-ultra"; # nemochonk_family.model_key("Ultra")
      # v0.2.35 is the first release with the nemochonk engine source (engine/src/nemochonk, engine 0.1.85)
      minEngine = "0.1.85";
      ram = "16";
      download = "51.8";
      memoryNote = "16 GB of RAM is the minimum; the engine plans the video-memory / RAM / SSD tiers by itself at start";
      family = "nemochonk";
      shard1 = modelFile; # the pack: what --model and the config name
      dmtp5File = dmtp5File; # the draft shard: what --dmtp5 and nemochonk_dmtp5 name
      inherit shards;
    };
  }
  ''
    mkdir -p $out
    ln -s ${shards} $out/shards
  ''