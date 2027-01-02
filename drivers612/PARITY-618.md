# a52sxq parity audit: 5.4 baseline vs 6.18 build (CI vendor parts)

2027-01-02. Offline audit only: no 6.18 phone boot log exists. Baseline is
`drivers612/PARITY-2026-11-18.md` (5.4 ROM kernel vs 6.12). The 6.18 state is read from
`bsp618/PORT-STATUS.md`, `bsp618/SURVEY.md`, `ci/build-variant.sh`,
`ci/build-vendor-parts.sh`, the stage load lists and the 6.18 DT build.

OneUI-specific items (Samsung DeX/touchpad naming, sec_* sysfs/classes, Samsung netd BPF maps,
OneUI menus and vendor rc files) are excluded. Low-level hardware that AOSP also uses (watchdog,
thermal, RNG, hall, grip, USB, audio) is included.

Legend: **closed** = fixed in this change or already in 6.18; **open** = still missing;
**skip** = not needed without OneUI. "Phone check" means not yet confirmed on a phone.

## Closed in 6.18

| Item | 5.4 baseline | 6.18 state after this change |
|---|---|---|
| Bluetooth audio over SLIMbus | `bam_dma`, `slimbus`, `slim-qcom-ngd-ctrl`, `bt_fm_slim` loaded; sound node `qcom,wcn-btfm = <1>` | Stage order now loads `btslim` after `wlanb` (needs `btpower`) and before `audio`. `qcom,wcn-btfm` set by `build-vendor-parts.sh`. Host build only, not phone tested. |
| USB audio offload | `snd-usb-audio-qmi` loaded | Stage order now loads `usbaudio` after `wlanb` and before `audio`; removed from extras. Host build only. |
| USB host Ethernet | `usbnet`, `cdc_ether`, `cdc_ncm`, `r8152`, `asix`, `ax88179_178a`, `mii` loaded | Already in extras load list. Not phone tested. |
| USB gadget functions | `usb_f_cdev`, `usb_f_ccid`, `usb_f_qdss` builtin | Added to extras load list. `diag` is userspace FunctionFS; `audio_source` is AOA and not ported (skip). |
| Hardware RNG / QRNG | `/soc/qrng@10d3000` (`qcom,msm-rng`) bound; `/dev/hw_random` has a provider | DT fix now in `build-vendor-parts.sh` (`qcom,msm-rng`, clocks/interconnect props) and `qrng_dlkm.ko` is in extras. Not phone tested. |
| Flip-cover hall sensor | `/soc/hall_keys` enabled, input `hall` | DT fix now in `build-vendor-parts.sh` (`status okay`, label `hall`, `linux,code = 0`). Not phone tested. |
| Grip/SAR sensor | `i2c-gpio` bus 17 + `sx9360` bound, input `grip_sensor` | 6.18 survey builds `i2c-algo-bit.ko`, `i2c-gpio.ko`, `sx9360.ko`; added to extras load list. DT nodes exist in the board DT. Not phone tested. |
| ARGOS / CPU limit | `SEC_ARGOS` + `CPU_FREQ_LIMIT`, DDR vote via `gem_noc`/`mc_virt` | `cpufreq_limit.ko` and `sec_argos.ko` added to extras, loaded after core; `build-vendor-parts.sh` adds the `interconnects` property to `/soc/argos`. Host test `test-ddr-vote.py` runs in CI. Not phone tested. |
| ADSP factory | `adsp_factory` + `sensors_ssc` builtin | `adsp_factory_dlkm.ko` in extras; custom node exists. Not phone tested. |
| LPM / sleep stats | `qcom_lpm`, `qcom_stats` loaded | Both in extras. Not phone tested. |
| Bus DCVS battery-alarm modem map | 5.4 does not keep the modem cooling map on the trip that resets the alarm | `drivers612/busdcvs/dt-fix.sh` applied in DT build; host test `test-dt-bcl-modem.sh` in CI. Not phone tested. |
| WLAN release logging | 5.4 had no seven debug options in release | `build.sh` forces `REL_LOG=n` for seven options, `WLAN_DEBUG_LOG=1` opts out, `check` rejects debug defines. CI now runs `test-check.sh` (default args and opt-out), `test-debug-options.py`, and greps the built `kbuild_defines.h`. Not phone tested. |
| WLAN 137 patches from `3790bd03` | 5.4 baseline drivers | Ported in `ff2abf9`; 6.18 builds the same `drivers612/conn/wlan` tree. Not phone tested. |

