// luci-app-benchmark backend (ubus object "benchmark", rpcd-mod-ucode).
//
// A stress-ng run (CPU, optionally memory) and an iperf3 server, each only while switched on in the page, plus
// live readings. Nothing starts either tool at boot and their pid files live in /var/run, so a reboot ends both.
//
// Readings are discovered per device, so one page fits a battery-powered hotspot and a mains-powered soft router:
//   CPU load      /proc/stat deltas
//   frequencies   cpufreq policies
//   temperatures  hwmon sensors (coretemp, k10temp, nvme, drivetemp, acpitz, nct6775, ...) and thermal zones,
//                 de-duplicated where a zone is also exported through hwmon, sorted into categories
//   fans          hwmon fan*_input (RPM) with the matching pwm* duty
//   power         RAPL (powercap, measured package/psys energy, x86), hwmon power*_input, the battery fuel gauge,
//                 and on Arm an estimate from the kernel Energy Model (debugfs energy_model: each core's power at
//                 full load per frequency, the table the Energy Aware Scheduler uses), scaled by the core's load
//   memory        /proc/meminfo
//   throttling    thermal cooling devices with a non-zero state
'use strict';

import { readfile, writefile, readlink, lsdir, popen, access, unlink } from 'fs';
import { cursor } from 'uci';

const RUNNER = '/usr/libexec/benchmark-stress';
const STRESS = '/var/run/benchmark-stress';
const IPERF_PID = '/var/run/benchmark-iperf3.pid';
const IPERF_LOG = '/var/run/benchmark-iperf3.log';
const IPERF_PORT = 5201;
// rpcd-mod-ucode keeps no module state between calls: the previous counters (CPU, RAPL) live here
const PREV = '/var/run/benchmark-prev.json';

function rd(path) {
	let s = readfile(path);
	return (s == null) ? null : trim(s);
}

function rdint(path) {
	let s = rd(path);
	return (s != null && match(s, /^-?[0-9]+$/)) ? int(s) : null;
}

function basename(p) {
	let parts = split(p ?? '', '/');
	return parts[length(parts) - 1];
}

function num_sort(list, re) {
	return sort(list ?? [], (a, b) => {
		let x = match(a, re), y = match(b, re);
		return (x && y) ? int(x[1]) - int(y[1]) : (a < b ? -1 : (a > b ? 1 : 0));
	});
}

function now_s() {
	let c = clock();
	return c[0] + c[1] / 1e9;
}

// pid from a pid file, only while that process is still the one we started
function pidof(file, needle) {
	let pid = rdint(file);
	if (pid == null || pid <= 0)
		return null;
	let cmd = readfile(`/proc/${pid}/cmdline`);
	return (cmd != null && index(cmd, needle) >= 0) ? pid : null;
}

// last lines of one of our own fixed log files
function tail(path, n) {
	if (!access(path))
		return '';
	let p = popen(`tail -n ${n} ${path} 2>/dev/null`, 'r');
	if (!p)
		return '';
	let s = p.read('all');
	p.close();
	return s ?? '';
}

function cpulist(s) {
	let out = [];
	for (let part in split(trim(s ?? ''), /[ ,]+/)) {
		let m = match(part, /^([0-9]+)-([0-9]+)$/);
		if (m)
			for (let i = int(m[1]); i <= int(m[2]); i++)
				push(out, i);
		else if (match(part, /^[0-9]+$/))
			push(out, int(part));
	}
	return out;
}

function ncpu() {
	let l = cpulist(rd('/sys/devices/system/cpu/possible'));
	return length(l) || 1;
}

// ---- CPU identity -------------------------------------------------------------------------------------------

