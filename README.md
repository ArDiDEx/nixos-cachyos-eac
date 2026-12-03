# CachyOS EAC kernel for NixOS

An opt-in NixOS module for x86_64 UEFI hosts. It builds a second NixOS system using the host's storage and initrd configuration and repackages the official CachyOS EAC kernel, signed systemd-boot, and optional signed NVIDIA modules. Its installer creates a separate firmware entry and uses a one-shot selection for the next boot.

## Build

Import this directory in your existing NixOS configuration. For a flake, include it in the flake source or pass it as a separate path input.

```nix
{
  imports = [ ./nixos-cachyos-eac ];

  boot.cachyosEac.enable = true;

  # Enable only if the host uses NVIDIA graphics.
  # boot.cachyosEac.nvidia.enable = true;
  # boot.cachyosEac.nvidia.variant = "580xx";
}
```

The default NVIDIA variant is `open` for Turing and newer. Use `580xx` for supported older GPUs. The module uses the graphics configuration you already have, including PRIME where configured. The pinned releases require userspace `620.85.02` for `open` or `580.196.07` for `580xx`. The open variant defaults to a pinned NVIDIA release when your Nixpkgs production driver differs. If your Nixpkgs 580xx driver differs, set `boot.cachyosEac.nvidia.package` to a matching NixOS driver. Enable unfree packages for NVIDIA in your host configuration.

The EAC system uses only modules supplied with the pinned kernel and the selected signed NVIDIA package. A host that needs another out-of-tree module for its root filesystem or storage needs an additional compatible, trusted prebuilt module before using this boot path.

From your configuration flake, replace `HOST` with your configuration name and build the installer and the public certificate:

```sh
nix build .#nixosConfigurations.HOST.config.system.build.cachyosEacBoot -o result-eac
nix build .#nixosConfigurations.HOST.config.system.build.cachyosEacCertificate -o result-eac-ca
```

The installer build includes the second system, its initrd, and the EFI signature checks. With a channel-based configuration, use `nix-build '<nixpkgs/nixos>' -A config.system.build.cachyosEacBoot -o result-eac` and the corresponding `config.system.build.cachyosEacCertificate` attribute.

## Install and boot once

1. Confirm that your normal NixOS boot works with Secure Boot enabled and keep a recovery entry available. Use the existing firmware or Secure Boot management workflow to add only the CachyOS EAC CA to the firmware `db`, retaining your current keys. The DER certificate is at `result-eac-ca/share/cachyos-eac/cachyos-eac-ca.der`. See the [CachyOS Secure Boot instructions](https://wiki.cachyos.org/configuration/easy_anti_cheat/#if-you-already-use-secure-boot).
2. Mount the ESP at the path configured in `boot.loader.efi.efiSysMountPoint`. Run `sudo ./result-eac/bin/cachyos-eac-boot install`. This copies the signed files and your generated initrd, writes a boot entry for this system, and registers the separate loader without adding it to the firmware boot order.
3. Run `sudo ./result-eac/bin/cachyos-eac-boot next`, then reboot. This selects the EAC entry with a one-second systemd-boot menu timeout for that boot and sets the firmware's `BootNext`. A later reboot returns to the normal boot order. Install and select the new result again when you update the EAC system.

After booting, verify the expected kernel with `uname -r` and inspect Secure Boot and TPM measurements with `bootctl status` and `tpm2_eventlog`. The active LSMs in `/sys/kernel/security/lsm` should include `bpf`, `/sys/kernel/security/lockdown` should show integrity mode, and `sysctl kernel.kexec_load_disabled` should return `1`. Check that your IOMMU is enabled and operating without passthrough. For NVIDIA, run `nvidia-smi`. Then follow [Epic's Fortnite beta instructions](https://onlineservices.epicgames.com/news/eac-linux-v2-brings-fortnite-to-linux-in-beta) to install and try the game.

Epic's installer writes its service binary to `/usr/local/bin`. Keep that directory and the installer's `/usr/lib/systemd/system` files persistent if you use an ephemeral root. The EAC system provides the NixOS socket and service definitions. A desktop polkit authentication agent is needed for Epic's graphical privilege prompt.

Installed EAC entries retain their closures through GC roots in `/nix/var/nix/gcroots/cachyos-eac`. To retire an old EAC generation, remove its `cachyos-eac-*.conf` in the ESP's `loader/entries`, the identically named directory without `.conf` under `EFI/nixos-cachyos-eac`, and the corresponding GC root. The normal firmware entry and NixOS generations remain available for rollback.

## Refresh pins

Run `node update.mjs` with Node.js 22.15 or newer and GNU tar. It takes the package pins from one official repository snapshot, checks both NVIDIA dependencies, verifies the downloaded kernel archive's checksum, and extracts the embedded kernel configuration. Review the pin changes, especially any certificate change, and rebuild before installing a new boot entry. Package updates can also require a matching Nixpkgs NVIDIA driver update.

## Credits

Thanks to n3oney for the openSUSE-based NixOS EAC module. This project adapts its approach to building a second NixOS system, booting it through a separate signed loader, and integrating Epic's systemd service. [Original implementation in nixus](https://tangled.org/neoney.tngl.sh/nixus/commit/c85eab56f7a2964b3af6c7aa30f0455bbd828bbb)
