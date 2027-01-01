//=================================================
// Страницы LuCI виртуального роутера в браузере. Запускает sh/vm-check.sh:
// node vm-check.js <адрес роутера> <каталог для снимков>
// Список страниц — из меню LuCI. На каждой: загрузка, вкладки, первое окно
// «Изменить» каждой таблицы и его вкладки; ничего не сохраняется.
// Ошибка — исключение JavaScript, ответ сервера 4xx/5xx, красное сообщение
// LuCI, страница или окно, которые не открылись. Снимок страницы с ошибкой —
// в каталоге. Так же — страница /edge/ (files/root/apps/edge-panel.tar.gz), в
// ней ошибка — и сообщение в консоли. Вывод: «СТРАНИЦА …», «ОШИБКА …»; код 1 — есть ошибки.
//=================================================
'use strict';
const fs = require('fs');
let pw;
try { pw = require('playwright'); } catch (e) { pw = require('playwright-core'); }

const [ base, shots ] = process.argv.slice(2);
const WAIT = 40000;
// Действия, а не страницы
const SKIP = /^admin\/(logout|menu|translations|ubus|uci)(\/|$)/;

const chrome = [ process.env.CHROME, '/usr/bin/google-chrome', '/usr/bin/chromium', '/opt/pw-browsers/chromium' ]
	.find((p) => p && fs.existsSync(p));

function pages(node, path, out) {
	const t = node.action?.type;
	if (path && node.title && node.satisfied !== false && !SKIP.test(path) &&
	    [ 'view', 'template', 'cbi', 'form', 'arcombine' ].includes(t))
		out.push(path);
	for (const [ name, child ] of Object.entries(node.children || {}).sort((a, b) => (a[1].order ?? 1000) - (b[1].order ?? 1000)))
		pages(child, path ? `${path}/${name}` : name, out);
	return out;
}

