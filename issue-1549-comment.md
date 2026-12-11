Local DKMS workaround live and verified on the reporting machine (LOQ 15APH8, RTX 4050 Laptop, BIOS LYCN46WW, 620.85.02, kernel 7.3.8-1-cachyos):

https://github.com/Qiiks/nvidia-prh-ppmd-dkms-patch

Root-cause narrowing vs. my earlier NVPCF_3X hypothesis: NVPCF_3X is inert here (PRH UUIDs are probed before NVPCF in `dsmOrderOfPrecedenceList`, and both share the NPCF GUID at different revisions — the BIOS requires rev 0x0200). The 615.78.08 → 620.85.02 delta in `platform_request_handler_ctrl.c` / `platform_request_handler.c` is rename-only (`GPS_*` → `PFM_REQ_HNDLR_*`, identical GUIDs and subfunction numbers).

The defect is the assert contract. `pfmreqhndlrGetPerfSensorCounterById_IMPL` returns `NV_ERR_INVALID_DATA` for stale/invalid counters, and its own comment (platform_request_handler_ctrl.c:1467-1471) says sensors "may be intermittently available". Every other caller treats that return as unavailable-data, silently (GET_PERF_SENSOR :537-549 sets `AVAILABLE=FALSE`; `pfmreqhndlrGetPerfSensorCounters` :2573-2579 skips; PM1 :583-593). Only `_pfmreqhndlrUpdatePpmdLimit` (:2113-2120) and `_pfmreqhndlrUpdateTgpuLimit` (:2169-2177) assert on it and bail — the PPMD one before emitting `NV2080_NOTIFIERS_PLATFORM_POWER_MODE_CHANGE` (:2149), so `nvidia-powerd` keeps its previous/default budget.

On this BIOS, PSHAREPARAMS CURRENT_LIMITS replies consistently set the TGPU status bit but not PPMD (this boot pre-patch: 30,812 PPMD asserts vs 1 target-temp assert) — exactly the documented intermittent case. Each `platform_profile` read (lenovolegionlinux issues a live WMI transaction per read) generates two 0xC0 notifications → two status-change events → an assert pair, hence the ~1 Hz storm, and no power-mode notify ever reaches powerd until it is restarted and re-queries.

Fix in the patch: in both updaters, `NV_ERR_INVALID_DATA` / `NV_ERR_NOT_SUPPORTED` from the getter now means "unavailable this sample" — return `NV_OK`, keep cached `ppmMaskCurrent`/`ppmIdxCurrent`/target-temp, no assert, no notify. Counters are reset before each update (:2471-2472), so the next event re-samples; the first reply carrying the PPMD bit notifies normally. All other error codes keep the assert.

Verified live after reboot on the patched DKMS build (nvidia-open-dkms 620.85.02 + `PATCH[0]`):

- 30× `cat /sys/firmware/acpi/platform_profile` → assert delta 0 (PPMD + target-temp); idle +10 s → 0. Pre-patch same test: +66.
- `platform_profile` performance → balanced → performance moves `enforced.power.limit` 95 W → 80 W → 95 W with no `nvidia-powerd` restart and no assertions.

Caveats: (1) if a given BIOS never sets the PPMD bit at runtime, the notify still cannot fire — behavior is then identical to stock (cached budget kept) minus the assert storm; the residual `PshareStatus` assert at :1505 also remains. (2) Shipped as a DKMS patch (Arch/CachyOS `nvidia-open-dkms`; installer re-run needed after each driver update). Happy to upstream this shape as a PR against the module source if you prefer it landed here.