## Open gaps (non-OneUI)

| Pri | Gap | 6.18 evidence | Action |
|---|---|---|---|
| P1 | Hardware watchdog | `qcom_wdt_core.ko` and `gh_virt_wdt.ko` are in `BLOCK_RE`; `qcom_soc_wdt.ko` is not in the load list; the non-OneUI `WDT=a52` module is not built in CI. `/soc/qcom,wdt@17c10000` has no driver. | Port the `WDT=a52` variant to 6.18 and test suspend/resume first. Check that a hang resets the phone and that s2idle does not bite. |
| P1 | Thermal sensors and maps | CI loads ADC TM5, PMIC alarm, BCL, `qti_qmi_cdev`, `qti_qmi_sensor`, `thermal_pause`, CPU hotplug/devfreq/voltage cooling. Missing: custom `qmisensor` build (dist `qti_qmi_sensor` has no `msm_skin_therm`), `sec_thermistor.ko`, `cdsprm.ko`, `msm_lmh_dcvs.ko`, `smp2p_sleepstate.ko`. | Add custom qmisensor (or fix the sensor list), load `sec_thermistor` only after modem is up, then `cdsprm`, `msm_lmh_dcvs`, `smp2p_sleepstate`. Check zones and cooling maps on the phone. |
| P1 | Watchdog / suspend interaction | Not tested on 6.18. | Test after watchdog module is enabled: `echo mem > /sys/power/state`, screen off for 10 min, wake. |
| P1 | Unused clock/regulator/pd flags | `vendor-cmdline.txt` still has `clk_ignore_unused pd_ignore_unused regulator_ignore_unused`. 5.4 did not have them. | Remove one flag at a time on a test phone after checking consumers; watch idle drain and boot logs. |
| P2 | `qti_qmi_sensor` sensor name | 6.12 dmesg showed `Unknown sensor:msm_skin_therm`; 6.18 uses the same dist index. | Verify on 6.18 dmesg. If it fails, use the custom qmisensor or remove the unknown name from DT. |
| P2 | `sec_thermistor` | Built as an OOT module but not loaded. 6.12 disabled it because PA/WF read 70 C without a modem. | Load only when the modem runs; check `/sys/class/sec/sec-*-thermistor`. |
| P2 | `smp2p_sleepstate`, `cdsprm`, `msm_lmh_dcvs` | Built, not in load list. | Load and check for probe errors and thermal cdevs. |
| P2 | Video HEVC/VP9 and audio `hw:24` | Not covered by this change; 6.18 is ported from the same 6.12 audio/video tree. | Check `cat /proc/asound/pcm`, play a HEVC clip. These are 6.12 source-port items, not load-list regressions. |
| P2 | Scheduler/WALT sysctl paths | The ROM writes 5.4 `/proc/sys/kernel/sched_*` and `schedutil/*` paths. 6.18 uses `/proc/sys/walt` and WALT governor. ROM-side script issue. | Fix the ROM post-boot script and `powerhint.json` paths for 6.x. |
| P2 | `clk_ignore_unused` family | Same as above. | Same. |

## Excluded OneUI-only items

These are in the 5.4 tree but not needed for a non-OneUI ROM: Samsung DeX/touchpad naming,
`sec_touchpad`, `sec_*` sysfs classes, `sec_thermistor` HAL nodes if no Samsung HAL consumes them,
`input_booster`, `SEC_MM`/`ION_RBIN_HEAP`, `SEC_DEBUG`/`SEC_LOG_BUF`/last_kmsg, `SEC_PARAM`,
`SEC_ABC`, `PROC_STLOG`/`FSLOG`/`DLOG`, `SDFAT`, Samsung netd BPF maps and `semUidBPF`,
OneUI `argosd`-only net boost paths (the kernel ARGOS CPU/DDR boost is kept above),
and `qpnp_pon` input rename (`pmic_pwrkey`/`pmic_resin` vs `qpnp_pon`).

Note: ARGOS is kept because the kernel module and DDR vote also work with a non-OneUI userspace
that opens `/dev/network_throughput`; if nothing writes that node, loading `sec_argos.ko` is inert.

## How to verify the `3790bd03` changes on the phone

Build the 6.18 image from the pushed `6.18-dev` commit, boot it, then use `adb`.

### 1. ARGOS DDR vote and CPU boost (`d7d8db8`, `ff2abf9` parts)

