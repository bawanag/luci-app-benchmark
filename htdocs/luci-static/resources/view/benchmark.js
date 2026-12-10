'use strict';
'require view';
'require rpc';
'require poll';
'require ui';
'require dom';

// luci-app-benchmark: stress-ng (CPU, optionally memory) and an iperf3 server, each switched on and off here,
// plus live readings discovered per device (backend: /usr/share/rpcd/ucode/benchmark.uc). Sections without
// data on this device (battery, fans, RAPL, Energy Model) are left out. Neither tool survives a reboot.

const callStatus = rpc.declare({ object: 'benchmark', method: 'status' });
const callMethods = rpc.declare({ object: 'benchmark', method: 'methods' });
const callStressStart = rpc.declare({ object: 'benchmark', method: 'stress_start',
	params: [ 'workers', 'method', 'duration', 'templimit', 'vm' ] });
const callStressStop = rpc.declare({ object: 'benchmark', method: 'stress_stop' });
const callIperfStart = rpc.declare({ object: 'benchmark', method: 'iperf_start' });
const callIperfStop = rpc.declare({ object: 'benchmark', method: 'iperf_stop' });

const CATEGORY_ORDER = [ 'cpu', 'board', 'disk', 'gpu', 'network', 'power', 'other' ];

function categoryName(c) {
	switch (c) {
	case 'cpu': return _('CPU / SoC');
	case 'board': return _('Board / chipset');
	case 'disk': return _('Storage');
	case 'gpu': return _('GPU');
	case 'network': return _('Network / radio');
	case 'power': return _('Battery / charger');
	default: return _('Other');
	}
}

function batteryStatus(st) {
	switch (st) {
	case 'Charging': return _('Charging');
	case 'Discharging': return _('Discharging');
	case 'Not charging': return _('Not charging');
	case 'Full': return _('Full');
	case null: case undefined: return '—';
	default: return st;
	}
}

function fmtDur(s) {
	s = Math.max(0, Math.floor(s));
	const h = Math.floor(s / 3600), m = Math.floor(s % 3600 / 60), sec = s % 60;
	const mm = String(m).padStart(2, '0'), ss = String(sec).padStart(2, '0');
	return h ? `${h}:${mm}:${ss}` : `${mm}:${ss}`;
}

function mhz(khz) {
	return khz == null ? '—' : `${Math.round(khz / 1000)} MHz`;
}

function watts(mw) {
	return mw == null ? '—' : `${(mw / 1000).toFixed(2)} W`;
}

function mib(kb) {
	return kb == null ? '—' : (kb >= 1048576 ? `${(kb / 1048576).toFixed(1)} GiB` : `${Math.round(kb / 1024)} MiB`);
}

function bar(pct, text) {
	const p = pct == null ? 0 : Math.max(0, Math.min(100, pct));
	return E('div', { 'class': 'cbi-progressbar', 'title': text ?? '' }, E('div', { 'style': `width:${p.toFixed(1)}%` }));
}

function tempStyle(t) {
	if (t >= 85) return 'color:#c00;font-weight:bold';
	if (t >= 70) return 'color:#d60;font-weight:bold';
	return '';
}

function tile(label, value, sub) {
	return E('div', { 'style': 'flex:1 1 10em;padding:.6em .8em;border:1px solid rgba(128,128,128,.3);border-radius:4px' }, [
		E('div', { 'style': 'opacity:.7;font-size:90%' }, label),
		E('div', { 'style': 'font-size:160%;font-weight:bold;margin:.15em 0' }, value),
		E('div', { 'style': 'opacity:.7;font-size:85%' }, sub ?? ' ')
	]);
}

function table(head, rows) {
	return E('table', { 'class': 'table' }, [
		E('tr', { 'class': 'tr table-titles' }, head.map(h => E('th', { 'class': 'th' }, h))),
		...rows.map(r => E('tr', { 'class': 'tr' }, r.map(c => E('td', { 'class': 'td' }, c))))
	]);
}

