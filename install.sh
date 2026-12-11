#!/usr/bin/env bash
# Install the PRH PPMD/TGPU "intermittently unavailable sensor" DKMS patch
# for NVIDIA open kernel modules (issue NVIDIA/open-gpu-kernel-modules#1549).
#
# What it does, idempotently:
#   1. Finds every /usr/src/nvidia-<version> DKMS tree (Arch/CachyOS
#      nvidia-open-dkms layout; also accepts a raw upstream git checkout
#      via $NV_PRH_SRCROOT, no root needed in that mode).
#   2. Copies patches/0001-*.patch into <tree>/patches/ and registers it
#      in dkms.conf (PATCH[i]=...), so DKMS applies it on every build.
#   3. Removes any cached DKMS build (dkms install alone would reuse a
#      pre-patch build) and rebuilds for every kernel with headers.
#      Kernels that previously had this module installed but are skipped
#      or fail make the script exit nonzero -- never a silent "Done".
#
# Re-run after every nvidia-open-dkms update: pacman overwrites
# /usr/src/nvidia-<ver>/dkms.conf and drops patches/.
set -euo pipefail

PATCH_NAME="0001-prh-no-assert-on-unavailable-ppmd-tgpu-sensor.patch"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PATCH_FILE="$HERE/patches/$PATCH_NAME"

[ -r "$PATCH_FILE" ] || { echo "missing $PATCH_FILE" >&2; exit 1; }

if [ -n "${NV_PRH_SRCROOT:-}" ]; then
  # Upstream git checkout: patch the working tree directly.
  gitc=(git -c "safe.directory=$NV_PRH_SRCROOT" -C "$NV_PRH_SRCROOT")
  if "${gitc[@]}" apply --check "$PATCH_FILE" 2>/dev/null; then
    "${gitc[@]}" apply "$PATCH_FILE"
    echo "applied to $NV_PRH_SRCROOT"
  elif "${gitc[@]}" apply --reverse --check "$PATCH_FILE" 2>/dev/null; then
    echo "already applied to $NV_PRH_SRCROOT"
  else
    echo "patch does not apply to $NV_PRH_SRCROOT (wrong version?) -- see git apply error:" >&2
    "${gitc[@]}" apply --check "$PATCH_FILE" >&2 || true
    exit 1
  fi
  exit 0
fi

[ "$(id -u)" -eq 0 ] || { echo "run with sudo: sudo $0" >&2; exit 1; }

register_tree() {
  local tree="$1" conf="$1/dkms.conf" idx line
  [ -f "$conf" ] || { echo "skip $tree (no dkms.conf)" >&2; return 1; }
  mkdir -p "$tree/patches" || return 1
  cp -f "$PATCH_FILE" "$tree/patches/$PATCH_NAME" || return 1
  line="PATCH[0]=\"$PATCH_NAME\""
  if grep -qFx "$line" "$conf"; then
    echo "already registered in $conf"
    return 0
  fi
  # find first free PATCH index (0 may belong to a distro patch)
  idx=0
  while grep -q "^PATCH\[$idx\]=" "$conf"; do idx=$((idx + 1)); done
  printf '\n# Applied by nvidia-prh-ppmd-patch install.sh (issue #1549)\nPATCH[%s]="%s"\n' \
    "$idx" "$PATCH_NAME" >>"$conf" || return 1
  echo "registered PATCH[$idx] in $conf"
}

# shellcheck disable=SC2012
trees=$(ls -d /usr/src/nvidia-*/ 2>/dev/null | sed 's:/$::' || true)
[ -n "$trees" ] || {
  echo "no /usr/src/nvidia-* DKMS tree found." >&2
  echo "Install the DKMS driver first, e.g. on CachyOS/Arch:" >&2
  echo "  sudo pacman -R linux-cachyos-nvidia-open        # whichever prebuilt variant you run" >&2
  echo "  sudo pacman -R linux-cachyos-lts-nvidia-open    # (separate -R per variant)" >&2
  echo "  sudo pacman -S  nvidia-open-dkms" >&2
  exit 1
}

failed=0
for tree in $trees; do
  ver="${tree#/usr/src/nvidia-}"
  register_tree "$tree" || { failed=1; continue; }

  # Kernels that currently have this module must have it again afterwards.
  must=()
  for kdir in /lib/modules/*/; do
    kver="$(basename "$kdir")"
    [ -e "/lib/modules/$kver/updates/dkms/nvidia.ko.zst" ] || \
    [ -e "/lib/modules/$kver/updates/dkms/nvidia.ko.xz" ] || \
    [ -e "/lib/modules/$kver/updates/dkms/nvidia.ko" ] || continue
    must+=("$kver")
  done

  # dkms install reuses a cached build even when dkms.conf gained a PATCH,
  # so remove first to force a patched rebuild.
  remove_failed=0
  dkms remove "nvidia/$ver" --all >/dev/null 2>&1 || remove_failed=1
  st="$(dkms status 2>/dev/null || true)"
  if [ "$remove_failed" -eq 1 ] || grep -q "^nvidia/$ver" <<<"$st"; then
    echo "ERROR: could not remove cached nvidia/$ver build; patched rebuild not guaranteed" >&2
    failed=1
    continue
  fi

  done_kernels=""
  for kdir in /lib/modules/*/; do
    kver="$(basename "$kdir")"
    if [ ! -e "/lib/modules/$kver/build" ]; then
      echo "skip $kver (no kernel headers)"
      continue
    fi
    echo "=== dkms install nvidia/$ver -k $kver ==="
    if dkms install "nvidia/$ver" -k "$kver" 2>&1 | tail -n 20; then
      done_kernels="$done_kernels $kver"
    else
      echo "ERROR: dkms install failed for $kver -- log: /var/lib/dkms/nvidia/$ver/$kver/x86_64/log/make.log" >&2
      failed=1
    fi
  done

  for kver in "${must[@]:-}"; do
    [ -n "$kver" ] || continue
    case " $done_kernels " in
      *" $kver "*) ;;
      *) echo "ERROR: $kver had nvidia/$ver installed but was not rebuilt (headers missing or build failed)" >&2; failed=1 ;;
    esac
  done
done

[ "$failed" -eq 0 ] || { echo "FAILED: see errors above; do not rely on the installed module yet." >&2; exit 1; }

echo
echo "Done. Reboot (or reload the modules when the GPU is idle) to pick up the patched module."
echo "Verify after reboot:"
echo "  for i in \$(seq 20); do cat /sys/firmware/acpi/platform_profile >/dev/null; done"
echo "  sleep 2"
echo "  journalctl -k -b --since '-30s' | rg 'failed to get (platform power mode|target temp)'   # expect no output"
echo "  dkms status | rg nvidia"
echo "Note: a residual 'PshareStatus' assert (:1505) is outside this patch's scope."