// /proc/cpuinfo "CPU part" -> core name (Arm Ltd. parts); other CPUs use "model name"
const ARM_PARTS = {
	'0xc07': 'Cortex-A7', '0xc09': 'Cortex-A9', '0xc0f': 'Cortex-A15', '0xd01': 'Cortex-A32', '0xd03': 'Cortex-A53',
	'0xd04': 'Cortex-A35', '0xd05': 'Cortex-A55', '0xd07': 'Cortex-A57', '0xd08': 'Cortex-A72', '0xd09': 'Cortex-A73',
	'0xd0a': 'Cortex-A75', '0xd0b': 'Cortex-A76', '0xd0c': 'Neoverse-N1', '0xd0d': 'Cortex-A77', '0xd0e': 'Cortex-A76AE',
	'0xd40': 'Neoverse-V1', '0xd41': 'Cortex-A78', '0xd44': 'Cortex-X1', '0xd46': 'Cortex-A510', '0xd47': 'Cortex-A710',
	'0xd48': 'Cortex-X2', '0xd49': 'Neoverse-N2', '0xd4b': 'Cortex-A78C', '0xd4d': 'Cortex-A715', '0xd4e': 'Cortex-X3',
	'0xd80': 'Cortex-A520', '0xd81': 'Cortex-A720', '0xd82': 'Cortex-X4'
};

function cpu_names() {
	let names = {}, cur = null, model = null;
	for (let line in split(readfile('/proc/cpuinfo') ?? '', '\n')) {
		let m = match(line, /^processor[ \t]*: *([0-9]+)/);
		if (m) {
			cur = int(m[1]);
			continue;
		}
		m = match(line, /^CPU part[ \t]*: *(0x[0-9a-fA-F]+)/);
		if (m && cur != null) {
			names[cur] = ARM_PARTS[lc(m[1])] ?? `CPU part ${m[1]}`;
			continue;
		}
		m = match(line, /^(model name|cpu model|Hardware)[ \t]*: *(.+)$/);
		if (m && model == null)
			model = trim(m[2]);
	}
	for (let c = 0; c < ncpu(); c++)
		if (names[c] == null)
			names[c] = model;
	return names;
}

function device_model() {
	let m = rd('/tmp/sysinfo/model');
	if (!m) {
		m = rd('/proc/device-tree/model');
		if (m)
			m = replace(m, /\x00/g, '');
	}
	if (!m) {
		let v = rd('/sys/class/dmi/id/sys_vendor'), p = rd('/sys/class/dmi/id/product_name'), b = rd('/sys/class/dmi/id/board_name');
		m = join(' ', filter([ v, p ?? b ], x => x && x != 'To be filled by O.E.M.' && x != 'Default string'));
	}
	return m || null;
}

// ---- Energy Model (Arm, debugfs) ----------------------------------------------------------------------------

function energy_model() {
	let model = {};
	const base = '/sys/kernel/debug/energy_model';
	for (let pd in (lsdir(base) ?? [])) {
		let table = [];
		for (let cs in (lsdir(`${base}/${pd}`) ?? [])) {
			let m = match(cs, /^cs:([0-9]+)$/);
			let p = m ? rdint(`${base}/${pd}/${cs}/power`) : null;
			if (p != null)
				push(table, [ int(m[1]), p ]);
		}
		table = sort(table, (a, b) => a[0] - b[0]);
		for (let c in cpulist(rd(`${base}/${pd}/cpus`)))
			model[c] = table;
	}
	return model;
}

function em_power(table, khz) {
	if (!table || !length(table) || khz == null)
		return null;
	for (let e in table)
		if (e[0] >= khz)
			return e[1];
	return table[length(table) - 1][1];
}

// ---- CPU load and frequency ---------------------------------------------------------------------------------

function cpu_usage(prev, next) {
	let res = {}, cur = {};
	prev = prev ?? {};
	for (let line in split(readfile('/proc/stat') ?? '', '\n')) {
		let m = match(line, /^cpu([0-9]+) +(.*)$/);
		if (!m)
			continue;
		// map() passes (value, index): int(value, index) would read the index as a base
		let v = map(split(trim(m[2]), / +/), x => int(x));
		let total = 0;
		for (let i = 0; i < 8 && i < length(v); i++)
			total += v[i];
		let idle = v[3] + (v[4] ?? 0);
		let c = m[1], p = prev[c];
		res[int(c)] = (p && total > p[0]) ? 100.0 * (1.0 - (idle - p[1]) * 1.0 / (total - p[0])) : null;
		cur[c] = [ total, idle ];
	}
	next.cpu = cur;
	return res;
}