// a collapsible block (closed by default) whose open state survives the 2 s refresh: only the summary text
// and the body's content are replaced
function details(body) {
	const title = E('span', { 'style': 'font-weight:bold' });
	const info = E('span', { 'style': 'opacity:.75;margin-left:.8em' });
	const el = E('details', { 'style': 'margin:.6em 0;padding:.3em .8em;border:1px solid rgba(128,128,128,.3);border-radius:4px' }, [
		E('summary', { 'style': 'cursor:pointer;padding:.35em 0;user-select:none' }, [ title, info ]),
		E('div', { 'style': 'margin:.4em 0' }, body)
	]);
	el.setInfo = (t, i) => {
		title.textContent = t;
		info.textContent = i ?? '';
	};
	return el;
}

function clusterName(pl) {
	const span = pl.cpus.length > 1 ? `CPU${pl.cpus[0]}–${pl.cpus[pl.cpus.length - 1]}` : `CPU${pl.cpus[0]}`;
	return pl.core ? `${pl.core} (${span})` : span;
}

function sensorName(s) {
	let n = s.label ? `${s.chip} ${s.label}` : s.chip;
	if (s.dev && s.cat == 'disk')
		n += ` (${s.dev})`;
	return n;
}

function hottest(list) {
	return list.reduce((a, z) => (!a || z.temp > a.temp) ? z : a, null);
}

