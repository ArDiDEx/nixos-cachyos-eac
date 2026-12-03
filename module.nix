{ config, lib, pkgs, extendModules, ... }:
let
  cfg = config.boot.cachyosEac;
  packages = import ./packages.nix {
    inherit pkgs;
    nvidiaVariant = if cfg.nvidia.enable then cfg.nvidia.variant else null;
  };
  open = cfg.nvidia.variant == "open";
  signedModules = if open then packages.nvidiaOpen else packages.nvidia580;
  nvidiaPackages = pkgs.linuxPackages.nvidiaPackages;
  defaultNvidiaPackage =
    if !open then nvidiaPackages.legacy_580
    else if nvidiaPackages.production.version == signedModules.version then nvidiaPackages.production
    else nvidiaPackages.mkDriver {
      version = "620.85.02";
      sha256_64bit = "7e4d8a1e690ca3d4b9bd5650d19450b864ef970eb4d0a8b3a74dfcb84395e534";
      openSha256 = "sha256-pMAfJikevW482raBJdRBfqMwP9tJemA2znTVJRumPCo=";
      settingsSha256 = "sha256-FNI2CPrH4Bwde4lHH4jiR8veuZLkz9mzJqnYfRRkMws=";
      persistencedSha256 = "sha256-VpnStvOPKS7teaUY3enObBuDSaS4F1p71ZyXBV8T8as=";
    };
  hostLsms = config.security.lsm;

  eacConfig = (extendModules {
    modules = [
      ({ config, ... }: {
        boot.cachyosEac.internal = true;
        specialisation = lib.mkOverride 0 {};
        isSpecialisation = lib.mkOverride 0 true;
        system.nixos.tags = [ "cachyos-eac" ];

        boot.kernelPackages = lib.mkForce (pkgs.linuxPackagesFor packages.kernel);
        boot.extraModulePackages = lib.mkForce [];
        security.lsm = lib.mkForce (lib.unique (
          [ "landlock" "lockdown" "yama" "integrity" ] ++ lib.remove "bpf" hostLsms ++ [ "bpf" ]
        ));
        boot.kernelParams = lib.mkAfter [
          "lockdown=integrity"
          "iommu.passthrough=0"
          "intel_iommu=on"
          "module.sig_enforce=1"
          "sysctl.kernel.kexec_load_disabled=1"
        ];

        assertions = [
          {
            assertion = config.hardware.nvidia.enabled == cfg.nvidia.enable;
            message = "For the EAC boot, boot.cachyosEac.nvidia.enable must match whether the host enables NVIDIA graphics.";
          }
          {
            assertion = lib.count (lib.hasPrefix "lsm=") config.boot.kernelParams == 1;
            message = "Configure LSMs through security.lsm so CachyOS EAC can keep BPF active.";
          }
        ] ++ lib.optional cfg.nvidia.enable {
          assertion = config.hardware.nvidia.package.version == signedModules.version;
          message = "CachyOS EAC requires NVIDIA userspace ${signedModules.version} for the ${cfg.nvidia.variant} modules. Set boot.cachyosEac.nvidia.package to a matching NixOS driver.";
        };

        hardware.nvidia = lib.mkIf cfg.nvidia.enable {
          open = lib.mkForce open;
          package = lib.mkForce (cfg.nvidia.package // {
            open = signedModules;
            mod = signedModules;
          });
        };

        # Epic's installer expects these paths and NixOS reads its units from /etc.
        systemd.tmpfiles.rules = [
          "d /usr/local/bin 0755 root root -"
          "d /usr/lib/systemd/system/sockets.target.d 0755 root root -"
        ];
        programs.nix-ld.enable = true;
        security.polkit.enable = true;
        systemd.sockets.easyanticheat_eos = {
          description = "Easy Anti-Cheat (Epic Online Services)";
          wantedBy = [ "sockets.target" ];
          socketConfig.ListenSequentialPacket = "@easyanticheat_eos";
        };
        systemd.services.easyanticheat_eos = {
          description = "Easy Anti-Cheat (Epic Online Services)";
          requires = [ "easyanticheat_eos.socket" ];
          unitConfig.ConditionPathExists = "/usr/local/bin/easyanticheat_eos";
          environment = {
            EAC_MODE_SERVICE = "1";
            NIX_LD = "/run/current-system/sw/share/nix-ld/lib/ld.so";
            NIX_LD_LIBRARY_PATH = lib.makeLibraryPath [ pkgs.systemd pkgs.stdenv.cc.cc.lib ];
          };
          serviceConfig = {
            ExecStart = "/usr/local/bin/easyanticheat_eos";
            Type = "notify";
            NotifyAccess = "main";
            NonBlocking = true;
            TimeoutStartSec = 10;
          };
        };
      })
    ];
  }).config;
  eacSystem = eacConfig.system.build.toplevel;
  installer = pkgs.writeShellApplication {
    name = "cachyos-eac-boot";
    runtimeInputs = [ pkgs.coreutils pkgs.util-linux pkgs.efibootmgr config.systemd.package ];
    text = ''
      esp=${lib.escapeShellArg config.boot.loader.efi.efiSysMountPoint}
      system=${eacSystem}
      bootloader=${packages.bootloader}/systemd-bootx64.efi
      ${builtins.readFile ./install-boot.sh}
    '';
  };
in
{
  options.boot.cachyosEac = {
    enable = lib.mkEnableOption "a separate CachyOS-signed Easy Anti-Cheat boot for NixOS";
    nvidia.enable = lib.mkEnableOption "CachyOS-signed NVIDIA modules in the EAC system";
    nvidia.variant = lib.mkOption {
      type = lib.types.enum [ "open" "580xx" ];
      default = "open";
      description = "Signed NVIDIA module variant for the EAC boot.";
    };
    nvidia.package = lib.mkOption {
      type = lib.types.package;
      default = defaultNvidiaPackage;
      defaultText = lib.literalMD "A matching production driver or the pinned NVIDIA release for `open`, and `nvidiaPackages.legacy_580` for `580xx`.";
      description = "NixOS NVIDIA package providing the exact matching userspace driver.";
    };
    internal = lib.mkOption {
      type = lib.types.bool;
      default = false;
      internal = true;
      description = "Whether this evaluation is the EAC system.";
    };
  };

  config = lib.mkIf (cfg.enable && !cfg.internal) {
    assertions = [{
      assertion = pkgs.stdenv.hostPlatform.system == "x86_64-linux";
      message = "CachyOS EAC currently packages only x86_64 Linux binaries.";
    }];
    system.build.cachyosEac = eacSystem;
    system.build.cachyosEacBoot = installer;
    system.build.cachyosEacCertificate = packages.certificate;
    environment.systemPackages = [ installer ];
  };
}
