'use strict';
'require view';
'require rpc';
'require poll';

var callStatus = rpc.declare({
	object: 'fanctl',
	method: 'status',
	expect: {}
});

var callLogs = rpc.declare({
	object: 'fanctl',
	method: 'logs',
	params: [ 'lines' ],
	expect: {}
});

var callSetConfig = rpc.declare({
	object: 'fanctl',
	method: 'set_config',
	params: [ 'payload' ],
	expect: {}
});

var callAction = rpc.declare({
	object: 'fanctl',
	method: 'action',
	params: [ 'action' ],
	expect: {}
});

function fmtUptime(sec) {
	sec = parseInt(sec || 0, 10);
	var d = Math.floor(sec / 86400);
	var h = Math.floor((sec % 86400) / 3600);
	var m = Math.floor((sec % 3600) / 60);
	if (d > 0) return d + 'д ' + h + 'ч ' + m + 'м';
	if (h > 0) return h + 'ч ' + m + 'м';
	return m + 'м ' + (sec % 60) + 'с';
}

function fmtMb(kb) {
	kb = parseInt(kb || 0, 10);
	if (kb >= 1024 * 1024) return (kb / 1024 / 1024).toFixed(2) + ' ГБ';
	return Math.round(kb / 1024) + ' МБ';
}

function row(label) {
	var val = E('td', { 'class': 'td' }, '—');
	var tr = E('tr', { 'class': 'tr' }, [
		E('th', { 'class': 'th left', 'style': 'width: 45%' }, label),
		val
	]);
	return { tr: tr, val: val };
}

var FIELD_DEFS = [
	[ 'cpu_tmin', 'CPU tmin, °C', 'number' ],
	[ 'cpu_tmax', 'CPU tmax, °C', 'number' ],
	[ 'min_duty', 'Минимальные обороты, %', 'number' ],
	[ 'max_duty', 'Максимальные обороты, %', 'number' ],
	[ 'hysteresis', 'Гистерезис, %', 'number' ],
	[ 'interval', 'Интервал опроса, с', 'number' ],
	[ 'temp_filter', 'Сглаживание температуры (EMA, 1 = выкл)', 'number' ],
	[ 'net_probe_timeout', 'Таймаут проверки сайта, с', 'number' ],
	[ 'net_check_every', 'Проверять сеть раз в N циклов', 'number' ],
	[ 'rus_check_hosts', 'Российские сайты белого списка (через пробел)', 'text' ],
	[ 'global_check_hosts', 'Зарубежные сайты для контроля (через пробел)', 'text' ],
	[ 'tach_fail_limit', 'Порог отказа тахометра, проверок', 'number' ],
	[ 'fan_restart_on_fault', 'Разгонный импульс при отказе вентилятора', 'checkbox' ],
	[ 'wd_boot_grace', 'Watchdog: пауза после загрузки, с', 'number' ],
	[ 'wd_absent_timeout', 'Watchdog: отсутствие модема до реакции, с', 'number' ],
	[ 'wd_recovery_mode', 'Watchdog: режим восстановления', 'select', [ 'auto', 'power_cycle', 'reset_xhci', 'reboot' ] ],
	[ 'wd_aux_power_gpio', 'Watchdog: GPIO питания AUX (пусто = нет)', 'number' ],
	[ 'wd_aux_power_active', 'Watchdog: AUX активен высоким уровнем', 'checkbox' ],
	[ 'wd_aux_off_seconds', 'Watchdog: пауза выключения AUX, с', 'number' ],
	[ 'wd_reboot_on_failure', 'Watchdog: перезагружать при неудаче', 'checkbox' ],
	[ 'wd_reboot_after_attempts', 'Watchdog: попыток до перезагрузки', 'number' ],
	[ 'wd_max_reboots', 'Watchdog: максимум перезагрузок подряд', 'number' ],
	[ 'wd_stable_seconds', 'Watchdog: стабильность для сброса счётчика, с', 'number' ],
	[ 'wd_check_interval', 'Watchdog: интервал проверки, с', 'number' ]
];