return view.extend({
	load: function() {
		return Promise.all([
			L.resolveDefault(callMethods(), { methods: [ 'all' ], ncpu: 1 }),
			L.resolveDefault(callStatus(), null)
		]);
	},

	render: function(data) {
		const meta = data[0], ncpu = meta.ncpu || 1;

		this.workers = E('select', { 'class': 'cbi-input-select' },
			Array.from({ length: ncpu }, (_x, i) => E('option', { value: i + 1, selected: i + 1 == ncpu ? '' : null },
				i + 1 == ncpu ? _('%d (all cores)').format(i + 1) : `${i + 1}`)));
		this.method = E('select', { 'class': 'cbi-input-select' },
			meta.methods.map(m => E('option', { value: m, selected: m == 'all' ? '' : null }, m)));
		this.vm = E('select', { 'class': 'cbi-input-select' }, [ 0, 25, 50, 75 ].map(v =>
			E('option', { value: v, selected: v == 0 ? '' : null },
				v ? _('%d%% of available memory').format(v) : _('Off'))));
		this.duration = E('input', { 'class': 'cbi-input-text', type: 'number', min: 0, value: 10, style: 'width:6em' });
		this.templimit = E('input', { 'class': 'cbi-input-text', type: 'number', min: 0, max: 110, value: 95, style: 'width:6em' });
		this.stressBtn = E('button', { 'class': 'btn cbi-button' }, '…');
		this.stressBtn.addEventListener('click', ui.createHandlerFn(this, 'toggleStress'));
		this.stressState = E('div');
		this.stressLog = E('pre', { 'style': 'max-height:16em;overflow:auto;font-size:85%;margin:0' });

		this.iperfBtn = E('button', { 'class': 'btn cbi-button' }, '…');
		this.iperfBtn.addEventListener('click', ui.createHandlerFn(this, 'toggleIperf'));
		this.iperfState = E('div');
		this.iperfLog = E('pre', { 'style': 'max-height:20em;overflow:auto;font-size:85%;margin:0' });

		this.info = E('div', { 'class': 'cbi-map-descr' });
		this.tiles = E('div', { 'style': 'display:flex;flex-wrap:wrap;gap:.6em;margin-bottom:.4em' });
		this.coreBox = E('div');
		this.sensorBox = E('div');
		this.fanBox = E('div');
		this.powerBox = E('div');
		this.cpuDetails = details(this.coreBox);
		this.tempDetails = details([ this.sensorBox, this.fanBox ]);
		this.powerDetails = details(this.powerBox);

		const field = (label, input, hint) => E('div', { 'class': 'cbi-value' }, [
			E('label', { 'class': 'cbi-value-title' }, label),
			E('div', { 'class': 'cbi-value-field' }, [ input, hint ? E('div', { 'class': 'cbi-value-description' }, hint) : '' ])
		]);

		const node = E('div', {}, [
			E('h2', {}, _('Benchmark')),
			E('div', { 'class': 'cbi-map-descr' },
				_('Stability test with stress-ng (CPU, optionally memory) and a LAN speed test with an iperf3 server. Both run only after you switch them on here, and stop when you switch them off or the device reboots; neither starts at boot.')),
			this.info,

			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, _('Live monitor')),
				this.tiles,
				this.cpuDetails,
				this.tempDetails,
				this.powerDetails
			]),

			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, _('Stress test (stress-ng)')),
				field(_('CPU workers'), this.workers),
				field(_('CPU method'), this.method,
					_('"all" cycles through every method; matrixprod, double and float64 load the CPU hardest and run hottest.')),
				field(_('Memory stress'), this.vm, _('One extra worker that keeps writing and checking this much memory.')),
				field(_('Duration (minutes)'), this.duration, _('0 runs until you stop it.')),
				field(_('Temperature limit (°C)'), this.templimit,
					_('Stops the test as soon as any temperature sensor reaches this value; 0 turns the guard off.')),
				E('div', { 'class': 'cbi-value' }, [
					E('label', { 'class': 'cbi-value-title' }, _('Status')),
					E('div', { 'class': 'cbi-value-field' }, [ this.stressState, E('div', { 'style': 'margin-top:.5em' }, this.stressBtn) ])
				]),
				E('details', {}, [ E('summary', {}, _('stress-ng output')), this.stressLog ])
			]),

			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, _('LAN speed test (iperf3 server)')),
				E('div', { 'class': 'cbi-value' }, [
					E('label', { 'class': 'cbi-value-title' }, _('Status')),
					E('div', { 'class': 'cbi-value-field' }, [ this.iperfState, E('div', { 'style': 'margin-top:.5em' }, this.iperfBtn) ])
				]),
				E('details', { 'open': '' }, [ E('summary', {}, _('Test results')), this.iperfLog ])
			])
		]);

		if (data[1])
			this.update(data[1]);
		poll.add(() => L.resolveDefault(callStatus(), null).then(s => s && this.update(s)), 2);
		return node;
	},

	update: function(s) {
		this.status = s;
		this.updateMonitor(s);
		this.updateStress(s.stress);
		this.updateIperf(s.iperf);
	},

	updateMonitor: function(s) {
		const cpus = s.cpus || [], online = cpus.filter(c => c.online);
		const usages = online.map(c => c.usage).filter(u => u != null);
		const avg = usages.length ? usages.reduce((a, b) => a + b, 0) / usages.length : null;
		const sensors = s.sensors || [];
		const hot = hottest(sensors), cpuHot = hottest(sensors.filter(z => z.cat == 'cpu'));
		const pw = s.power || {}, bat = pw.battery;
		const rapl = (pw.rapl || []).find(r => !r.sub && /^package/.test(r.name)) || (pw.rapl || []).find(r => !r.sub);
		const mem = s.memory || {};
		const memUsed = (mem.total && mem.available != null) ? (mem.total - mem.available) * 100 / mem.total : null;
		const throttled = (s.cooling || []).filter(c => c.cur > 0);
		const fans = s.fans || [];

		// what this device offers
		const kind = [];
		kind.push(bat ? _('Battery powered (portable / hotspot)') : _('Mains powered'));
		if (fans.length)
			kind.push(_('%d fan(s)').format(fans.length));
		if (rapl)
			kind.push(_('RAPL power meter'));
		else if (pw.em_mw_max)
			kind.push(_('Energy Model power estimate'));
		dom.content(this.info, [
			s.model ? E('strong', {}, s.model) : '', s.model ? ' · ' : '',
			_('%d CPUs').format(s.ncpu), ' · ', kind.join(' · '), ' · ',
			_('Load %s').format((s.load || []).map(x => x.toFixed(2)).join(' ')), ' · ',
			_('Up %s').format(fmtDur(s.uptime || 0))
		]);

		// ---- tiles
		const tiles = [
			tile(_('CPU load'), avg == null ? '—' : `${avg.toFixed(0)}%`, _('%d/%d cores online').format(online.length, cpus.length)),
			tile(_('Memory'), memUsed == null ? '—' : `${memUsed.toFixed(0)}%`,
				`${mib(mem.total - mem.available)} / ${mib(mem.total)}`),
			tile(_('CPU temperature'), cpuHot ? `${cpuHot.temp.toFixed(1)} °C` : '—',
				hot ? _('Hottest: %s %.1f °C').format(sensorName(hot), hot.temp) : null)
		];
		if (rapl)
			tiles.push(tile(_('CPU package power'), rapl.w == null ? '—' : `${rapl.w.toFixed(2)} W`, _('Measured (RAPL)')));
		else if (pw.em_mw_max)
			tiles.push(tile(_('CPU power (estimated)'), watts(pw.em_mw), _('All cores at full load: about %s').format(watts(pw.em_mw_max))));
		if (bat)
			tiles.push(tile(_('Battery power'), watts(bat.mw),
				`${bat.capacity ?? '—'}% · ${batteryStatus(bat.status)}${(bat.usb || bat.ac) ? ' · ' + _('external power') : ''}`));
		if (fans.length) {
			const f = fans.find(x => x.rpm != null) || fans[0];
			tiles.push(tile(_('Fan'), f.rpm != null ? `${f.rpm} RPM` : `${f.pwm.toFixed(0)}%`,
				fans.length > 1 ? _('%d fans').format(fans.length) : `${f.chip} ${f.label}`));
		}
		tiles.push(tile(_('Thermal throttling'), throttled.length ? _('%d active').format(throttled.length) : _('None'),
			throttled.length ? throttled.map(c => `${c.type.replace(/^thermal-/, '')} ${c.cur}/${c.max}`).join(', ') : _('Not triggered')));
		dom.content(this.tiles, tiles);

		// ---- CPU details: per core and per cluster
		const hasEm = cpus.some(c => c.mw != null);
		const freqs = online.map(c => c.khz).filter(k => k != null);
		const fmin = freqs.length ? Math.min(...freqs) : null, fmax = freqs.length ? Math.max(...freqs) : null;
		this.cpuDetails.setInfo(_('CPU details'), [
			_('%d/%d cores online').format(online.length, cpus.length),
			avg == null ? null : _('average load %d%%').format(Math.round(avg)),
			fmin == null ? null : (fmin == fmax ? mhz(fmin) : `${Math.round(fmin / 1000)}–${mhz(fmax)}`)
		].filter(Boolean).join(' · '));
		dom.content(this.coreBox, [
			table([ _('Core'), _('Type'), _('Load'), _('Frequency') ].concat(hasEm ? [ _('Estimated power') ] : []),
				cpus.map(c => [
					`CPU${c.cpu}`,
					c.core ?? '—',
					c.online ? E('div', { 'style': 'min-width:10em' }, bar(c.usage, c.usage == null ? '—' : `${c.usage.toFixed(0)}%`)) : _('offline'),
					c.online ? mhz(c.khz) : '—'
				].concat(hasEm ? [ c.mw == null ? '—' : `${Math.round(c.mw)} mW` ] : []))),
			(s.policies || []).length ? table([ _('Cluster'), _('Frequency'), _('Limit / hardware maximum'), _('Governor') ],
				s.policies.map(pl => [
					clusterName(pl),
					mhz(pl.cur),
					`${mhz(pl.max)} / ${mhz(pl.hwmax)}` + (pl.max != null && pl.hwmax != null && pl.max < pl.hwmax ? ' ' + _('(capped)') : ''),
					pl.governor ?? '—'
				])) : ''
		]);

		// ---- temperature details, grouped by category (and fans)
		const groups = CATEGORY_ORDER.map(cat => [ cat, sensors.filter(z => z.cat == cat) ]).filter(g => g[1].length);
		this.tempDetails.setInfo(_('Temperature details'), [
			groups.length ? _('%d sensors').format(sensors.length) : _('No temperature sensors found.'),
			...groups.map(g => `${categoryName(g[0])} ${hottest(g[1]).temp.toFixed(1)} °C`),
			fans.length ? _('%d fan(s)').format(fans.length) : null
		].filter(Boolean).join(' · '));
		dom.content(this.sensorBox, groups.length ? groups.map(g => E('div', { 'style': 'margin-bottom:.7em' }, [
			E('div', { 'style': 'font-weight:bold;margin-bottom:.3em' }, categoryName(g[0])),
			E('div', { 'style': 'display:flex;flex-wrap:wrap;gap:.4em' }, g[1].map(z =>
				E('div', { 'style': 'padding:.25em .6em;border:1px solid rgba(128,128,128,.25);border-radius:3px;min-width:8em' }, [
					E('span', { 'style': 'opacity:.75' }, sensorName(z) + ' '),
					E('span', { 'style': tempStyle(z.temp) }, `${z.temp.toFixed(1)} °C`)
				])))
		])) : E('p', {}, _('No temperature sensors found.')));

		dom.content(this.fanBox, fans.length ? [
			E('div', { 'style': 'font-weight:bold;margin-bottom:.3em' }, _('Fans')),
			table([ _('Sensor'), _('Speed'), _('PWM duty') ], fans.map(f => [
				`${f.chip} ${f.label}`,
				f.rpm != null ? `${f.rpm} RPM` : '—',
				f.pwm != null ? `${f.pwm.toFixed(0)}%` : '—'
			]))
		] : []);

		// ---- power details
		const prow = [];
		for (let r of pw.rapl || [])
			prow.push([ `RAPL ${r.sub ? '└ ' : ''}${r.name}`, r.w == null ? '—' : `${r.w.toFixed(2)} W`, _('measured') ]);
		for (let h of pw.hwmon || [])
			prow.push([ `${h.chip} ${h.label}`, watts(h.mw), _('measured') ]);
		if (pw.em_mw_max)
			prow.push([ _('CPU cores (Energy Model)'), watts(pw.em_mw), _('estimated') ]);

		// some fuel gauges report a fixed default (75.0 °C on the ZTE F50) when no battery thermistor is read
		let batTemp = '—';
		if (bat?.temp != null) {
			const bt = bat.temp / 10, others = sensors.map(z => z.temp);
			batTemp = `${bt.toFixed(1)} °C`;
			if (bt >= 60 && others.length && Math.max(...others) < bt - 15)
				batTemp += ' ' + _('(implausible, probably no battery thermistor)');
		}

		const pbox = [];
		if (prow.length)
			pbox.push(table([ _('Reading'), _('Power draw'), _('Type') ], prow));
		if (bat) {
			pbox.push(E('div', { 'style': 'font-weight:bold;margin:.6em 0 .3em' }, _('Battery')), table(
				[ _('Voltage'), _('Current (now / average)'), _('Power draw'), _('Charge'), _('Status'), _('Temperature'), _('External power') ],
				[[
					bat.uv == null ? '—' : `${(bat.uv / 1e6).toFixed(3)} V`,
					`${bat.ua == null ? '—' : (bat.ua / 1000).toFixed(0)} / ${bat.ua_avg == null ? '—' : (bat.ua_avg / 1000).toFixed(0)} mA`,
					watts(bat.mw),
					bat.capacity == null ? '—' : `${bat.capacity}%`,
					batteryStatus(bat.status),
					batTemp,
					[ bat.usb ? 'USB' : null, bat.ac ? _('adapter') : null ].filter(Boolean).join(' + ') || _('none (on battery)')
				]]));
		}
		const notes = [];
		if (pw.em_mw_max)
			notes.push(_('The CPU estimate looks up each core\'s full-load power at its current frequency in the kernel Energy Model (the device-tree power table the Energy Aware Scheduler uses) and scales it by the core\'s load; leakage, memory, modem and Wi-Fi are not included.'));
		if (bat)
			notes.push(_('Battery power is the fuel gauge\'s voltage × current. It is close to the whole device\'s power only when running on battery; on external power most current bypasses the battery.'));
		if (notes.length)
			pbox.push(E('div', { 'class': 'cbi-value-description' }, notes.join(' ')));
		dom.content(this.powerBox, pbox);

		const psum = [];
		if (rapl)
			psum.push(`RAPL ${rapl.w == null ? '—' : rapl.w.toFixed(2) + ' W'}`);
		else if (pw.em_mw_max)
			psum.push(_('CPU %s (estimated)').format(watts(pw.em_mw)));
		for (let h of (pw.hwmon || []).slice(0, 2))
			psum.push(`${h.label} ${watts(h.mw)}`);
		if (bat)
			psum.push(_('battery %s').format(watts(bat.mw)));
		this.powerDetails.setInfo(_('Power details'), psum.join(' · '));
		this.powerDetails.style.display = pbox.length ? '' : 'none';
	},

	updateStress: function(st) {
		const running = !!st?.running;
		this.stressBtn.className = 'btn cbi-button ' + (running ? 'cbi-button-negative' : 'cbi-button-positive');
		this.stressBtn.textContent = running ? _('Stop stress test') : _('Start stress test');
		[ this.workers, this.method, this.vm, this.duration, this.templimit ].forEach(e => e.disabled = running);

		const lines = [];
		if (running && st.run) {
			const r = st.run, el = st.now - r.started, parts = [
				_('%d workers').format(r.workers), r.method,
				r.vm ? _('memory %d%%').format(r.vm) : null,
				_('elapsed %s').format(fmtDur(el)),
				r.duration > 0 ? _('%s left').format(fmtDur(r.duration - el)) : _('no time limit'),
				r.templimit > 0 ? _('limit %d °C').format(r.templimit) : _('temperature guard off')
			].filter(Boolean);
			lines.push(E('div', {}, [ E('strong', { 'style': 'color:#c00' }, _('Running')), ' · ' + parts.join(' · ') ]));
		}
		else
			lines.push(E('div', {}, E('strong', {}, running ? _('Running') : _('Stopped'))));
		if (!running && st?.last) {
			const l = st.last, at = new Date(l.ended * 1000).toLocaleTimeString();
			let t;
			if (l.reason == 'finished')
				t = _('finished the set duration');
			else if (l.reason == 'stopped')
				t = _('stopped by hand');
			else if (l.reason == 'overheat')
				t = l.sensor ? _('stopped by the temperature guard (%d °C on %s)').format(l.temp, l.sensor)
					: _('stopped by the temperature guard (%d °C)').format(l.temp);
			else
				t = l.reason;
			lines.push(E('div', { 'style': 'opacity:.8' }, _('Last run: %s, %s').format(t, at)));
		}
		dom.content(this.stressState, lines);
		this.stressLog.textContent = st?.log || _('(none)');
	},

	updateIperf: function(ip) {
		const running = !!ip?.running, host = ip?.ip || window.location.hostname;
		this.iperfBtn.className = 'btn cbi-button ' + (running ? 'cbi-button-negative' : 'cbi-button-positive');
		this.iperfBtn.textContent = running ? _('Stop iperf3 server') : _('Start iperf3 server');
		const port = ip?.port ?? 5201, pf = port == 5201 ? '' : ` -p ${port}`;
		const cmd = (args, what) => [ E('br'), E('code', {}, `iperf3 -c ${host}${pf}${args}`), '　' + what ];
		dom.content(this.iperfState, [
			E('div', {}, running
				? [ E('strong', { 'style': 'color:#080' }, _('Running')), ' · ' + _('listening on port %d').format(port) ]
				: E('strong', {}, _('Stopped'))),
			E('div', { 'class': 'cbi-value-description' }, [
				_('Run the client on a computer or phone in the LAN:'),
				...cmd('', _('client → router (upload)')),
				...cmd(' -R', _('router → client (download)')),
				...cmd(' -P 4 -t 30', _('4 parallel streams, 30 seconds')),
				...cmd(' -u -b 0', _('UDP: loss and jitter'))
			])
		]);
		this.iperfLog.textContent = ip?.log || (running ? _('(waiting for a client…)') : _('(none)'));
	},

	toggleStress: function() {
		if (this.status?.stress?.running)
			return callStressStop().then(() => callStatus()).then(s => this.update(s));
		const min = parseFloat(this.duration.value) || 0, lim = parseInt(this.templimit.value);
		return callStressStart(parseInt(this.workers.value), this.method.value, Math.round(min * 60),
			isNaN(lim) ? 95 : lim, parseInt(this.vm.value) || 0)
			.then(r => { if (r?.error) ui.addNotification(null, E('p', {}, _('A stress test is already running.'))); })
			.then(() => new Promise(r => setTimeout(r, 600)))
			.then(() => callStatus()).then(s => this.update(s));
	},

	toggleIperf: function() {
		const fn = this.status?.iperf?.running ? callIperfStop : callIperfStart;
		return fn().then(() => new Promise(r => setTimeout(r, 400)))
			.then(() => callStatus()).then(s => this.update(s));
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
