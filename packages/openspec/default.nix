# openspec – prebuilt standalone binary, pinned ahead of nixpkgs (1.16.0)
# https://github.com/Fission-AI/OpenSpec
#
# Upstream compiles this with `bun build --compile`. The schemas the CLI needs
# are baked into the executable at build time (scripts/binary/build.mjs defines
# OPENSPEC_EMBEDDED_SCHEMAS), so the tarball's only other file is LICENSE and
# nothing else needs installing.
#
# To update:
#   1. Bump `version` to the new tag (without the `v`).
#   2. Refresh the hash from
#        curl -sL https://github.com/Fission-AI/OpenSpec/releases/download/v<version>/SHA256SUMS
#   3. nix build, then `result/bin/openspec --version`.
#
# aarch64-darwin only: upstream also ships darwin-x64 and glibc/musl Linux
# assets, but neither can be executed on this machine to verify them, and the
# Linux ones are `bun --compile` ELF that would need autoPatchelfHook — the
# exact thing that breaks a bun payload (growing .dynamic leaves a stale
# DT_VERDEF and the loader SIGSEGVs: can1357/oh-my-pi#9881).
{
  lib,
  stdenvNoCC,
  fetchurl,
}: let
  version = "2.4.1";
in
  stdenvNoCC.mkDerivation {
    pname = "openspec";
    inherit version;

    src = fetchurl {
      url = "https://github.com/Fission-AI/OpenSpec/releases/download/v${version}/openspec-darwin-arm64.tar.gz";
      sha256 = "ffece205ac9ae9b7acdfc395b55801a6565257cfb789f28457f20169feb7948d";
    };

    dontBuild = true;
    dontConfigure = true;
    dontUnpack = true;

    installPhase = ''
      runHook preInstall
      mkdir -p $out/bin
      tar -xzf $src -C $out/bin openspec
      chmod 755 $out/bin/openspec
      runHook postInstall
    '';

    # The asset is an adhoc, linker-signed arm64 Mach-O. Fixup's strip would
    # invalidate that signature and macOS would refuse to exec it.
    dontFixup = true;

    meta = with lib; {
      description = "AI-native system for spec-driven development";
      longDescription = ''
        OpenSpec is a spec-driven development (SDD) workflow for AI coding
        assistants: proposals, delta specs, and validation, driven from the
        terminal. This is upstream's standalone release build, which carries
        its own Bun runtime and the workflow schemas embedded, so it needs no
        Node.js.
      '';
      homepage = "https://github.com/Fission-AI/OpenSpec";
      changelog = "https://github.com/Fission-AI/OpenSpec/releases/tag/v${version}";
      license = licenses.mit;
      mainProgram = "openspec";
      platforms = ["aarch64-darwin"];
      sourceProvenance = with sourceTypes; [binaryNativeCode];
    };
  }