function cpus_info(prev, next) {
	let usage = cpu_usage(prev.cpu, next), model = energy_model(), names = cpu_names();
	let policy_of = {}, policies = [];
	const base = '/sys/devices/system/cpu/cpufreq';
	for (let pol in num_sort(lsdir(base), /^policy([0-9]+)$/)) {
		if (!match(pol, /^policy[0-9]+$/))
			continue;
		let d = `${base}/${pol}`;
		let cpus = cpulist(rd(`${d}/related_cpus`));
		let p = {
			name: pol, cpus, core: names[cpus[0]],
			cur: rdint(`${d}/scaling_cur_freq`),
			max: rdint(`${d}/scaling_max_freq`),
			hwmax: rdint(`${d}/cpuinfo_max_freq`),
			governor: rd(`${d}/scaling_governor`)
		};
		push(policies, p);
		for (let c in cpus)
			policy_of[c] = p;
	}
	let cpus = [], total = 0.0, known = false, full_load = 0;
	for (let c = 0; c < ncpu(); c++) {
		let p = policy_of[c];
		let on = (c == 0) || rd(`/sys/devices/system/cpu/cpu${c}/online`) != '0';
		let khz = on ? (p?.cur ?? rdint(`/sys/devices/system/cpu/cpu${c}/cpufreq/scaling_cur_freq`)) : null;
		let full = em_power(model[c], khz);
		let u = on ? usage[c] : null;
		let mw = (full != null && u != null) ? full * u / 100.0 : null;
		if (mw != null) {
			total += mw;
			known = true;
		}
		let t = model[c];
		if (t && length(t))
			full_load += t[length(t) - 1][1];
		push(cpus, { cpu: c, online: on, usage: u, khz, policy: p?.name, core: names[c], mw });
	}
	return { cpus, policies, em_mw: known ? total : null, em_mw_max: full_load || null };
}

// ---- sensors ------------------------------------------------------------------------------------------------

// sensor / zone name -> category shown in the page
const CATEGORIES = [
	[ 'cpu', /^(coretemp|k10temp|k8temp|zenpower|x86_pkg_temp|cpu|soc|apcpu|lit[0-9]|big[0-9]|mid[0-9]|cluster|core|tsens|sun[0-9]i|rockchip|armada|ipq|bcm2835|mtk|scpi)/ ],
	[ 'disk', /^(nvme|drivetemp|sata|ahci|scsi|mmc|emmc|ufs|hdd|ssd)/ ],
	[ 'gpu', /^(amdgpu|radeon|nouveau|i915|gpu|mali)/ ],
	[ 'network', /^(mt7|ath|iwlwifi|phy|r8169|r8125|igc|igb|ixgbe|i40e|ice|mlx|sfp|aqc|atlantic|rtl|marvell|qca|nr[0-9]?$|lte|pa$|modem|wifi|wlan|rf)/ ],
	[ 'power', /^(chg|bat|battery|charger|ac[0-9]*$|usb|ucsi|bq|axp|pmic|vrm|psu)/ ],
	[ 'board', /^(acpitz|pch_|nct|it8[0-9]|f71|w83|asus|dell|hp$|thinkpad|sch5|lm[0-9]|tmp[0-9]|board|ddr|dimm|spd|jc42|mem|ambient|sys|chipset)/ ]
];

function category(name) {
	name = lc(name ?? '');
	for (let c in CATEGORIES)
		if (match(name, c[1]))
			return c[0];
	return 'other';
}

// thermal zone "cpu-thermal" is hwmon "cpu_thermal"; Unisoc zones end in "-thmzone"
function norm(s) {
	return replace(replace(lc(s ?? ''), /[-_ ]?(thmzone|thermal)$/, ''), /-/g, '_');
}

