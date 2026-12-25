'use strict';
'require baseclass';
'require rpc';

/* Блок «Процессор» на странице «Статус» → «Обзор»: загрузка и температура.
 * Файл не из пакета LuCI: его добавляет папка files/ (см. files/README.md).
 * Данные отдаёт /usr/share/rpcd/ucode/luci.cpu. */

const callStatus = rpc.declare({
	object: 'luci.cpu',
	method: 'status'
});

/* Этих строк нет в переводах LuCI */
const ru = /^ru/.test(document.documentElement.lang);

function setBar(bar, percent, text) {
	bar.setAttribute('title', text);
	bar.firstElementChild.style.width = '%.2f%%'.format(Math.min(percent, 100));

	return bar;
}

function newBar() {
	return setBar(E('div', { 'class': 'cbi-progressbar' }, E('div')), 0, '…');
}

return baseclass.extend({
	title: ru ? 'Процессор' : 'CPU',

	/* Загрузка в процентах между прошлым ответом роутера и этим. null — прошлого
	 * ответа нет, он старше 30 секунд (блок был скрыт) или роутер перезагрузился. */
	getLoad: function(st) {
		const last = this.last, now = Date.now();

		this.last = { time: now, total: st.total, idle: st.idle };

		if (!last || now - last.time > 30000 || st.total <= last.total)
			return null;

		const percent = 100 - 100 * (st.idle - last.idle) / (st.total - last.total);

		/* Счётчик ожидания диска в ядре может немного уменьшиться */
		return Math.min(Math.max(percent, 0), 100);
	},

	load: function() {
		return L.resolveDefault(callStatus(), null);
	},

	render: function(st) {
		/* Нет ответа — блок остаётся как был (или скрыт) */
		if (!st?.total)
			return null;

		const load = newBar(), table = E('table', { 'class': 'table' });

		const showLoad = (st) => {
			const percent = this.getLoad(st);

			if (percent != null)
				setBar(load, percent, '%d%%'.format(Math.round(percent)));

			return percent != null;
		};

		const addRow = (label, bar) => table.appendChild(E('tr', { 'class': 'tr' }, [
			E('td', { 'class': 'td left', 'width': '33%' }, [ label ]),
			E('td', { 'class': 'td left' }, [ bar ])
		]));

		/* При открытии страницы сравнить не с чем: второй ответ — через секунду */
		if (!showLoad(st))
			window.setTimeout(() => this.load().then((st) => st?.total && showLoad(st)), 1000);

		addRow(ru ? 'Загрузка' : 'Load', load);

		if (st.temp != null)
			addRow(ru ? 'Температура' : 'Temperature',
				setBar(newBar(), st.temp, '%d °C'.format(Math.round(st.temp))));

		return table;
	}
});