return view.extend({
	load: function() {
		return callStatus().catch(function(err) {
			return { error: String(err) };
		});
	},

	render: function(data) {
		var refs = {};
		var msgEl = E('div', { 'style': 'margin: 8px 0; font-weight: bold;' }, '');
		var logEl = E('pre', { 'style': 'max-height: 320px; overflow: auto; margin: 0;' }, '');

		function addRow(section, key, label) {
			var r = row(label);
			refs[key] = r.val;
			section.appendChild(r.tr);
		}

		function setText(key, text) {
			if (refs[key]) refs[key].textContent = text;
		}

		function setMessage(text, isError) {
			msgEl.textContent = text || '';
			msgEl.style.color = isError ? '#c0392b' : '';
		}

		var sysTbl = E('table', { 'class': 'table' });
		addRow(sysTbl, 'uptime', 'Аптайм');
		addRow(sysTbl, 'load', 'Load average');
		addRow(sysTbl, 'mem', 'Память (доступно / всего)');
		addRow(sysTbl, 'swap', 'Swap (свободно / всего)');

		var fanTbl = E('table', { 'class': 'table' });
		addRow(fanTbl, 'cpu_temp', 'Температура CPU');
		addRow(fanTbl, 'duty', 'PWM вентилятора');
		addRow(fanTbl, 'tach', 'Тахометр');
		addRow(fanTbl, 'fan_fault', 'Отказ вентилятора');

		var modemTbl = E('table', { 'class': 'table' });
		addRow(modemTbl, 'modem_present', 'Модем 8087:095a на USB');
		addRow(modemTbl, 'modem_temp', 'Температура модема');
		addRow(modemTbl, 'iface', 'LTE-интерфейс');
		addRow(modemTbl, 'ip', 'IP-адреса');
		addRow(modemTbl, 'internet', 'Доступ в интернет');
		addRow(modemTbl, 'net_mode', 'Режим сети');
		addRow(modemTbl, 'led_net', 'LED сети');

		var wdTbl = E('table', { 'class': 'table' });
		addRow(wdTbl, 'wd_enabled', 'Watchdog включён');
		addRow(wdTbl, 'wd_present', 'Модем видит watchdog');
		addRow(wdTbl, 'wd_absent', 'Отсутствует, с');
		addRow(wdTbl, 'wd_attempts', 'Попыток восстановления');
		addRow(wdTbl, 'wd_last', 'Последнее действие');
		addRow(wdTbl, 'wd_reboots', 'Перезагрузок подряд');

		function applyStatus(s) {
			if (!s || s.error) return;
			setText('uptime', fmtUptime(s.uptime));
			setText('load', s.load || '—');
			setText('mem', fmtMb(s.mem_avail) + ' / ' + fmtMb(s.mem_total));
			setText('swap', fmtMb(s.swap_free) + ' / ' + fmtMb(s.swap_total));

			setText('cpu_temp', (s.cpu_temp || 0) + ' °C (сглажено: ' + (s.cpu_temp_filtered || 0) + ' °C)');
			setText('duty', (s.duty || 0) + ' %');
			setText('tach', (parseInt(s.tach_enabled, 10) === 1)
				? ('активен, ошибок подряд: ' + (s.fan_fail_count || 0))
				: 'отключён (нет gpiomon)');
			setText('fan_fault', parseInt(s.fan_fault, 10) === 1 ? 'ОТКАЗ' : 'OK');
			refs.fan_fault.style.color = parseInt(s.fan_fault, 10) === 1 ? '#c0392b' : '#27ae60';

			setText('modem_present', parseInt(s.modem_present, 10) === 1 ? 'да' : 'нет');
			setText('modem_temp', parseInt(s.modem_present, 10) === 1
				? (parseInt(s.modem_temp_valid, 10) === 1 ? ((s.modem_temp || 0) + ' °C') : 'нет данных')
				: '—');
			setText('iface', (s.iface || 'LTE') + ': ' + (parseInt(s.iface_up, 10) === 1 ? 'UP' : 'DOWN') +
				(s.apn ? ', APN ' + s.apn : ''));
			var ips = [];
			if (s.ip4) ips.push(s.ip4);
			if (s.ip6) ips.push(s.ip6);
			setText('ip', ips.length ? ips.join(', ') : '—');
			setText('internet', parseInt(s.internet_up, 10) === 1 ? 'есть' : 'нет');
			refs.internet.style.color = parseInt(s.internet_up, 10) === 1 ? '#27ae60' : '#c0392b';
			var modeText = 'нет сети';
			if (s.net_mode === 'online') modeText = 'обычный интернет';
			else if (s.net_mode === 'whitelist') modeText = 'белый список (только российские сайты)';
			setText('net_mode', modeText);
			refs.net_mode.style.color = s.net_mode === 'whitelist' ? '#e67e22' : '';
			setText('led_net', s.led_net_state || '—');

			setText('wd_enabled', parseInt(s.wd_enabled, 10) === 1 ? 'да' : 'нет');
			setText('wd_present', parseInt(s.wd_present, 10) === 1 ? 'да' : 'нет');
			setText('wd_absent', s.wd_absent_for || 0);
			setText('wd_attempts', s.wd_attempts || 0);
			setText('wd_last', (s.wd_last_action || 'none') + (s.wd_last_action_time ? ' (на ' + fmtUptime(s.wd_last_action_time) + ' аптайма)' : ''));
			setText('wd_reboots', s.wd_reboots || 0);
		}

		function runAction(action, confirmText) {
			if (confirmText && !window.confirm(confirmText)) return;
			setMessage('Выполняется…', false);
			callAction(action).then(function(res) {
				setMessage(res.message || 'Готово', parseInt(res.ok, 10) === 0);
			}).catch(function(err) {
				setMessage('Ошибка: ' + err, true);
			});
		}

		function btn(text, action, cls, confirmText) {
			return E('button', {
				'class': 'btn cbi-button ' + (cls || 'cbi-button-action'),
				'style': 'margin: 4px 6px 4px 0;',
				'click': function(ev) {
					ev.preventDefault();
					runAction(action, confirmText);
				}
			}, text);
		}

		var logBtn = E('button', {
			'class': 'btn cbi-button cbi-button-neutral',
			'style': 'margin: 4px 6px 4px 0;',
			'click': function(ev) {
				ev.preventDefault();
				setMessage('Загрузка логов…', false);
				callLogs(150).then(function(res) {
					logEl.textContent = res.lines || '(пусто)';
					setMessage('Логи обновлены', false);
				}).catch(function(err) {
					setMessage('Ошибка чтения логов: ' + err, true);
				});
			}
		}, 'Показать логи');

		var actionsBox = E('div', {}, [
			btn('Переподключить LTE', 'modem_reconnect', 'cbi-button-action'),
			btn('Цикл питания модема', 'modem_power_cycle', 'cbi-button-action', 'Выключить и снова включить питание модема через AUX GPIO?'),
			btn('Перезапустить fanctl', 'restart_fanctl', 'cbi-button-action'),
			btn('Перезапустить watchdog', 'restart_watchdog', 'cbi-button-action'),
			logBtn,
			btn('Перезагрузить роутер', 'reboot', 'cbi-button-negative', 'Перезагрузить роутер сейчас?')
		]);

		var cfg = (data && data.config) || {};
		var inputs = {};
		var formRows = [];

		FIELD_DEFS.forEach(function(def) {
			var key = def[0], label = def[1], type = def[2], options = def[3];
			var val = cfg[key];
			var input;
			if (type === 'checkbox') {
				input = E('input', { 'type': 'checkbox' });
				input.checked = (String(val) === '1');
			} else if (type === 'select') {
				input = E('select', { 'class': 'cbi-input-select' });
				options.forEach(function(opt) {
					var o = E('option', { 'value': opt }, opt);
					if (String(val) === opt) o.selected = true;
					input.appendChild(o);
				});
			} else if (type === 'text') {
				input = E('input', {
					'type': 'text',
					'class': 'cbi-input-text',
					'style': 'width: 100%;'
				});
				input.value = (val === undefined || val === null) ? '' : String(val);
			} else {
				input = E('input', {
					'type': 'number',
					'class': 'cbi-input-text',
					'min': '0',
					'step': '1',
					'style': 'width: 140px;'
				});
				input.value = (val === undefined || val === null) ? '' : String(val);
			}
			inputs[key] = input;
			formRows.push(E('tr', { 'class': 'tr' }, [
				E('th', { 'class': 'th left', 'style': 'width: 60%' }, label),
				E('td', { 'class': 'td' }, input)
			]));
		});

		function saveConfig() {
			var out = {};
			FIELD_DEFS.forEach(function(def) {
				var key = def[0], type = def[2];
				var el = inputs[key];
				if (type === 'checkbox') {
					out[key] = el.checked ? '1' : '0';
				} else {
					out[key] = (el.value === undefined || el.value === null) ? '' : String(el.value).trim();
				}
			});
			setMessage('Сохранение настроек…', false);
			callSetConfig(JSON.stringify(out)).then(function(res) {
				setMessage(res.message || 'Сохранено', parseInt(res.ok, 10) === 0);
			}).catch(function(err) {
				setMessage('Ошибка сохранения: ' + err, true);
			});
		}

		var settingsTbl = E('table', { 'class': 'table' }, formRows);
		var saveBtn = E('button', {
			'class': 'btn cbi-button cbi-button-apply',
			'style': 'margin-top: 8px;',
			'click': function(ev) {
				ev.preventDefault();
				saveConfig();
			}
		}, 'Сохранить и применить');

		var root = E('div', { 'class': 'cbi-map' }, [
			E('h2', {}, 'Router Control'),
			E('div', { 'class': 'cbi-map-descr' }, 'Вентилятор, светодиоды, кнопка, LTE-интерфейс и watchdog модема.'),

			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, 'Система'),
				sysTbl
			]),
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, 'Вентилятор и охлаждение'),
				fanTbl
			]),
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, 'Модем и связь'),
				modemTbl
			]),
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, 'Watchdog модема'),
				wdTbl
			]),
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, 'Действия'),
				actionsBox,
				msgEl
			]),
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, 'Настройки'),
				settingsTbl,
				saveBtn
			]),
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, 'Логи'),
				logEl
			])
		]);

		applyStatus(data);

		poll.add(function() {
			return callStatus().then(function(s) {
				if (s && !s.error) applyStatus(s);
			}).catch(function() {});
		}, 5);

		return root;
	}
});