function hwmon_info() {
	let chips = [];
	const base = '/sys/class/hwmon';
	for (let h in num_sort(lsdir(base), /^hwmon([0-9]+)$/)) {
		let d = `${base}/${h}`, name = rd(`${d}/name`) ?? h;
		let dev = rd(`${d}/device/model`);
		if (!dev) {
			let l = readlink(`${d}/device`);
			dev = l ? basename(l) : null;
		}
		let temps = [], fans = [], powers = [];
		for (let f in sort(lsdir(d) ?? [])) {
			let m = match(f, /^(temp|fan|power)([0-9]+)_(input|average)$/);
			if (!m || (m[1] != 'power' && m[3] != 'input'))
				continue;
			let kind = m[1], i = m[2];
			if (kind == 'power' && m[3] == 'average' && access(`${d}/power${i}_input`))
				continue;
			let v = rdint(`${d}/${f}`);
			if (v == null)
				continue;
			let label = rd(`${d}/${kind}${i}_label`);
			if (kind == 'temp') {
				if (v <= -40000 || v >= 200000)
					continue;
				push(temps, { label, temp: v / 1000.0 });
			}
			else if (kind == 'fan') {
				let pwm = rdint(`${d}/pwm${i}`);
				push(fans, { chip: name, label: label ?? `fan${i}`, rpm: v, pwm: pwm != null ? pwm * 100.0 / 255 : null });
			}
			else
				push(powers, { chip: name, label: label ?? `power${i}`, mw: v / 1000.0 });
		}
		// fans without a tachometer still show their pwm duty
		if (!length(fans) && category(name) != 'gpu')
			for (let f in sort(lsdir(d) ?? [])) {
				let m = match(f, /^pwm([0-9]+)$/);
				let v = m ? rdint(`${d}/${f}`) : null;
				if (v != null)
					push(fans, { chip: name, label: `pwm${m[1]}`, rpm: null, pwm: v * 100.0 / 255 });
			}
		if (length(temps) || length(fans) || length(powers))
			push(chips, { name, dev, temps, fans, powers });
	}
	return chips;
}

function thermal_info(chips) {
	let zones = [], cooling = [];
	let hw = {};
	for (let c in chips)
		hw[norm(c.name)] = true;
	// x86_pkg_temp repeats coretemp's "Package id 0"
	if (hw['coretemp'])
		hw['x86_pkg_temp'] = true;
	const base = '/sys/class/thermal';
	for (let n in num_sort(lsdir(base), /([0-9]+)$/)) {
		let m = match(n, /^thermal_zone([0-9]+)$/);
		if (m) {
			let type = rd(`${base}/${n}/type`) ?? n;
			let t = rdint(`${base}/${n}/temp`);
			if (t == null || t <= -40000 || t >= 200000 || hw[norm(type)])
				continue;
			push(zones, { id: int(m[1]), type, temp: t / 1000.0 });
			continue;
		}
		if (match(n, /^cooling_device[0-9]+$/)) {
			let type = rd(`${base}/${n}/type`) ?? n;
			let cur = rdint(`${base}/${n}/cur_state`), max = rdint(`${base}/${n}/max_state`);
			if (cur != null && max)
				push(cooling, { type, cur, max });
		}
	}
	return { zones, cooling };
}

function sensors(chips, zones) {
	let list = [];
	for (let c in chips)
		for (let t in c.temps)
			push(list, { cat: category(c.name), chip: c.name, dev: c.dev, label: t.label, temp: t.temp });
	for (let z in zones)
		push(list, { cat: category(norm(z.type)), chip: replace(z.type, /-thmzone$/, ''), label: null, temp: z.temp });
	return list;
}

// ---- power --------------------------------------------------------------------------------------------------

