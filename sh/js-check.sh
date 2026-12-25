#!/bin/bash
#=================================================
# Файлы JavaScript после сжатия, как в сборке: LuCI пропускает их через jsmin
# (CONFIG_LUCI_JSMIN, по умолчанию включено). jsmin узнаёт регулярное выражение
# не везде — например, после «=>» или return принимает «//» в нём за
# комментарий, и на роутере страница не открывается.
# Вызывает sh/check-repo.sh: js-check.sh <программа jsmin> <каталог пакета> <файл>...
# Сравнивается разобранный код до и после jsmin. Не ошибка — пробелы: табуляцию
# в строках jsmin меняет на пробел, а в шаблонных строках внутри других
# шаблонных строк убирает лишние. Разбор — acorn, который есть внутри node; без
# него проверяется только, что сжатый файл читается (check-repo.sh предупредит).
# Вывод: «файл: ошибка» на каждый плохой файл; код 1, если такие есть.
#=================================================
set -u
MIN=$1; SRC=$2; shift 2
[ -x "$MIN" ] || { echo "нет $MIN"; exit 2; }
W=$(mktemp -d) || exit 2
trap 'rm -rf "$W"' EXIT

cat > "$W/cmp.js" <<'JS'
const fs = require('fs');
let acorn = null;
try { acorn = require('internal/deps/acorn/acorn/dist/acorn'); } catch (e) { }
const [ src, min ] = process.argv.slice(2).map((f) => fs.readFileSync(f, 'utf8'));
// то же, что jsmin делает с управляющими символами
const text = src.replace(/\r/g, '\n').replace(/[\x00-\x09\x0b-\x1f]/g, ' ');
// Файлы LuCI — тело функции
const parse = (t) => acorn ? acorn.parse(t, { ecmaVersion: 'latest', allowReturnOutsideFunction: true, locations: true }) : new Function(t);
const near = (t, e) => (e.pos == null) ? '' : ', рядом: ' + t.slice(Math.max(0, e.pos - 40), e.pos + 40).replace(/\s+/g, ' ').trim();
const fail = (m) => { console.log(m); process.exit(1); };
let a, b;
try { a = parse(text); } catch (e) { fail(`не читается — ${e.message}${near(text, e)}`); }
try { b = parse(min); } catch (e) { fail(`после jsmin не читается — ${e.message}${near(min, e)}`); }
if (!acorn)
	process.exit(0);
// Первое отличие: узел исходного кода, в котором оно
const diff = (x, y, at) => {
	if (x === null || y === null || typeof x !== 'object' || typeof y !== 'object')
		return Object.is(x, y) ? null : at;
	if (x instanceof RegExp || y instanceof RegExp)
		return (String(x) === String(y)) ? null : at;
	at = x.loc ?? at;
	if (x.type === 'TemplateElement' && y.type === 'TemplateElement')
		return (x.value.raw.replace(/\s+/g, '') === y.value.raw.replace(/\s+/g, '')) ? null : at;
	const keys = new Set([ ...Object.keys(x), ...Object.keys(y) ]);
	for (const k of keys) {
		if (k === 'start' || k === 'end' || k === 'loc')
			continue;
		const d = (k in x && k in y) ? diff(x[k], y[k], at) : at;
		if (d)
			return d;
	}
	return null;
};
const d = diff(a, b, a.loc);
if (d)
	fail(`после jsmin код другой, строка ${d.start.line}: ${text.split('\n')[d.start.line - 1].trim().slice(0, 120)}`);
JS

rc=0
for f in "$@"; do
    [ -f "$SRC/$f" ] || continue
    if ! out=$("$MIN" < "$SRC/$f" 2>&1 >"$W/min.js"); then
        # Сборка в этом случае оставляет файл как есть
        cp "$SRC/$f" "$W/min.js"
    fi
    if ! out=$(node --expose-internals "$W/cmp.js" "$SRC/$f" "$W/min.js" 2>&1); then
        rc=1
        printf '%s: %s\n' "$f" "$(printf '%s\n' "$out" | head -n 1)"
    fi
done
exit $rc
