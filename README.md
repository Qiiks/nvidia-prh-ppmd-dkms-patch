# nvidia-prh-ppmd-patch

DKMS patch for NVIDIA/open-gpu-kernel-modules#1549:
**`NV_ERR_INVALID_DATA` assert storm at `platform_request_handler_ctrl.c:2118` /
`:2175`, GPU stuck at SW Power Cap on 620.x open modules.**

## The bug

`pfmreqhndlrGetPerfSensorCounterById()` returns `NV_ERR_INVALID_DATA` when a
perf sensor is not available *right now*. The driver's own comment says this
is expected: *"some counters may be reported as available, but may not be
available under some conditions … so these sensors may be intermittently
available."* Every caller except two treats that return as plain
"unavailable".

`_pfmreqhndlrUpdatePpmdLimit()` and `_pfmreqhndlrUpdateTgpuLimit()` instead
asserted (`NV_ASSERT_OK_FAILED`) on it. On Lenovo LOQ/Legion BIOSes the
SBIOS omits the PPMD bit from PSHAREPARAMS `CURRENT_LIMITS` replies, so
every platform status-change event — e.g. every
`/sys/firmware/acpi/platform_profile` read, which lenovolegionlinux turns
into a live firmware transaction — logged an assertion (~1 Hz, tens of
thousands per boot) and the `PLATFORM_POWER_MODE_CHANGE` notification was
never emitted. `nvidia-powerd` kept its previous/default power budget and
the GPU sat at `SW Power Cap` under load; restarting `nvidia-powerd`
masked it by re-querying.

## The fix

`patches/0001-prh-no-assert-on-unavailable-ppmd-tgpu-sensor.patch`:
in both updaters, `NV_ERR_INVALID_DATA` / `NV_ERR_NOT_SUPPORTED` from the
getter now means "unavailable this sample" — return `NV_OK`, keep the
cached platform power-mode mask/index and target temp, no assert, no
notification. Counters are reset before each update, so the next
status-change event re-samples; the first reply that carries the PPMD bit
notifies clients normally. Genuine errors still assert.

Verified against upstream tags 615.78.08 (clean), 620.70.06 and 620.85.02
(broken on 620.x; subsystems rename-only diff, same getter contract).

## Install (Arch / CachyOS, DKMS)

The distro prebuilt module packages (`linux-cachyos-nvidia-open` etc.)
cannot be patched; switch to the DKMS package of the same version first:

```sh
sudo pacman -R linux-cachyos-nvidia-open        # whichever prebuilt variant(s) you run,
sudo pacman -R linux-cachyos-lts-nvidia-open    # one -R per installed variant
sudo pacman -S nvidia-open-dkms
sudo ./install.sh
sudo reboot
```

`install.sh` copies the patch into `/usr/src/nvidia-<ver>/patches/`,
registers `PATCH[0]=...` in its `dkms.conf`, and builds for every
installed kernel. **Re-run it after every `nvidia-open-dkms` update** —
pacman overwrites the DKMS tree.

Other distros: copy the patch into your DKMS source tree's `patches/`
dir, add the `PATCH[0]` line to `dkms.conf`, `dkms install nvidia/<ver>`.

Upstream git checkout instead: `NV_PRH_SRCROOT=~/open-gpu-kernel-modules ./install.sh`
(drop the `a/`/`b/` prefixes are handled by `git apply`).

## Verify

```sh
# drive status-change events the way lenovolegionlinux polling does:
for i in $(seq 20); do cat /sys/firmware/acpi/platform_profile >/dev/null; done
sleep 2
journalctl -k -b --since '-30s' | rg 'failed to get (platform power mode|target temp)'  # expect no output
dkms status | rg nvidia
```

A residual `PshareStatus` assert (`platform_request_handler_ctrl.c:1505`,
healthy on affected machines) is outside this patch's scope.

Symptom check: switch `platform_profile` / unplug AC under GPU load —
`nvidia-smi --query-gpu=enforced.power.limit --format=csv` should follow
the platform budget *without* `systemctl restart nvidia-powerd`.

## Status

Verified live 2026-12-11 on the reporting machine (LOQ 15APH8, RTX 4050
Laptop, 620.85.02): after reboot on the patched DKMS build (+ regenerated
initramfs), 30× `platform_profile` reads → assert delta 0 (pre-patch: +66);
95 W → 80 W → 95 W with no `nvidia-powerd` restart. Comment on
NVIDIA/open-gpu-kernel-modules#1549; upstream PR:
https://github.com/NVIDIA/open-gpu-kernel-modules/pull/1657

The lenovolegionlinux per-read WMI amplifier is fixed upstream
(commit `32b42dde3`, "read live GetThermalMode on LOQ 15APH8 (82XT)",
closes their #677 — but not yet in a release; installed 0.1.10 still
issues the live read per sysfs access). This patch removes the NVIDIA-side
assert storm regardless of which side stops triggering it.