function rapl_info(prev, next) {
	let res = [], cur = {}, t = now_s();
	prev = prev ?? {};
	const base = '/sys/class/powercap';
	for (let z in sort(lsdir(base) ?? [])) {
		// intel-rapl:0 (package), intel-rapl:0:0 (core), intel-rapl:1 (psys); the -mmio copy repeats the package
		if (!match(z, /^intel-rapl(:[0-9]+)+$/))
			continue;
		let e = rdint(`${base}/${z}/energy_uj`);
		if (e == null)
			continue;
		let range = rdint(`${base}/${z}/max_energy_range_uj`);
		let p = prev[z], w = null;
		if (p && t > p[1] + 0.05) {
			let de = e - p[0];
			if (de < 0 && range)
				de += range;
			if (de >= 0)
				w = de / (t - p[1]) / 1e6;
		}
		cur[z] = [ e, t ];
		push(res, { zone: z, name: rd(`${base}/${z}/name`) ?? z, sub: length(split(z, ':')) > 2, w });
	}
	next.rapl = cur;
	return res;
}

// first power supply of type Battery, and whether a USB / mains supply is online
function battery_info() {
	const base = '/sys/class/power_supply';
	let b = null, usb = null, ac = null;
	for (let n in sort(lsdir(base) ?? [])) {
		let t = rd(`${base}/${n}/type`), on = rdint(`${base}/${n}/online`);
		if (t == 'Battery' && b == null && rdint(`${base}/${n}/present`) !== 0 && rdint(`${base}/${n}/voltage_now`) != null)
			b = `${base}/${n}`;
		else if (match(t ?? '', /^USB/) && on != null)
			usb = (usb || 0) | on;
		else if (t == 'Mains' && on != null)
			ac = (ac || 0) | on;
	}
	if (b == null)
		return null;
	let uv = rdint(`${b}/voltage_now`), ua = rdint(`${b}/current_now`), pw = rdint(`${b}/power_now`);
	return {
		status: rd(`${b}/status`),
		capacity: rdint(`${b}/capacity`),
		uv, ua,
		ua_avg: rdint(`${b}/current_avg`),
		mw: (pw != null) ? pw / 1000.0 : ((uv != null && ua != null) ? ((uv * ua < 0) ? -(uv * ua) : uv * ua) / 1e9 : null),
		temp: rdint(`${b}/temp`),
		usb, ac
	};
}

function memory_info() {
	let m = {};
	for (let line in split(readfile('/proc/meminfo') ?? '', '\n')) {
		let x = match(line, /^([A-Za-z]+): +([0-9]+) kB/);
		if (x)
			m[x[1]] = int(x[2]);
	}
	return {
		total: m.MemTotal, available: m.MemAvailable ?? m.MemFree,
		swap_total: m.SwapTotal, swap_free: m.SwapFree
	};
}

// ---- tools --------------------------------------------------------------------------------------------------

function cpu_methods() {
	let p = popen('stress-ng --cpu-method which 2>&1', 'r');
	let s = p ? p.read('all') : '';
	if (p)
		p.close();
	let m = match(s ?? '', /choices are: *([^\n]*)/);
	return m ? split(trim(m[1]), / +/) : [ 'all' ];
}

function stress_info() {
	let pid = pidof(`${STRESS}.pid`, RUNNER);
	let st = split(rd(`${STRESS}.state`) ?? '', ' ');
	let last = split(rd(`${STRESS}.last`) ?? '', ' ');
	let res = { running: pid != null, pid, now: time(), log: tail(`${STRESS}.log`, 30) };
	if (pid != null && length(st) >= 6)
		res.run = { workers: int(st[0]), method: st[1], duration: int(st[2]), templimit: int(st[3]), vm: int(st[4]),
			started: int(st[5]) };
	// "<reason> [<temp> <sensor>] <end time>"
	if (length(last) >= 2)
		res.last = { reason: last[0], temp: (last[0] == 'overheat') ? int(last[1]) : null,
			sensor: (last[0] == 'overheat' && length(last) >= 4) ? replace(last[2], /-thmzone$/, '') : null, ended: int(last[length(last) - 1]) };
	return res;
}

function lan_ip() {
	let ip = cursor().get('network', 'lan', 'ipaddr');
	if (type(ip) == 'array')
		ip = ip[0];
	return ip ? split(ip, '/')[0] : null;
}

function iperf_info() {
	let pid = pidof(IPERF_PID, 'iperf3');
	return { running: pid != null, pid, port: IPERF_PORT, ip: lan_ip(), log: tail(IPERF_LOG, 40) };
}

