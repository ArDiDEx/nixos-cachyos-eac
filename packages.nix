{ pkgs, nvidiaVariant ? null }:
let
  inherit (pkgs) lib;
  sources = builtins.fromJSON (builtins.readFile ./sources.json);
  inherit (sources.kernel) modDirVersion;
  certificatePath = "${certificate}/share/cachyos-eac/cachyos-eac-ca.crt";

  package = pname: source: tools: installPhase:
    pkgs.stdenvNoCC.mkDerivation {
      inherit pname installPhase;
      inherit (source) version;
      src = pkgs.fetchurl {
        urls = [
          "https://build.cachyos.org/repo/x86_64/cachyos/${source.filename}"
          "https://archive.cachyos.org/archive/cachyos/${source.filename}"
        ];
        inherit (source) sha256;
      };
      nativeBuildInputs = [ pkgs.zstd ] ++ tools;
      unpackPhase = ''
        runHook preUnpack
        tar --zstd -xf "$src" usr
        runHook postUnpack
      '';
      dontConfigure = true;
      dontBuild = true;
      dontFixup = true;
      meta.platforms = [ "x86_64-linux" ];
    };

  certificate = package "cachyos-eac-signing-key" sources.certificate [] ''
    runHook preInstall
    install -Dm644 usr/share/cachyos-eac/cachyos-eac-ca.crt "$out/share/cachyos-eac/cachyos-eac-ca.crt"
    install -Dm644 usr/share/cachyos-eac/cachyos-eac-ca.der "$out/share/cachyos-eac/cachyos-eac-ca.der"
    runHook postInstall
  '';

  nvidia = pname: source: package pname source [ pkgs.kmod ] ''
    runHook preInstall
    modules="usr/lib/modules/${modDirVersion}/extramodules"
    shopt -s nullglob
    drivers=("$modules"/*.ko.zst)
    if [ "''${#drivers[@]}" -eq 0 ]; then
      echo "No NVIDIA modules found in $modules" >&2
      exit 1
    fi
    for module in "''${drivers[@]}"; do
      # Nixpkgs kmod can lack support for decoding the signature signer.
      signature="$(zstd -dc -- "$module" | tail -c 28)"
      if [ "$signature" != '~Module signature appended~' ]; then
        echo "Missing kernel module signature trailer: $module" >&2
        exit 1
      fi
      vermagic="$(modinfo -F vermagic "$module")"
      if [ "''${vermagic%% *}" != "${modDirVersion}" ]; then
        echo "Unexpected vermagic for $module: $vermagic (expected ${modDirVersion})" >&2
        exit 1
      fi
    done
    mkdir -p "$out/lib/modules/${modDirVersion}"
    cp -a "$modules" "$out/lib/modules/${modDirVersion}/"
    runHook postInstall
  '';
  nvidiaOpen = nvidia "linux-cachyos-eac-nvidia-open" sources.nvidiaOpen;
  nvidia580 = nvidia "linux-cachyos-eac-nvidia-580xx" sources.nvidia580;
  nvidiaModules = if nvidiaVariant == "open" then nvidiaOpen else nvidia580;

  configfile = ./kernel.config;
  configAttrs = builtins.listToAttrs (lib.concatMap (line:
    let match = builtins.match "(CONFIG_[A-Za-z0-9_]+)=(.*)" line;
    in lib.optional (match != null) {
      name = builtins.elemAt match 0;
      value = builtins.elemAt match 1;
    }
  ) (lib.splitString "\n" (builtins.readFile configfile)));
  config = configAttrs // rec {
    getValue = name: configAttrs."CONFIG_${name}" or null;
    isSet = name: getValue name != null;
    isYes = name: getValue name == "y";
    isNo = name: getValue name == "n";
    isModule = name: getValue name == "m";
    isEnabled = name: isYes name || isModule name;
    isDisabled = name: !isEnabled name;
  };
  providedFeatures = {
    efiBootStub = config.isYes "EFI_STUB";
    ia32Emulation = config.isYes "IA32_EMULATION";
    netfilterRPFilter = config.isEnabled "IP_NF_MATCH_RPFILTER" && config.isEnabled "IP6_NF_MATCH_RPFILTER";
    criu = config.isYes "CHECKPOINT_RESTORE";
    debug = config.isYes "DEBUG_INFO";
  };
in
{
  inherit certificate modDirVersion nvidiaOpen nvidia580;
  bootloader = package "systemd-boot-cachyos-signed" sources.bootloader [ pkgs.sbsigntool ] ''
    runHook preInstall
    install -Dm644 usr/lib/systemd/boot/efi/systemd-bootx64.efi.signed "$out/systemd-bootx64.efi"
    sbverify --cert "${certificatePath}" "$out/systemd-bootx64.efi"
    runHook postInstall
  '';

  kernel = lib.makeOverridable ({ kernelPatches ? [], randstructSeed ? "", features ? {} }:
    let unsupportedFeatures = lib.filterAttrs (name: value: value == true && !(providedFeatures.${name} or false)) features;
    in
    assert lib.assertMsg (kernelPatches == [] && randstructSeed == "")
      "CachyOS EAC uses a prebuilt kernel and cannot apply patches or a randstruct seed.";
    assert lib.assertMsg (unsupportedFeatures == {})
      "CachyOS EAC kernel lacks requested features: ${lib.concatStringsSep ", " (lib.attrNames unsupportedFeatures)}";
    (package "linux-cachyos-eac" sources.kernel [ pkgs.kmod pkgs.sbsigntool ] ''
    runHook preInstall
    mkdir -p "$out/lib/modules"
    modules="$out/lib/modules/${modDirVersion}"
    cp -a usr/lib/modules/${modDirVersion} "$modules"
    mv "$modules/vmlinuz" "$out/bzImage"
    sbverify --cert "${certificatePath}" "$out/bzImage"
    ${lib.optionalString (nvidiaVariant != null) ''
      cp -r "${nvidiaModules}/lib/modules/${modDirVersion}/extramodules" "$modules/"
      for module in "$modules"/extramodules/*.ko.zst; do
        name="$(basename "$module" .zst)"
        printf 'extramodules/%s\n' "$name" >> "$modules/modules.order"
      done
    ''}
    : > "$modules/modules.cer"
    depmod -b "$out" "${modDirVersion}"
    runHook postInstall
  '').overrideAttrs {
    passthru = {
      inherit config configfile kernelPatches modDirVersion;
      inherit (pkgs) stdenv;
      features = providedFeatures;
      baseVersion = sources.kernel.version;
      target = "bzImage";
      buildDTBs = false;
      withRust = config.isYes "RUST";
      isModular = true;
      isHardened = false;
      isLTS = false;
      isZen = false;
      kernelOlder = lib.versionOlder sources.kernel.version;
      kernelAtLeast = lib.versionAtLeast sources.kernel.version;
    };
  }) {};
}
