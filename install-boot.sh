if [[ $# -ne 1 || ( $1 != install && $1 != next ) ]]; then
  echo "Usage: cachyos-eac-boot {install|next}" >&2
  exit 2
fi
if [[ $EUID -ne 0 || ! -d /sys/firmware/efi/efivars ]]; then
  echo "Run as root from a UEFI-booted system with EFI variables available." >&2
  exit 1
fi

device=$(findmnt --noheadings --mountpoint "$esp" --output SOURCE --types vfat) || {
  echo "Mount the EFI System Partition at $esp first." >&2
  exit 1
}
read -r disk device_number uuid < <(lsblk -dnro PKNAME,MAJ:MIN,PARTUUID "$device")
part_file="/sys/dev/block/$device_number/partition"
part=
if [[ -r "$part_file" ]]; then
  read -r part < "$part_file"
fi
if [[ -z "$disk" || ! "$part" =~ ^[0-9]+$ || -z "$uuid" ]]; then
  echo "Cannot identify the disk, partition number and PARTUUID for $device." >&2
  exit 1
fi

loader='\EFI\nixos-cachyos-eac\systemd-bootx64.efi'
base="$esp/EFI/nixos-cachyos-eac"
id="cachyos-eac-$(basename "$system" | cut -d- -f1)"
entry="$id.conf"
dir="$base/$id"

exec 9>/run/lock/cachyos-eac-boot
flock 9

copy_file() {
  install -m644 "$1" "$2.tmp"
  mv -f "$2.tmp" "$2"
}

if [[ $1 == install ]]; then
  # Keep installed entries bootable after Nix garbage collection.
  mkdir -p /nix/var/nix/gcroots/cachyos-eac "$dir" "$esp/loader/entries"
  ln -sfn "$system" "/nix/var/nix/gcroots/cachyos-eac/$id"
  copy_file "$bootloader" "$base/systemd-bootx64.efi"
  copy_file "$system/kernel" "$dir/bzImage.efi"
  install -m600 "$system/initrd" "$dir/initrd.tmp"
  if [[ -x "$system/append-initrd-secrets" ]]; then
    "$system/append-initrd-secrets" "$dir/initrd.tmp"
  fi
  mv -f "$dir/initrd.tmp" "$dir/initrd"
  cat > "$esp/loader/entries/$entry.tmp" <<BLS
title NixOS (CachyOS EAC) $id
sort-key nixos-cachyos-eac
linux /EFI/nixos-cachyos-eac/$id/bzImage.efi
initrd /EFI/nixos-cachyos-eac/$id/initrd
options init=$system/init $(cat "$system/kernel-params")
BLS
  mv -f "$esp/loader/entries/$entry.tmp" "$esp/loader/entries/$entry"
  sync -f "$esp"
fi

find_firmware_entry() {
  local line
  while IFS= read -r line; do
    if [[ $line =~ ^Boot([0-9a-fA-F]{4}) && ${line,,} == *",${uuid,,},"* && ${line,,} == *"${loader,,}"* ]]; then
      printf '%s\n' "${BASH_REMATCH[1]}"
      return
    fi
  done <<< "$1"
}

firmware=$(efibootmgr -v)
number=$(find_firmware_entry "$firmware")
if [[ $1 == install ]]; then
  if [[ -z "$number" ]]; then
    efibootmgr --create-only --disk "/dev/$disk" --part "$part" --label 'NixOS (CachyOS EAC)' --loader "$loader"
  fi
  printf 'Installed %s on %s\n' "$entry" "$esp"
else
  if [[ -z "$number" || ! -f "$esp/loader/entries/$entry" ]]; then
    echo "Install this EAC generation before selecting it." >&2
    exit 1
  fi
  bootctl --esp-path="$esp" set-oneshot "$entry"
  if ! bootctl --esp-path="$esp" set-timeout-oneshot 1; then
    bootctl --esp-path="$esp" set-oneshot "" || true
    exit 1
  fi
  if ! efibootmgr --bootnext "$number"; then
    bootctl --esp-path="$esp" set-timeout-oneshot "" || true
    bootctl --esp-path="$esp" set-oneshot "" || true
    exit 1
  fi
  echo "The EAC system is selected for the next reboot."
fi
