# luci-app-benchmark

[English](README_EN.md) | **中文**

LuCI 页面 **状态 → Benchmark**，用来测试 OpenWrt 设备在高负载下是否稳定。可用于电池供电的 4G/5G 随身热点、ARM 路由器和 x86 软路由。

- **压力测试**：使用 [stress-ng](https://github.com/ColinIanKing/stress-ng)。可设置 CPU 线程数、CPU 算法、可选的内存压力、运行时长和温度保护。
- **内网测速**：可开关的 [iperf3](https://github.com/esnet/iperf) 服务端。页面列出客户端命令，并实时显示服务端日志。
- **实时监控**：每 2 秒刷新一次。
  - 每个核心和每个集群的 CPU 占用与频率。
  - 内存。
  - 温度，按 CPU、主板、硬盘、GPU、射频、电池分组。
  - 风扇转速与 PWM 占空比。
  - 温控降频。
  - 功率。

所有数据都在当前设备上自动探测。设备上没有的数据，对应的板块不会显示。

## 默认安全

| | stress-ng | iperf3 服务端 |
|---|---|---|
| 安装后状态 | 关闭 | 关闭 |
| 重启后状态 | 关闭。没有 init 脚本，pid 和状态文件放在 `/var/run`（tmpfs） | 关闭，原因同左 |
| 停止方式 | 停止按钮、到达设定时长、温度保护、重启、卸载软件包 | 停止按钮、重启、卸载软件包 |
| 网络暴露 | 无 | TCP/UDP 5201。软件包不添加防火墙规则，在默认的 OpenWrt 防火墙下（`wan` 入站 `REJECT`）只有局域网能访问 |

温度保护每 2 秒检查一次所有 thermal zone 和 hwmon 传感器。任一传感器达到上限（默认 95 °C，填 0 关闭），测试立即结束，页面会显示是哪个传感器触发的。

只有拥有 `luci-app-benchmark` ACL 的已登录 LuCI 用户才能调用后端：`status` 和 `methods` 需要读权限，启动和停止需要写权限。

## 自动探测的内容

| 数据 | 来源 | 常见设备 |
|---|---|---|
| CPU 占用 | `/proc/stat` 差值 | 全部 |
| 频率、调速器、频率上限 | `/sys/devices/system/cpu/cpufreq/policy*` | 支持 cpufreq 的设备 |
| 核心型号 | `/proc/cpuinfo`（Arm 的 `CPU part` 对应 Cortex-A55/A76 等，或者 `model name`） | 全部 |
| 温度 | hwmon（`coretemp`、`k10temp`、`nvme`、`drivetemp`、`acpitz`、`nct67xx`、`it87` 等）和 thermal zone。同时出现在 hwmon 里的 zone 只显示一次 | 全部 |
| 风扇 | hwmon `fan*_input`（RPM）和对应的 `pwm*`。只有 PWM 的风扇显示占空比 | 软路由、迷你主机 |
| CPU 封装功率（实测） | RAPL `/sys/class/powercap/intel-rapl:*` 能量计数器 | x86（Intel；较新内核也支持 AMD） |
| 功率（实测） | hwmon `power*_input` / `power*_average` | 带 INA2xx 等功率芯片的板子 |
| CPU 功率（估算） | debugfs 中的 Energy Model（`/sys/kernel/debug/energy_model`）：每个核心在当前频率下的满载功率乘以占用率 | 带 EM 的 Arm SoC（手机、随身热点） |
| 电池 | `/sys/class/power_supply`：电压、电流、功率、电量、状态、温度、USB 或适配器供电 | 随身热点、便携路由 |
| 降频 | thermal `cooling_device*` 中 `cur_state` 不为 0 的项 | 全部 |

功率数据的做法参考了 [powertop](https://github.com/fenrus75/powertop)、[s-tui](https://github.com/amanusk/s-tui)、turbostat 等开源工具，它们都读取 RAPL 能量计数器。Arm 设备没有这类计量器，所以页面用内核 Energy Model 估算 CPU 功率，也就是 Energy Aware Scheduler 使用的那张功率表。这个估算不包含漏电、DRAM、基带和 Wi-Fi。电池电量计的数据只有在电池供电时才接近整机功率；插着 USB 时，大部分电流不经过电池。

传感器按名称归类，规则在 `benchmark.uc` 的 `CATEGORIES` 表中。名称无法识别的传感器显示在 *其他* 里，欢迎提 PR 补充。

### 已测试设备

- 中兴 F50 / MU300（紫光展锐 UMS9620，4×A55 + 4×A76，OpenWrt 25.12，内核 5.4）。已测试：Energy Model 功率、电池、24 个 thermal zone、压力测试、过热保护、iperf3。
- x86 相关功能（hwmon、RAPL、风扇）已实现，但还没有在实机上测试，欢迎反馈。

## 依赖

`luci-base`、`rpcd`、`rpcd-mod-ucode`、`ucode-mod-fs`、`ucode-mod-uci`、`stress-ng`、`iperf3`，安装软件包时会自动装上。后端是 rpcd ucode 插件，所以需要 OpenWrt 23.05 或更新版本。开发时使用的是 25.12（`apk`）。

## 编译

在已安装 `luci` feed 的 OpenWrt 源码或 SDK 中：

```sh
git clone https://github.com/<you>/luci-app-benchmark package/luci-app-benchmark
make menuconfig            # LuCI → Applications → luci-app-benchmark（以及 luci-i18n-benchmark-zh-cn）
make package/luci-app-benchmark/compile V=s
```

也可以把这个目录放进你自己的 feed。`luci.mk` 会把 `po/zh_Hans/benchmark.po` 编译成 `luci-i18n-benchmark-zh-cn` 软件包。

## 手动安装（不需要 SDK）

编译机需要 Python 3。`tools/po2lmo.py` 可以直接替代 LuCI 的 `po2lmo`。

```sh
# 在路由器上
apk add stress-ng iperf3 rpcd-mod-ucode ucode-mod-fs ucode-mod-uci     # 23.05/24.10 上用 opkg install …

# 在电脑上
B=$(mktemp -d)
mkdir -p $B/www $B/usr/lib/lua/luci/i18n
cp -r htdocs/* $B/www/
cp -r root/* $B/
python3 tools/po2lmo.py po/zh_Hans/benchmark.po $B/usr/lib/lua/luci/i18n/benchmark.zh-cn.lmo
find $B -type d -exec chmod 755 {} +; find $B -type f -exec chmod 644 {} +
chmod 755 $B/usr/libexec/benchmark-stress
tar czf benchmark.tgz --owner=0 --group=0 -C $B usr www     # 只打包 usr 和 www，不要打包 "."
scp benchmark.tgz root@192.168.1.1:/tmp/

# 在路由器上
tar xzf /tmp/benchmark.tgz -C /
rm -f /tmp/luci-indexcache* /tmp/luci-modulecache/*
/etc/init.d/rpcd restart
```

只打包 `usr` 和 `www`。如果压缩包里有 `./` 条目，解压时会覆盖路由器上 `/` 的权限；`/` 不可读时 ubus 会失效。

## 使用

### 压力测试

1. 选择线程数（默认使用全部核心）和 CPU 算法。`matrixprod`、`double`、`float64` 发热最高，`all` 会轮流运行所有算法。
2. 需要的话加上内存压力：一个 `vm` 线程反复写入并校验可用内存的 25/50/75%。
3. 设置时长（0 表示一直运行到手动停止）和温度上限，然后点 **开始压力测试**。
4. 运行时关注温度、频率是否被限制（*受限*）以及降频情况。稳定的设备不会掉核，也不会重启，结束时 stress-ng 输出 `failed: 0`。输出内容在 *stress-ng 输出* 里查看。

### 内网测速

点 **开启 iperf3 服务端**，然后在局域网内的电脑或手机上运行客户端：

```sh
iperf3 -c 192.168.1.1                 # 客户端 → 路由器（上传）
iperf3 -c 192.168.1.1 -R              # 路由器 → 客户端（下载）
iperf3 -c 192.168.1.1 -P 4 -t 30      # 4 条并发流，30 秒
iperf3 -c 192.168.1.1 -u -b 0         # UDP：丢包和抖动
```

页面会显示服务端的测试结果。测完记得关闭服务端。

## 后端接口

ubus 对象 `benchmark`，rpcd ucode 插件位于 `/usr/share/rpcd/ucode/benchmark.uc`：

| 方法 | 参数 | |
|---|---|---|
| `status` | – | 全部读数，以及压力测试和 iperf3 的状态 |
| `methods` | – | stress-ng 的 CPU 算法、CPU 数量、内存 |
| `stress_start` | `workers`、`method`、`duration`（秒）、`templimit`（°C，0 = 关闭）、`vm`（内存百分比，0 = 关闭） | 启动 `/usr/libexec/benchmark-stress` |
| `stress_stop` | – | |
| `iperf_start` / `iperf_stop` | – | `iperf3 -s -p 5201` |

```sh
ubus call benchmark status
ubus call benchmark stress_start '{"workers":4,"method":"matrixprod","duration":60,"templimit":90}'
```

## 翻译

页面上的所有文字都以英文写成，并通过 `_()` 翻译。`po/templates/benchmark.pot` 是翻译模板，`po/zh_Hans/benchmark.po` 是简体中文翻译。要添加新语言，把模板复制为 `po/<lang>/benchmark.po` 即可。LuCI 的 `String.format()` 不支持参数位置编号，所以 `%d` 和 `%s` 占位符要保持原来的顺序。

## 许可证

MIT，见 [LICENSE](LICENSE)。
