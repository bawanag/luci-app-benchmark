# luci-app-benchmark

**English** | [中文](README_ZH.md)

A LuCI page, **Status → Benchmark**, for testing how stable an OpenWrt device is under load. You can use it on
battery-powered 4G/5G hotspots, ARM routers and x86 soft routers.

- **Stress test**: [stress-ng](https://github.com/ColinIanKing/stress-ng) with any number of CPU workers, any CPU
  method, optional memory stress, a duration and a temperature guard.
- **LAN speed test**: an [iperf3](https://github.com/esnet/iperf) server that you switch on and off. The page shows the
  client commands and the live server log.
- **Live monitor**: refreshes every 2 s.
  - CPU load and frequency per core and per cluster.
  - Memory.
  - Temperatures grouped as CPU, board, storage, GPU, radio and battery.
  - Fan speed and PWM duty.
  - Thermal throttling.
  - Power.

Everything shown is detected on the running device. Sections with no data on that device are left out of the page.

## Safe by default

| | stress-ng | iperf3 server |
|---|---|---|
| State after install | off | off |
| State after reboot | off. There is no init script and the pid and state files live in `/var/run` (tmpfs) | off, for the same reasons |
| How it stops | Stop button, the set duration, the temperature guard, a reboot, or removing the package | Stop button, a reboot, or removing the package |
| Network exposure | none | TCP/UDP 5201. No firewall rule is added, so on a default OpenWrt firewall (`wan` input `REJECT`) only the LAN can reach it |

The temperature guard checks every thermal zone and hwmon sensor every 2 s. It ends the run as soon as any of them
reaches the limit (default 95 °C; 0 turns it off). The page then shows which sensor stopped the run.

Only logged-in LuCI users with the `luci-app-benchmark` ACL can call the backend. The `status` and `methods` calls
need read access; starting and stopping need write access.

## What is detected

| Reading | Source | Typical devices |
|---|---|---|
| CPU load | `/proc/stat` deltas | all |
| Frequency, governor, caps | `/sys/devices/system/cpu/cpufreq/policy*` | all with cpufreq |
| Core names | `/proc/cpuinfo` (Arm `CPU part` → Cortex-A55/A76/…, or `model name`) | all |
| Temperatures | hwmon (`coretemp`, `k10temp`, `nvme`, `drivetemp`, `acpitz`, `nct67xx`, `it87`, …) and thermal zones. A zone also exported through hwmon is shown once | all |
| Fans | hwmon `fan*_input` (RPM) with the matching `pwm*`. A PWM-only fan shows its duty | soft routers, mini PCs |
| CPU package power, measured | RAPL `/sys/class/powercap/intel-rapl:*` energy counters | x86 (Intel; AMD on newer kernels) |
| Power, measured | hwmon `power*_input` / `power*_average` | boards with INA2xx or similar |
| CPU power, estimated | Energy Model in debugfs (`/sys/kernel/debug/energy_model`): each core's full-load power at its current frequency × its load | Arm SoCs with an EM (phones, hotspots) |
| Battery | `/sys/class/power_supply`: voltage, current, power, charge, status, temperature and USB or mains input | hotspots, portable routers |
| Throttling | thermal `cooling_device*` with a non-zero `cur_state` | all |

The power readings follow the approach of open-source tools such as
[powertop](https://github.com/fenrus75/powertop), [s-tui](https://github.com/amanusk/s-tui) and turbostat, which use
RAPL energy counters. Arm devices have no such meter, so the page estimates CPU power from the kernel's Energy Model,
the same table the Energy Aware Scheduler uses. The estimate leaves out leakage, DRAM, modem and Wi-Fi. A battery's fuel
gauge is close to the whole device's power only while it runs on battery. On USB power most of the current bypasses
the battery.

Sensors are sorted into categories by name, using the `CATEGORIES` table in `benchmark.uc`. A sensor with an
unknown name shows up under *Other*. Pull requests that add names are welcome.

### Tested devices

- ZTE F50 / MU300 (Unisoc UMS9620, 4×A55 + 4×A76, OpenWrt 25.12, kernel 5.4). Tested: Energy Model power, battery,
  24 thermal zones, stress test, overheat guard and iperf3.
- The x86 paths (hwmon, RAPL, fans) are implemented but have not been tested on hardware yet. Reports are welcome.

## Dependencies

`luci-base`, `rpcd`, `rpcd-mod-ucode`, `ucode-mod-fs`, `ucode-mod-uci`, `stress-ng` and `iperf3`. The package pulls
them in. The backend is an rpcd ucode plugin, so it needs OpenWrt 23.05 or newer. It was developed on 25.12, which
uses `apk`.

## Build

From an OpenWrt buildroot or SDK whose `luci` feed is installed:

```sh
git clone https://github.com/<you>/luci-app-benchmark package/luci-app-benchmark
make menuconfig            # LuCI → Applications → luci-app-benchmark (and luci-i18n-benchmark-zh-cn)
make package/luci-app-benchmark/compile V=s
```

You can also put the directory in your own feed. `luci.mk` compiles `po/zh_Hans/benchmark.po` into the
`luci-i18n-benchmark-zh-cn` package.

## Manual install (no SDK)

You need Python 3 on the build machine. `tools/po2lmo.py` is a drop-in for LuCI's `po2lmo`.

```sh
# on the router
apk add stress-ng iperf3 rpcd-mod-ucode ucode-mod-fs ucode-mod-uci     # opkg install … on 23.05/24.10

# on your computer
B=$(mktemp -d)
mkdir -p $B/www $B/usr/lib/lua/luci/i18n
cp -r htdocs/* $B/www/
cp -r root/* $B/
python3 tools/po2lmo.py po/zh_Hans/benchmark.po $B/usr/lib/lua/luci/i18n/benchmark.zh-cn.lmo
find $B -type d -exec chmod 755 {} +; find $B -type f -exec chmod 644 {} +
chmod 755 $B/usr/libexec/benchmark-stress
tar czf benchmark.tgz --owner=0 --group=0 -C $B usr www     # archive usr and www only, never "."
scp benchmark.tgz root@192.168.1.1:/tmp/

# on the router
tar xzf /tmp/benchmark.tgz -C /
rm -f /tmp/luci-indexcache* /tmp/luci-modulecache/*
/etc/init.d/rpcd restart
```

Archive only `usr` and `www`. An archive with a `./` entry would overwrite the permissions of `/` on the router, and
ubus stops working when `/` is not world-readable.

## Usage

### Stress test

1. Pick the number of workers (default: all cores) and a CPU method. `matrixprod`, `double` and `float64` run hottest.
   `all` cycles through every method.
2. If you want, add memory stress. This is one `vm` worker that writes and verifies 25/50/75 % of the available
   memory.
3. Set the duration (0 = until stopped) and the temperature limit, then press **Start stress test**.
4. Watch the temperatures, frequency caps (*capped*) and throttling while it runs. A stable device keeps all cores
   online, does not reboot, and ends with stress-ng's `failed: 0`. The output appears under *stress-ng output*.

### LAN speed test

Press **Start iperf3 server**, then run a client on a computer or phone in the LAN:

```sh
iperf3 -c 192.168.1.1                 # client → router (upload)
iperf3 -c 192.168.1.1 -R              # router → client (download)
iperf3 -c 192.168.1.1 -P 4 -t 30      # 4 parallel streams, 30 s
iperf3 -c 192.168.1.1 -u -b 0         # UDP: loss and jitter
```

The page shows the server-side results. Stop the server when you are done.

## Backend API

ubus object `benchmark`, rpcd ucode plugin at `/usr/share/rpcd/ucode/benchmark.uc`:

| Method | Arguments | |
|---|---|---|
| `status` | – | all readings, plus stress and iperf3 state |
| `methods` | – | stress-ng CPU methods, CPU count and memory |
| `stress_start` | `workers`, `method`, `duration` (s), `templimit` (°C, 0 = off), `vm` (% memory, 0 = off) | starts `/usr/libexec/benchmark-stress` |
| `stress_stop` | – | |
| `iperf_start` / `iperf_stop` | – | `iperf3 -s -p 5201` |

```sh
ubus call benchmark status
ubus call benchmark stress_start '{"workers":4,"method":"matrixprod","duration":60,"templimit":90}'
```

## Translations

All strings in the page are English and go through `_()`. `po/templates/benchmark.pot` is the template and
`po/zh_Hans/benchmark.po` is Simplified Chinese. To add a language, copy the template to `po/<lang>/benchmark.po`.
LuCI's `String.format()` has no positional arguments, so keep the `%d` and `%s` placeholders in their original order.

## License

MIT. See [LICENSE](LICENSE).