function wait_gone(pid, tenths) {
	for (let i = 0; i < tenths && access(`/proc/${pid}`); i++)
		system('sleep 0.1');
	return !access(`/proc/${pid}`);
}

return {
	benchmark: {
		status: {
			call: function() {
				let prev = json(readfile(PREV) ?? '{}') ?? {}, next = {};
				let c = cpus_info(prev, next);
				let chips = hwmon_info();
				let th = thermal_info(chips);
				let fans = [], hwpower = [];
				for (let ch in chips) {
					for (let f in ch.fans)
						push(fans, f);
					for (let p in ch.powers)
						push(hwpower, p);
				}
				let rapl = rapl_info(prev.rapl, next);
				writefile(PREV, sprintf('%J', next));
				let load = split(rd('/proc/loadavg') ?? '', ' ');
				return {
					model: device_model(),
					ncpu: ncpu(),
					uptime: int(split(rd('/proc/uptime') ?? '0', ' ')[0]),
					load: [ +load[0], +load[1], +load[2] ],
					cpus: c.cpus, policies: c.policies,
					memory: memory_info(),
					sensors: sensors(chips, th.zones),
					cooling: th.cooling,
					fans,
					power: { em_mw: c.em_mw, em_mw_max: c.em_mw_max, rapl, hwmon: hwpower, battery: battery_info() },
					stress: stress_info(),
					iperf: iperf_info()
				};
			}
		},

		methods: {
			call: function() {
				return { methods: cpu_methods(), ncpu: ncpu(), memory: memory_info() };
			}
		},

		stress_start: {
			args: { workers: 0, method: 'all', duration: 0, templimit: 95, vm: 0 },
			call: function(req) {
				if (pidof(`${STRESS}.pid`, RUNNER) != null)
					return { error: 'running' };
				let n = ncpu();
				let w = int(req.args.workers ?? 0), d = int(req.args.duration ?? 0), l = int(req.args.templimit ?? 95);
				let v = int(req.args.vm ?? 0), m = '' + (req.args.method ?? 'all');
				if (!(w >= 1 && w <= 4 * n))
					w = n;
				if (!(d >= 0 && d <= 7 * 86400))
					d = 0;
				if (!(l == 0 || (l >= 40 && l <= 110)))
					l = 95;
				if (!(v >= 0 && v <= 90))
					v = 0;
				if (index(cpu_methods(), m) < 0)
					m = 'all';
				let rc = system([ 'start-stop-daemon', '-S', '-b', '-m', '-p', `${STRESS}.pid`, '-x', '/bin/sh', '--',
					RUNNER, '' + w, m, '' + d, '' + l, '' + v ]);
				return { result: rc };
			}
		},

		stress_stop: {
			call: function() {
				let pid = pidof(`${STRESS}.pid`, RUNNER);
				if (pid != null) {
					system([ 'kill', '' + pid ]);
					wait_gone(pid, 50);
					// the runner writes its result just before it exits
					for (let i = 0; i < 10 && !access(`${STRESS}.last`); i++)
						system('sleep 0.1');
				}
				// workers left behind if the runner itself was killed hard
				system('killall -q stress-ng 2>/dev/null');
				unlink(`${STRESS}.pid`);
				return { result: 0 };
			}
		},

		iperf_start: {
			call: function() {
				if (pidof(IPERF_PID, 'iperf3') != null)
					return { error: 'running' };
				writefile(IPERF_LOG, '');
				let rc = system([ 'start-stop-daemon', '-S', '-b', '-m', '-p', IPERF_PID, '-x', '/usr/bin/iperf3', '--',
					'-s', '-p', '' + IPERF_PORT, '--forceflush', '--logfile', IPERF_LOG ]);
				return { result: rc };
			}
		},

		iperf_stop: {
			call: function() {
				let pid = pidof(IPERF_PID, 'iperf3');
				if (pid != null) {
					system([ 'kill', '' + pid ]);
					wait_gone(pid, 30);
				}
				unlink(IPERF_PID);
				return { result: 0 };
			}
		}
	}
};
