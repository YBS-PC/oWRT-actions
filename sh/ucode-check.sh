#!/bin/bash
#=================================================
# Компиляция файлов ucode заданной версией ucode (как на роутере).
# Вызывает sh/check-repo.sh: ucode-check.sh <каталог ucode> <каталог пакета> <файл>...
# Файлы — пути от каталога пакета. Модули проверяются через импорт,
# шаблоны (.ut, template/) — в режиме шаблона. Импортируемых модулей, которых
# нет в каталоге (только файлы патчей, модули OpenWrt), заменяют заглушки
# с теми же именами экспорта; абсолютный путь импорта указывает на файл пакета.
# Вывод: «файл: ошибка (строка N)» на каждый файл, который не компилируется;
# код 1, если такие есть.
#=================================================
set -u
UC=$1; SRC=$2; shift 2
[ -x "$UC/bin/ucode" ] || { echo "нет $UC/bin/ucode"; exit 2; }
W=$(mktemp -d) || exit 2
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/t" "$W/mods" "$W/abs"
(cd "$SRC" && tar cf - --exclude=.git .) | tar xf - -C "$W/t" || exit 2

# Импорты: заглушки, ссылки на модули пакета, абсолютные пути — на копию.
python3 -I - "$W/t" "$W/mods" "$W/abs" "$UC/lib/ucode" <<'PY' || exit 2
import os, re, sys
t, mods, absd, native = sys.argv[1:5]
IMP = re.compile(r'\bimport\s+(?:([\w$]+)\s*,?\s*)?(\{[^}]*\}|\*\s*as\s+[\w$]+)?\s*from\s*([\'"])([^\'"]+)\3')

# Модули OpenWrt на C: одноимённый файл пакета (controller/admin/uci.uc) — не они
CMODS = {'debug', 'digest', 'fs', 'log', 'lua', 'math', 'nl80211', 'resolv',
         'rtnl', 'socket', 'struct', 'ubus', 'uci', 'uloop', 'zlib'}

def is_ucode(rel, p):
    if rel.endswith(('.uc', '.ut', '.mjs')) or '/rpcd/ucode/' in '/' + rel:
        return True
    try:
        with open(p, 'rb') as f:
            return f.readline().startswith(b'#!/usr/bin/ucode')
    except OSError:
        return False

files = []
for d, _, names in os.walk(t):
    for n in names:
        p = os.path.join(d, n)
        rel = os.path.relpath(p, t)
        if os.path.isfile(p) and not os.path.islink(p) and is_ucode(rel, p):
            files.append(p)
rels = [os.path.relpath(p, t) for p in files]

def find(suffix):
    for r in rels:
        if ('/' + r).endswith('/' + suffix.lstrip('/')):
            return os.path.join(t, r)
    return None

stubs = {}          # путь заглушки -> имена экспорта
def need_stub(path, names):
    stubs.setdefault(path, set()).update(names)

for p in files:
    src = open(p, encoding='utf-8', errors='replace').read()
    new = src
    for m in IMP.finditer(src):
        names = set()
        if m.group(2) and m.group(2).startswith('{'):
            for n in m.group(2)[1:-1].split(','):
                n = n.strip().split(' as ')[0].strip()
                if n:
                    names.add(n)
        mod = m.group(4)
        if mod.startswith('/'):
            real = find(mod)
            if real:
                target = real
            else:
                target = absd + mod
                need_stub(target, names)
            new = new.replace(m.group(3) + mod + m.group(3), m.group(3) + target + m.group(3))
        elif mod.startswith('.'):
            target = os.path.normpath(os.path.join(os.path.dirname(p), mod))
            if not os.path.exists(target) or target in stubs:
                need_stub(target, names)
        else:
            if '.' not in mod and os.path.exists(os.path.join(native, mod + '.so')):
                continue
            path = mod.replace('.', '/')
            link = os.path.join(mods, path + '.uc')
            real = None if mod in CMODS else find(path + '.uc') or find(path + '.mjs')
            if not real and mod.startswith('luci.'):
                real = find('ucode/' + mod[5:].replace('.', '/') + '.uc')
            if real:
                if not os.path.lexists(link):
                    os.makedirs(os.path.dirname(link), exist_ok=True)
                    os.symlink(real, link)
            else:
                need_stub(link, names)
    if new != src:
        open(p, 'w', encoding='utf-8').write(new)

for path, names in stubs.items():
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, 'w') as f:
        for n in sorted(names):
            f.write('export const %s = null;\n' % n)
        f.write('export default null;\n')
PY

cat > "$W/chk.uc" <<'UC'
try {
	loadfile(ARGV[0], { raw_mode: ARGV[1] != 'tmpl', module_search_path: split(getenv('UC_PATH'), ':') });
} catch (e) {
	print(e.message ?? e, '\n');
	exit(1);
}
UC

rc=0
for f in "$@"; do
    cf=$W/t/$f
    [ -f "$cf" ] || continue
    mode=raw
    case "/$f" in *.ut|*/template/*) mode=tmpl ;; esac
    tgt=$cf
    if [ "$mode" = raw ] && grep -q '^[[:space:]]*export[[:space:]]' "$cf"; then
        printf "import * as m from '%s';\n" "$cf" > "$W/w.uc"
        tgt=$W/w.uc
    fi
    if ! out=$(UC_PATH="$UC/lib/ucode/*.so:$W/mods/*.uc" LD_LIBRARY_PATH="$UC/lib" \
               "$UC/bin/ucode" "$W/chk.uc" "$tgt" "$mode" 2>&1); then
        rc=1
        # Первая ошибка без «Unable to compile …», её файл (если это другой модуль) и строка
        msg=$(printf '%s\n' "$out" | sed 's/^[[:space:]|]*//' |
              awk '/^Syntax error: Unable to compile / { next }
                   e == "" && /error: / { e = $0; next }
                   e != "" && x == "" && /^Expecting / { e = e ", " $0; x = 1; next }
                   e != "" && l == "" && /^In .*line [0-9]+/ {
                       m = $0; sub(/^In /, "", m); sub(/,? ?line .*/, "", m); sub(/.*\//, "", m)
                       l = $0; sub(/.*line /, "", l); sub(/,.*/, "", l) }
                   END { if (e == "") e = "ошибка"
                         if (l != "") e = e " (" (m != "" ? m ", " : "") "строка " l ")"
                         print e }')
        printf '%s: %s\n' "$f" "${msg//$W\/t\//}"
    fi
done
exit $rc