```sh
adb shell 'lsmod | grep -E "cpufreq_limit|sec_argos"'
adb shell 'cat /sys/class/misc/network_throughput/argos_status'
adb shell 'ls -l /proc/device-tree/soc/argos; xxd /proc/device-tree/soc/argos/interconnects'
adb shell 'pidof argosd; logcat -b radio -s ARGOS'
adb shell 'cat /sys/devices/system/cpu/cflm/info | grep "\[3\]"'
```

Expected: both modules loaded; `argos_status` shows `cpu: cpufreq_limit` and `ddr: icc` (not
`ddr: none`); `/proc/device-tree/soc/argos/interconnects` exists; `argosd` stays running (not
restarting); after a WLAN iperf3 run above 20 Mbps, `cflm/info` shows the ARGOS limit matching the
WIFI TX table (`576000` for the 20 Mbps row, `2131200` for the 200 Mbps row). The DDR vote should
appear as a vote on `mc_virt`/`gem_noc` if the interconnect debugfs is available.

If `argos_status` reports `ddr: none`, the `interconnects` property is missing or the DT overlay
did not apply. Check `fdtget -t x /proc/device-tree/soc/argos interconnects`. If the property is
present, check `dmesg | grep -i "DDR path unavailable"`: ARGOS now retries `of_icc_get()` when the
status or a vote runs, and logs the exact ICC error code. On non-OneUI ROMs `argosd` is absent,
so `pidof argosd` is normally empty and the ARGOS node stays at 0 requests until userspace writes
`/dev/network_throughput`.

### Thermal ADC monitor zones (`0173`)

`qcom-spmi-adc-tm5` on 6.18 must ignore the stale `IIO_VAL_INT` return check: 6.18
`iio_read_channel_processed()` returns 0 on success. Without this patch the four ADC thermal zones
(`quiet`, `camera`, `rear-cam`, `xo-therm-usr`) are disabled with
`Unable to get temperature, disabling!`. After this patch, check that no thermal zone is disabled
and that the `qcom-spmi-adc-tm5` zones report temperatures.

### 2. Bus DCVS battery-alarm modem cooling map fix (`9ddeef5`, `d8a67e5`)

```sh
adb shell 'dmesg | grep -iE "bcl|battery|modem|thermal|cooling"'
adb shell 'ls /sys/class/thermal/thermal_zone*/type'
adb shell 'cat /sys/class/thermal/thermal_zone*/type | nl'
```

Expected: no BCL or battery-alarm probe error; the battery-alarm trip no longer references a
modem cooling device. Trigger a controlled battery/thermal test or read the DT cooling maps from
the device to confirm the modem map is absent. On the host, `bash drivers612/busdcvs/test-dt-bcl-modem.sh`
tests the same DT rule on the built `vendor_boot.dtb`.

### 3. WLAN 137 patches and release logging (`ff2abf9`)

```sh
adb shell 'lsmod | grep -i wlan'
adb shell 'dmesg | grep -iE "qcacld|wlan|wifi" | tail -100'
adb shell 'cat /sys/module/wlan/parameters/* 2>/dev/null'
```

Then: connect to a 2.4 and 5 GHz AP, run an iperf3 transfer, toggle Wi-Fi off/on, suspend and
resume, roam between two APs if available, test PMKSA caching, and start a hotspot. Watch for
firmware crashes, `WLAN_LOG_DEBUG`/`VERBOSE_DEBUG`/`DP_TRACE` logs, or an oops. CI verifies the
default build has all seven release logging options set to `n` and the built `kbuild_defines.h`
contains none of the debug defines.

## Phone checks for the newly closed gaps

```sh
# Bluetooth SLIMbus / USB audio
adb shell 'lsmod | grep -E "slim|bt_fm_slim|snd-usb-audio-qmi|bam_dma"'
adb shell 'dmesg | grep -iE "slim|btfm|usb-audio"'
# make a BT call or play BT audio; plug a USB-C DAC

# QRNG
adb shell 'cat /sys/class/misc/hw_random/rng_available; ls -l /dev/hw_random'
adb shell 'dmesg | grep -iE "rng|qrng"'
adb shell 'logcat -b all -d | grep -i "prng_seeder"'

# Hall cover
adb shell 'getevent -lp | grep -A5 hall'

# Grip sensor
adb shell 'ls /sys/class/sensors/grip_sensor 2>/dev/null; dmesg | grep -i sx9360'

# Watchdog (after the module is loaded)
adb shell 'ls -l /dev/watchdog* /sys/class/watchdog/*'
```