(async () => {
	const browser = await pw.chromium.launch({ executablePath: chrome, args: [ '--no-sandbox' ] });
	const ctx = await browser.newContext({ locale: 'ru-RU', viewport: { width: 1400, height: 1000 } });
	const page = await ctx.newPage();
	let errs = [], where = '';
	const add = (m) => {
		m = (where ? `${where}: ` : '') + String(m).replace(/\s+/g, ' ').trim().slice(0, 300);
		if (!errs.includes(m))
			errs.push(m);
	};
	page.on('pageerror', (e) => add(`JavaScript: ${e.name}: ${e.message}`));
	// 404 от cgi-download и cgi-exec — нет файла журнала или программы, страницы это знают
	page.on('response', (r) => { if (r.status() >= 400 && !(r.status() === 404 && /\/cgi-(download|exec)/.test(r.url()))) add(`ответ ${r.status()} ${r.url().replace(base, '').split('?')[0]}`); });

	// Вход: пароля в образе нет
	await page.goto(`${base}/cgi-bin/luci/`, { waitUntil: 'load', timeout: WAIT });
	if (await page.locator('input[name=luci_password]').count()) {
		await page.fill('input[name=luci_username]', 'root');
		await page.locator('.cbi-button-positive, button.important, input[type=submit]').first().click();
	}
	await page.waitForSelector('#view', { timeout: WAIT });
	const menu = await page.evaluate(async () => {
		const r = await fetch(L.url('admin/menu'), { credentials: 'same-origin' });
		return r.json();
	});
	const list = pages(menu, '', []);
	if (!list.length)
		throw new Error('меню LuCI пустое');

	const alerts = () => page.evaluate(() => [ ...document.querySelectorAll('#maincontent .alert-message.error, #maincontent .alert-message.danger, .modal .alert-message.error, .modal .alert-message.danger, #view > .alert-message.error') ]
		.filter((e) => e.offsetParent).map((e) => e.innerText));
	const settle = (ms) => page.waitForTimeout(ms);
	// Следующая непройденная вкладка в открытых разделах: сначала вложенные
	// (в закрытом разделе щелчок попал бы в другой элемент). Возвращает её
	// название и true, если она уже открыта; null — все пройдены.
	const next_tab = (root) => page.evaluate((root) => {
		document.querySelectorAll('[data-vm-tab]').forEach((e) => e.removeAttribute('data-vm-tab'));
		const seen = window.vmSeen ||= {};
		let best = null;
		for (const a of document.querySelectorAll(`${root} .cbi-tabmenu > li > a`)) {
			let path = [], hidden = !a.offsetParent;
			for (let e = a.parentNode; e && !e.matches(root); e = e.parentNode)
				if (e.dataset?.tab && e.dataset.tabTitle != null) {
					path.push(e.dataset.tab);
					hidden ||= e.dataset.tabActive !== 'true';
				}
			const key = `${root} ${path.join('/')} ${a.innerText}`;
			if (!hidden && !seen[key] && (!best || path.length > best.depth))
				best = { a, key, depth: path.length };
		}
		if (!best)
			return null;
		seen[best.key] = true;
		best.a.setAttribute('data-vm-tab', '');
		return [ best.a.innerText.trim(), best.a.parentNode.classList.contains('cbi-tab') ];
	}, root);
	// Открытая вкладка на щелчок не отвечает
	const open_tab = async (tab) => { if (!tab[1]) await page.locator('[data-vm-tab]').click({ timeout: 5000 }); };
	// Нажимает кнопку «Изменить» видимой таблицы, где её ещё не нажимали;
	// false — таких нет. Сразу в странице: строки таблиц обновляются на ходу.
	const next_edit = () => page.evaluate(() => {
		const seen = window.vmSeen ||= {};
		for (const [ n, t ] of document.querySelectorAll('#view .cbi-section-table').entries()) {
			const b = [ ...t.querySelectorAll('.cbi-button-edit') ].find((e) => e.offsetParent);
			if (!b || b.disabled || t.closest('[data-tab-active="false"]') || seen['table ' + n])
				continue;
			seen['table ' + n] = true;
			b.click();
			return true;
		}
		return false;
	});
	let bad = 0;
	const report = async (path) => {
		if (!errs.length)
			return;
		bad++;
		await page.screenshot({ path: `${shots}/${path.replace(/\//g, '_')}.png`, fullPage: true }).catch(() => { });
		for (const m of errs)
			console.log(`ОШИБКА страница ${path}: ${m}`);
	};

	// Перевод из патчей проверяется, только если страницы на русском
	if (await page.evaluate(() => document.documentElement.lang) !== 'ru') {
		bad++;
		console.log('ОШИБКА страницы LuCI не на русском языке: перевод не проверен');
	}

	for (const path of list) {
		errs = []; where = '';
		const t = Date.now();
		let tabs = 0, modals = 0;
		try {
			await page.goto(`${base}/cgi-bin/luci/${path}`, { waitUntil: 'load', timeout: WAIT });
			await page.waitForFunction(() => {
				const v = document.querySelector('#view');
				return !v || (v.children.length > 0 && !v.querySelector(':scope > .spinning'));
			}, null, { timeout: WAIT });
			const ms = Date.now() - t;
			// Строка состояния homeproxy — вместе со страницей, а не через круг опроса LuCI (5 с)
			if (await page.evaluate(() => document.querySelector('#service_status:not(:has(strong))') != null))
				add('строка состояния службы пуста');
			await settle(700);
			for (const a of await alerts())
				add(`сообщение: ${a}`);

			for (let tab = await next_tab('#view'), first = true; tab || first; tab = await next_tab('#view'), first = false) {
				if (tab) {
					where = `вкладка «${tab[0]}»`;
					await open_tab(tab);
					tabs++;
					await settle(150);
				}
				const at = where;
				for (;;) {
					where = `${at ? at + ', ' : ''}окно «Изменить»`;
					if (!await next_edit())
						break;
					await page.waitForFunction(() => document.body.classList.contains('modal-overlay-active') &&
						document.querySelector('.modal .cbi-section, .modal .cbi-map, .modal .right button') &&
						!document.querySelector('.modal > .spinning'), null, { timeout: WAIT });
					modals++;
					const win = where;
					for (let mt; (mt = await next_tab('.modal'));) {
						where = `${win}, вкладка «${mt[0]}»`;
						await open_tab(mt);
						await settle(50);
					}
					where = win;
					for (const a of await alerts())
						add(`сообщение: ${a}`);
					// У следующего окна вкладки могут называться так же
					await page.evaluate(() => {
						L.ui ? L.ui.hideModal() : document.body.classList.remove('modal-overlay-active');
						for (const k in window.vmSeen)
							if (k.startsWith('.modal'))
								delete window.vmSeen[k];
					});
					await settle(100);
				}
				where = at;
				for (const a of await alerts())
					add(`сообщение: ${a}`);
				where = '';
			}
			console.log(`СТРАНИЦА ${path}: ${ms} мс${tabs ? `, вкладок ${tabs}` : ''}${modals ? `, окон ${modals}` : ''}`);
		} catch (e) {
			add(e.name === 'TimeoutError' ? `не открылась за ${WAIT / 1000} с (${e.message.split('\n')[0]})` : e.message.split('\n')[0]);
			console.log(`СТРАНИЦА ${path}: не открылась`);
		}
		where = '';
		await report(path);
	}

	if (fs.existsSync('files/root/apps/edge-panel.tar.gz')) {
		errs = [];
		page.on('console', (m) => { if (m.type() === 'error') add(`консоль: ${m.text()}`); });
		const t = Date.now();
		await page.goto(`${base}/edge/`, { waitUntil: 'load', timeout: WAIT })
			.then(() => page.waitForFunction(() => /^обновлено/.test(document.querySelector('#upd')?.textContent), null, { timeout: WAIT }))
			.then(() => console.log(`СТРАНИЦА edge: ${Date.now() - t} мс`))
			.catch((e) => add(`нет данных роутера: ${e.message.split('\n')[0]}`));
		await settle(2000);
		await report('edge');
	}
	await browser.close();
	process.exit(bad ? 1 : 0);
})().catch((e) => { console.log(`${e.name}: ${e.message.split('\n')[0]}`); process.exit(2); });
