# NVIDIA PRH PPMD sensor DKMS patch

Issue of record: NVIDIA/open-gpu-kernel-modules#1549
("620.70.06: platform power mode unreadable (NV_ERR_INVALID_DATA at
platform_request_handler_ctrl.c:2118), GPU stuck at base clock").
Reproduces unchanged on installed 620.85.02, kernel 7.3.8-1-cachyos,
Lenovo LOQ 15APH8 / RTX 4050 Laptop: 30,812 asserts this boot.

## Root cause (ce-debug Phase 2)

Causal chain, all file:line verified against upstream tag 620.85.02:

1. Trigger: any reader of `/sys/firmware/acpi/platform_profile`
   (lenovolegionlinux issues a live WMI GETSMARTFANMODE per read, no
   caching) → firmware `Notify(PEGP,0xC0)` + `Notify(NPCF,0xC0)`.
2. Driver: `pfmreqhndlrHandleStatusChangeEvent`
   (platform_request_handler_ctrl.c:1489) → PSHARESTATUS (NV_OK) →
   counters reset (:2471-2472) → `_pfmreqhndlrUpdateTgpuLimit` (:2474)
   then `_pfmreqhndlrUpdatePpmdLimit` (:2483).
3. Sampling: one PSHAREPARAMS CURRENT_LIMITS call updates both TGPU and
   PPMD counters (:2684-2688). Reply status bit for TGPU is set; for
   PPMD it is not — the spec-expected intermittent case documented at
   :1467-1471 ("limits are only available if the SBIOS wants that
   particular sensor limited... intermittently available").
   `_pfmreqhndlrUpdateCounter` therefore marks PPMD `bInvalid`
   (:2054). Observed ratio this boot: PPMD asserts 30,812 vs target-temp
   asserts 1 — same replies, TGPU succeeds, PPMD bit absent.
4. Getter `pfmreqhndlrGetPerfSensorCounterById_IMPL` returns
   `NV_ERR_INVALID_DATA` for stale/invalid counters (:1474-1485) —
   documented "counter not available" code. Every other caller treats
   it as unavailable-data, silently: GET_PERF_SENSOR (:540-549),
   GetPerfSensorCounters (:2573-2579), PM1 (:583-593).
5. Defect: the two limit updaters are the only callers that assert:
   `_pfmreqhndlrUpdatePpmdLimit` (:2118) and
   `_pfmreqhndlrUpdateTgpuLimit` (:2175) `NV_ASSERT_OK_FAILED(...)` on
   the unavailable return, bail, and (PPMD) never emit
   `NV2080_NOTIFIERS_PLATFORM_POWER_MODE_CHANGE` (:2149).
6. Symptom: `nvidia-powerd` keeps its prior/default budget; GPU sits
   at SW Power Cap under load. Restarting powerd re-queries and
   restores the budget. Storm rate = platform_profile poll rate.

615.78.08 → 620.85.02 diff in this subsystem is rename-only
(GPS_* → PFM_REQ_HNDLR_*, identical GUIDs/subfunction numbers) plus
the inert-here NVPCF_3X enum addition; `NV_ERR_INVALID_DATA` semantics
unchanged. The assert-on-unavailable contract is the defect; a poller
trigger merely exposes it at dump volume (also reproduced on Lenovo
Legion Pro 7, RTX 5090, 620.85.02 — issue comment 2026-12-10).

## Fix (convergent, caller-side only)

In `platform_request_handler_ctrl.c`, both updaters: treat
`NV_ERR_INVALID_DATA` (and `NV_ERR_NOT_SUPPORTED`) from the getter as
"sensor unavailable this sample" — return `NV_OK`, keep prior cached
mask/index/target-temp, emit no notification. Retry happens naturally:
every status-change event resets both counters (:2471-2472) and
re-samples, so the first event where SBIOS sets the PPMD bit delivers
the notify. All other error codes keep the existing assert.

No getter, sampling, or DSM-selection changes. No fabricated notify
with stale data.

## Packaging / stickiness

- Local driver is the prebuilt `linux-cachyos-nvidia-open`
  (620.85.02), which DKMS cannot patch. Switch both kernels
  (7.3.8-cachyos, 6.18.67-cachyos-lts) to distro package
  `nvidia-open-dkms` 620.85.02-1 (same versions in cachyos/extra).
- Ship `patches/0001-*.patch` (paths relative to DKMS source root,
  `-p1`) + idempotent `install.sh`: copies patch into
  `/usr/src/nvidia-<ver>/`, registers it in `dkms.conf`
  (`PATCH[0]=...` / `PATCH_MATCH[0]=...` semantics verified against
  dkms 3.4.5), forces `dkms install` for all installed kernels.
  Re-running after a pacman update of nvidia-open-dkms re-applies.
- Also usable upstream: same patch applies to NVIDIA/open-gpu-kernel-
  modules at `src/nvidia/src/kernel/platform/...` (different strip
  root in git tree vs DKMS tarball — installer detects both).

## Verification

- Build: `dkms install nvidia/620.85.02` succeeds for both kernels.
- Binary check: `strings nvidia.ko | rg 'failed to get platform power
  mode'` absent in patched build (present in stock build).
- Live check (needs reboot; modules busy in this session):
  `sleep 30` with platform_profile being polled →
  assert count delta 0; profile switch / AC cycle under load →
  `enforced.power.limit` follows platform budget without
  `systemctl restart nvidia-powerd`.

## Non-goals

- lenovolegionlinux sysfs-read amplification (separate upstream).
- NVPCF_3X precedence question (inert on this platform; left for NVIDIA).
- PSHARESTATUS assert at :1505 (healthy on affected machines).
