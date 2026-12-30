#!/bin/bash
#=================================================
# Проверка репозитория: workflow Check.yml (запускается вручную) или
# локально: sh/check-repo.sh [каталог для отчёта].
#
# 1. Файлы: workflow (разбор YAML, длина выражений run — см. CLAUDE.md),
#    bash -n для sh/*.sh, busybox ash -n для скриптов из files/, shellcheck
#    -S error; файлы JSON и ucode из files/ (ucode — как в пункте 2);
#    в патчах — строка index в каждом diff, «Requires:» на патч той же
#    серии выше по порядку, коммит в первой строке BASE, таблица и числа
#    патчей в patches/README.md.
# 2. Серии патчей и репозитории авторов (адрес и ветка — из таблицы в
#    patches/README.md, без ветки — ветка автора по умолчанию), кроме
#    фидов, отключённых в sh/WRT-part1.sh:
#    - коммит из BASE: серия ложится по очереди, «хеш до» каждого файла
#      совпадает (sh/patch-drift.sh) — иначе ошибка;
#    - там же файлы ucode из патчей компилируются ucode из OpenWrt 25.12
#      (двух последних выпусков и ветки, с патчами пакета OpenWrt;
#      sh/ucode-check.sh; нужны cmake и libjson-c-dev) — иначе ошибка;
#    - там же файлы JavaScript из патчей проходят сжатие jsmin из фида LuCI,
#      как в сборке, и остаются тем же кодом (sh/js-check.sh; нужны cc и
#      node) — иначе ошибка;
#    - последний коммит ветки: сколько новых коммитов и что сделала бы с
#      серией сборка на этом коде (проверки — в том же порядке, что в
#      part2/part3). Патч не лёг бы — предупреждение и что это значит для
#      сборки.
# Итог — в каталоге отчёта: errors.txt, warnings.txt (без номеров коммитов:
# по ним workflow решает, изменилось ли что-то), summary.md. Код выхода 1,
# если есть ошибки.
#=================================================
set -u
export GIT_TERMINAL_PROMPT=0

ROOT=$(cd "$(dirname "$0")/.." && pwd) || exit 2
OUT=${1:-$ROOT/check-out}
mkdir -p "$OUT" && OUT=$(cd "$OUT" && pwd) || exit 2
WORK=$(mktemp -d) || exit 2
trap 'rm -rf "$WORK"' EXIT
cd "$ROOT" || exit 2
: > "$OUT/errors.txt"
: > "$OUT/warnings.txt"
: > "$WORK/series.md"

# shellcheck source=sh/patch-drift.sh
. "$ROOT/sh/patch-drift.sh" || exit 2

# Строка для аннотации Actions: «%» и переводы строк экранируются.
annot() { local _s=${1//'%'/%25}; _s=${_s//$'\r'/%0D}; printf '%s' "${_s//$'\n'/%0A}"; }
err()  { printf '%s\n' "$*" >> "$OUT/errors.txt";   printf '::error::%s\n' "$(annot "$*")"; }
warn() { printf '%s\n' "$*" >> "$OUT/warnings.txt"; printf '::warning::%s\n' "$(annot "$*")"; }
have() { command -v "$1" >/dev/null 2>&1; }
# Сеть: до трёх попыток.
retry() { local _i; for _i in 1 2 3; do "$@" && return 0; [ "$_i" = 3 ] || sleep 5; done; return 1; }

#=================================================
echo ">>> 1. Файлы репозитория"
#=================================================
if python3 -c 'import yaml' 2>/dev/null; then
    while IFS= read -r _l; do
        [ -n "$_l" ] && err "$_l"
    done < <(python3 -I - .github/workflows/*.yml <<'PY'
import re, sys, yaml
LIMIT = 21000
for f in sys.argv[1:]:
    try:
        d = yaml.safe_load(open(f, encoding='utf-8'))
    except Exception as e:
        print(f"{f}: YAML не разбирается: {str(e).splitlines()[0]}")
        continue
    for jn, j in ((d or {}).get('jobs') or {}).items():
        for i, st in enumerate((j or {}).get('steps') or []):
            r = st.get('run')
            if not isinstance(r, str) or '${{' not in r:
                continue
            ex = re.findall(r'\$\{\{(.*?)\}\}', r, re.S)
            t = re.sub(r'\$\{\{.*?\}\}', '{0}', r, flags=re.S)
            n = len("format('')") + len(t.replace("'", "''").replace('{', '{{').replace('}', '}}')) + sum(len(e) + 2 for e in ex)
            if n >= LIMIT:
                print(f"{f}: job {jn}, шаг «{st.get('name', i + 1)}» — выражение run {n} символов (предел {LIMIT}), workflow недействителен")
PY
    )
else
    err "нет модуля yaml для python3: workflow не проверены"
fi

for _f in sh/*.sh; do
    _o=$(bash -n "$_f" 2>&1) || err "$_f: bash -n: $(printf '%s\n' "$_o" | head -n 1)"
done
# Скрипты, которые попадают в образ: #!/bin/sh и скрипты SQM (*.qos).
ASH_FILES=()
while IFS= read -r _f; do
    case "$_f" in
        *.qos) ASH_FILES+=("$_f") ;;
        *) [ "$(head -n 1 "$_f")" = "#!/bin/sh" ] && ASH_FILES+=("$_f") ;;
    esac
done < <(find files -type f | sort)
if have busybox; then
    for _f in "${ASH_FILES[@]}"; do
        _o=$(busybox ash -n "$_f" 2>&1) || err "$_f: busybox ash -n: $(printf '%s\n' "$_o" | head -n 1)"
    done
else
    err "нет busybox: скрипты из files/ не проверены (ash -n)"
fi
if have shellcheck; then
    while IFS= read -r _l; do [ -n "$_l" ] && err "shellcheck: $_l"; done \
        < <(shellcheck -S error -f gcc sh/*.sh 2>&1)
    [ ${#ASH_FILES[@]} -gt 0 ] && while IFS= read -r _l; do [ -n "$_l" ] && err "shellcheck: $_l"; done \
        < <(shellcheck -s sh -S error -f gcc "${ASH_FILES[@]}" 2>&1)
else
    err "нет shellcheck: скрипты не проверены"
fi

while IFS= read -r _f; do
    _o=$(python3 -I -c 'import json, sys; json.load(open(sys.argv[1], encoding="utf-8"))' "$_f" 2>&1) ||
        err "$_f: JSON не разбирается: $(printf '%s\n' "$_o" | tail -n 1)"
done < <(find files -type f -name '*.json' | sort)

# Таблица «Папка | Репозиторий | Коммит | Дата» из patches/README.md:
# <папка> <владелец/репозиторий> <ветка или -> <коммит или ->
awk -F'|' '$2 ~ /^ `(feeds|packages|src)\/[^`]+\/` *$/ {
    d = $2; gsub(/[ `]/, "", d); sub(/\/$/, "", d)
    r = $3; sub(/^ *\[/, "", r); sub(/\].*/, "", r)
    b = "-"; if (match($3, /ветка `[^`]+`/)) { b = substr($3, RSTART, RLENGTH); sub(/^ветка `/, "", b); sub(/`$/, "", b) }
    c = "-"; if (match($4, /commit\/[0-9a-f]+/)) c = substr($4, RSTART + 7, RLENGTH - 7)
    print d, r, b, c
}' patches/README.md > "$WORK/map.txt"

SERIES=()
_total=0
for _dir in patches/feeds/*/ patches/packages/*/ patches/src/*/; do
    [ -d "$_dir" ] || continue
    _s=${_dir#patches/}; _s=${_s%/}
    _n=0
    for _p in "$_dir"*.patch; do
        [ -f "$_p" ] || continue
        _n=$((_n + 1)); _pn=$(basename "$_p" .patch)
        _nd=$(grep -c '^diff --git ' "$_p"); _ni=$(grep -cE '^index [0-9a-f]+\.\.[0-9a-f]+' "$_p")
        [ "$_nd" -gt 0 ] || err "$_s/$_pn: в патче нет ни одного diff"
        [ "$_nd" = "$_ni" ] || err "$_s/$_pn: строка index есть в $_ni из $_nd diff (по ней сверяется код)"
        for _req in $(sed -n '/^diff --git /q; s/\r$//; s/^Requires:[[:space:]]*//p' "$_p"); do
            if [ ! -f "$_dir$_req.patch" ]; then
                err "$_s/$_pn: Requires: $_req — такого патча в серии нет"
            elif [[ ! "$_req" < "$_pn" ]]; then
                err "$_s/$_pn: Requires: $_req — он идёт позже по порядку применения"
            fi
        done
    done
    [ "$_n" -gt 0 ] || continue
    _total=$((_total + _n))
    SERIES+=("$_s")
    _base=$(head -n 1 "${_dir}BASE" 2>/dev/null | tr -d '\r')
    if ! [[ "$_base" =~ ^[0-9a-f]{40}$ ]]; then
        err "$_s: первая строка BASE — не полный хеш коммита автора"
    fi
    _row=$(awk -v d="$_s" '$1 == d' "$WORK/map.txt")
    if [ -z "$_row" ]; then
        err "$_s: нет строки в таблице репозиториев patches/README.md"
    elif [ "$(echo "$_row" | awk '{ print $4 }')" != "$_base" ]; then
        err "$_s: коммит в таблице patches/README.md не тот, что в BASE"
    fi
    _hn=$(grep -E "^### .* — \`$_s/\` \([0-9]+\)\$" patches/README.md | sed -E 's/.*\(([0-9]+)\)$/\1/')
    [ "$_hn" = "$_n" ] || warn "$_s: в заголовке раздела patches/README.md патчей ${_hn:-не указано}, в папке $_n"
done
while read -r _s _r _b _c; do
    [ -d "patches/$_s" ] || warn "patches/README.md: в таблице есть $_s, а папки patches/$_s нет"
done < "$WORK/map.txt"
# Без диапазонов вроде [а-я]: в локали C.UTF-8 раннера grep их не принимает.
_tl=$(grep -m1 -oE 'Всего [0-9]+ патч[^ ]* для [0-9]+ пакет' patches/README.md)
_tn=$(echo "$_tl" | awk '{ print $2 }'); _tp=$(echo "$_tl" | awk '{ print $5 }')
if [ "$_tn" != "$_total" ] || [ "$_tp" != "${#SERIES[@]}" ]; then
    warn "patches/README.md: «Всего ${_tn:-?} … для ${_tp:-?} пакетов», в папках — $_total патчей для ${#SERIES[@]}"
fi

#=================================================
echo ">>> 2. Серии патчей и код авторов"
#=================================================
# Что значит для сборки патч, который не ложится на последний код автора
# (как сборка выбирает коммит — см. docs/wrt-builder-reference.html).
impact() {
    case "$1" in
        feeds/bandix|feeds/bandixplus|feeds/luciappbandix|feeds/luciappbandixplus)
            echo "сборки с apply_patches берут коммит из BASE и не затронуты" ;;
        feeds/podkop|feeds/netshift|feeds/tachyon|feeds/tachyon2|feeds/forkop|feeds/forkopmod|feeds/passwall2|feeds/luciappxray|packages/luci-app-homeproxy|packages/luci-app-re-homeproxy)
            echo "сборки с use_base_commit берут коммит из BASE и не затронуты; без этой галочки патч не применится" ;;
        src/youtubeUnblock)
            echo "сборка берёт последний код автора: патч будет пропущен" ;;
        packages/luci-*)
            echo "пакет из фида LuCI: патч не применится, в сборке будет версия автора" ;;
        *)
            echo "сборка берёт последний код автора: патч не применится (при расхождении и stop_outdated_patches сборка остановится)" ;;
    esac
}

# Фид отключён в сборке (строка bandix_feed в sh/WRT-part1.sh закомментирована):
# его серия хранится на будущее, с кодом автора не сверяется.
feed_off() { grep -qE "^[[:space:]]*#[[:space:]]*bandix_feed ${1#feeds/} " sh/WRT-part1.sh; }

# Папка пакета в репозитории автора (у фида LuCI — подкаталог).
subdir() {
    case "$1:$2" in
        packages/luci-theme-*:openwrt/luci) echo "themes/${1#packages/}" ;;
        packages/luci-base:openwrt/luci) echo "modules/luci-base" ;;
        packages/*:openwrt/luci) echo "applications/${1#packages/}" ;;
        *) echo "" ;;
    esac
}

# Сверка с «хешем до» в сборке: фиды, клонированные пакеты, youtubeUnblock.
# Пакеты из фида LuCI собираются без неё (part3).
drift_on() {
    case "$1" in
        packages/luci-app-homeproxy|packages/luci-app-re-homeproxy) return 0 ;;
        packages/*) return 1 ;;
        *) return 0 ;;
    esac
}

# ucode из OpenWrt 25.12: два последних выпуска и ветка (на роутере может быть
# любая из них, старая строже), с патчами пакета OpenWrt — как в прошивке.
# Сборки — в UCODE_CACHE, каталог «коммит ucode-хеш патчей».
UC_BR=openwrt-25.12
UCODE_CACHE=${UCODE_CACHE:-$HOME/.cache/check-ucode}
UCV=()          # «каталог|подпись»
: > "$WORK/ucode.md"
ucode_patches() { # каталог-патчей исходники
    local _p
    for _p in "$1"/*.patch; do
        [ -e "$_p" ] || continue
        patch -d "$2" -p1 -s -f < "$_p" >/dev/null 2>&1 || return 1
    done
}
ucode_build() { # адрес коммит каталог-патчей каталог
    local _src=$WORK/ucode-src
    rm -rf "$_src" "$4"
    retry git clone -q --filter=blob:none --no-checkout "$1" "$_src" 2>/dev/null &&
        git -C "$_src" checkout -q --detach "$2" 2>/dev/null &&
        ucode_patches "$3" "$_src" &&
        cmake -S "$_src" -B "$_src/build" -DCMAKE_INSTALL_PREFIX="$4" -DCMAKE_BUILD_TYPE=Release \
            -DUBUS_SUPPORT=OFF -DUCI_SUPPORT=OFF -DULOOP_SUPPORT=OFF -DRTNL_SUPPORT=OFF \
            -DNL80211_SUPPORT=OFF -DDIGEST_SUPPORT=OFF >/dev/null 2>&1 &&
        make -C "$_src/build" -j"$(nproc)" >/dev/null 2>&1 &&
        make -C "$_src/build" install >/dev/null 2>&1 && [ -x "$4/bin/ucode" ]
    local _r=$?
    rm -rf "$_src"
    [ "$_r" = 0 ] || rm -rf "$4"
    return "$_r"
}
ucode_prepare() {
    local _ref _o _mk _url _sha _key _lbl _d _keep=" " _order=() _u _n=0
    declare -A _lbls=() _urls=() _shas=() _pdir=()
    if ! have cmake || ! [ -e /usr/include/json-c/json.h ]; then
        warn "ucode: нет cmake или libjson-c-dev — компиляция файлов ucode пропущена"
        return
    fi
    for _ref in $(retry git ls-remote --tags --refs https://github.com/openwrt/openwrt.git "v${UC_BR#openwrt-}.*" 2>/dev/null |
                  sed -n 's|.*refs/tags/||p' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 2) "$UC_BR"; do
        _lbl=${_ref#v}; [ "$_ref" = "$UC_BR" ] && _lbl="ветка $UC_BR"
        # Пакет ucode из OpenWrt: Makefile и patches/
        _n=$((_n + 1)); _o=$WORK/owrt-$_n
        if ! retry git clone -q --depth 1 --filter=blob:none --sparse -b "$_ref" https://github.com/openwrt/openwrt.git "$_o" 2>/dev/null ||
           ! git -C "$_o" sparse-checkout set package/utils/ucode 2>/dev/null ||
           ! _mk=$(cat "$_o/package/utils/ucode/Makefile" 2>/dev/null); then
            warn "ucode: не удалось получить пакет ucode из OpenWrt ($_lbl) — эта версия не проверена"
            continue
        fi
        _url=$(sed -n 's/^PKG_SOURCE_URL[:?]*=[[:space:]]*//p' <<< "$_mk" | head -n 1)
        _sha=$(sed -n 's/^PKG_SOURCE_VERSION[:?]*=[[:space:]]*//p' <<< "$_mk" | head -n 1)
        [[ "$_sha" =~ ^[0-9a-f]{40}$ && "$_url" == https://* ]] || continue
        _key=$_sha-$(cat "$_o"/package/utils/ucode/patches/*.patch 2>/dev/null | sha1sum | cut -c1-8)
        if [ -z "${_lbls[$_key]:-}" ]; then
            _order+=("$_key"); _urls[$_key]=$_url; _shas[$_key]=$_sha
            _pdir[$_key]=$_o/package/utils/ucode/patches
        fi
        _lbls[$_key]="${_lbls[$_key]:+${_lbls[$_key]}, }$_lbl"
    done
    mkdir -p "$UCODE_CACHE"
    for _key in "${_order[@]}"; do
        _d=$UCODE_CACHE/$_key; _keep="$_keep$_key "; _sha=${_shas[$_key]}
        if [ -x "$_d/bin/ucode" ] || ucode_build "${_urls[$_key]}" "$_sha" "${_pdir[$_key]}" "$_d"; then
            UCV+=("$_d|${_lbls[$_key]}")
            # shellcheck disable=SC2016  # обратные кавычки — разметка Markdown
            printf -- '- %s: [`%s`](%s/commit/%s) с патчами OpenWrt (%s)\n' "${_lbls[$_key]}" "${_sha:0:7}" \
                "${_urls[$_key]%.git}" "$_sha" "$(find "${_pdir[$_key]}" -name '*.patch' 2>/dev/null | wc -l)" >> "$WORK/ucode.md"
        else
            warn "ucode ${_lbls[$_key]}: не собрался — этой версией файлы ucode не проверены"
        fi
    done
    # Прежние сборки, которые больше не нужны
    for _d in "$UCODE_CACHE"/*; do
        _u=${_d##*/}
        [[ -d "$_d" && "$_u" =~ ^[0-9a-f]{40}(-[0-9a-f]{8})?$ && "$_keep" != *" $_u "* ]] && rm -rf "$_d"
    done
}
ucode_prepare

# jsmin из фида LuCI той же ветки: им сборка сжимает файлы JavaScript
JSMIN=
jsmin_prepare() {
    local _l=$WORK/luci-jsmin _d=modules/luci-base/src
    if ! have node || ! have cc; then
        warn "JavaScript: нет node или cc — проверка файлов после сжатия пропущена"
        return
    fi
    if retry git clone -q --depth 1 --filter=blob:none --sparse -b "$UC_BR" https://github.com/openwrt/luci.git "$_l" 2>/dev/null &&
       git -C "$_l" sparse-checkout set "$_d" 2>/dev/null &&
       cc -O2 -w -o "$WORK/jsmin" "$_l/$_d/jsmin.c" 2>/dev/null; then
        JSMIN=$WORK/jsmin
        node --expose-internals -e "require('internal/deps/acorn/acorn/dist/acorn')" 2>/dev/null ||
            warn "JavaScript: в node нет acorn — после сжатия проверено только, что файлы читаются (sh/js-check.sh)"
    else
        warn "JavaScript: не удалось собрать jsmin из фида LuCI — проверка файлов после сжатия пропущена"
    fi
    rm -rf "$_l"
}
jsmin_prepare

# Файлы ucode из files/ (попадают в образ как есть)
_ucf=()
while IFS= read -r _f; do _ucf+=("${_f#files/}"); done < <(find files -type f \( -name '*.uc' -o -path '*/rpcd/ucode/*' \) | sort)
[ ${#_ucf[@]} -gt 0 ] && for _v in "${UCV[@]}"; do
    while IFS= read -r _l; do
        [ -n "$_l" ] && err "files/: не компилируется ucode ${_v#*|} — $_l"
    done < <(bash "$ROOT/sh/ucode-check.sh" "${_v%%|*}" "$ROOT/files" "${_ucf[@]}")
done

for _s in "${SERIES[@]}"; do
    _dir=patches/$_s/
    read -r _ _repo _br _ < <(awk -v d="$_s" '$1 == d' "$WORK/map.txt")
    _base=$(head -n 1 "${_dir}BASE" 2>/dev/null | tr -d '\r')
    # Без строки в таблице или без коммита в BASE — ошибка уже записана выше.
    if [ -z "${_repo:-}" ] || ! [[ "$_base" =~ ^[0-9a-f]{40}$ ]]; then continue; fi
    if feed_off "$_s"; then
        echo "  $_s: фид отключён в сборке, серия не проверяется"
        # shellcheck disable=SC2016  # обратные кавычки — разметка Markdown
        printf '| `%s` | [%s](https://github.com/%s) | `%s` | — | отключён в сборке |\n' \
            "$_s" "$_repo" "$_repo" "${_base:0:7}" >> "$WORK/series.md"
        continue
    fi
    _url="https://github.com/$_repo.git"
    _sub=$(subdir "$_s" "$_repo")
    if ! _ls=$(retry git ls-remote --symref "$_url" HEAD 2>/dev/null); then
        err "$_s: репозиторий $_repo недоступен"
        continue
    fi
    [ "$_br" = "-" ] && _br=$(echo "$_ls" | awk '/^ref:/ { sub(/^refs\/heads\//, "", $2); print $2; exit }')
    if [ -z "$_br" ] || [ -z "$(retry git ls-remote --heads "$_url" "refs/heads/$_br" 2>/dev/null)" ]; then
        err "$_s: у $_repo нет ветки ${_br:-по умолчанию}"
        continue
    fi
    echo "  $_s: $_repo, ветка $_br, BASE ${_base:0:7}"
    # Без файлов (--filter=blob:none): нужные сборке файлы — ниже, sparse-checkout.
    _g=$WORK/up/${_s//\//_}
    if ! git init -q "$_g" || ! git -C "$_g" remote add origin "$_url"; then exit 2; fi
    if ! retry git -C "$_g" fetch -q --no-tags --depth=1 --filter=blob:none origin "$_base" 2>/dev/null; then
        err "$_s: коммита ${_base:0:7} из BASE у $_repo нет"
        rm -rf "$_g"
        continue
    fi
    # Ветка с даты BASE (два дня запаса): по ней — число новых коммитов.
    _since=$(date -u -d "@$(( $(git -C "$_g" log -1 --format=%ct "$_base") - 172800 ))" +%Y-%m-%dT%H:%M:%SZ)
    retry git -C "$_g" fetch -q --no-tags --filter=blob:none --shallow-since="$_since" origin "+refs/heads/$_br:refs/remotes/origin/$_br" 2>/dev/null ||
        retry git -C "$_g" fetch -q --no-tags --depth=1 --filter=blob:none origin "+refs/heads/$_br:refs/remotes/origin/$_br" 2>/dev/null
    if ! _head=$(git -C "$_g" rev-parse -q --verify "refs/remotes/origin/$_br^{commit}"); then
        err "$_s: не удалось получить ветку $_br у $_repo"
        rm -rf "$_g"
        continue
    fi
    if git -C "$_g" merge-base --is-ancestor "$_base" "$_head" 2>/dev/null; then
        _new=$(git -C "$_g" rev-list --count "$_base..$_head" ${_sub:+-- "$_sub"})
    else
        _new="—"
        warn "$_s: коммита из BASE нет в истории ветки $_br у $_repo (сборка с BASE найдёт его, только пока он есть в репозитории)"
    fi

    # Только файлы патчей (и новые, и из «Supersedes:»): сборка смотрит лишь их.
    for _p in "$_dir"*.patch; do
        sed 's/\r$//' "$_p" > "$WORK/p.$(basename "$_p")"
    done
    for _p in "$WORK"/p.*.patch; do
        awk '/^--- a\// || /^\+\+\+ b\// { p = $2; sub(/^[ab]\//, "", p); print p }' "$_p"
        sed -n '/^diff --git /q; s/^Supersedes:[[:space:]]*\([^[:space:]]*\).*/\1/p' "$_p"
    done | sort -u | sed "s|^|/${_sub:+$_sub/}|" > "$WORK/paths"
    git -C "$_g" sparse-checkout set --no-cone --stdin < "$WORK/paths" 2>/dev/null
    _pkg=$_g${_sub:+/$_sub}

    # --- коммит из BASE: серия ложится точно ---
    _bres=ok
    if ! git -C "$_g" checkout -q -f --detach "$_base" 2>/dev/null; then
        _bres="не удалось получить файлы коммита"
    else
        for _p in "$WORK"/p.*.patch; do
            _pn=$(basename "$_p" .patch); _pn=${_pn#p.}
            _d=$(patch_drift "$_p" "$_pkg")
            if [ -n "$_d" ]; then
                _bres="$_pn: «хеш до» не совпадает: $(printf '%s\n' "$_d" | paste -sd, - | sed 's/,/, /g')"
                break
            fi
            if ! _o=$(git -C "$_g" apply ${_sub:+--directory="$_sub"} "$_p" 2>&1); then
                _bres="$_pn: не ложится ($(printf '%s\n' "$_o" | head -n 1))"
                break
            fi
        done
    fi
    [ "$_bres" = ok ] || err "$_s: на коммите из BASE ${_base:0:7} — $_bres"

    # --- файлы ucode после серии на BASE: компилируются ucode OpenWrt 25.12 ---
    if [ "$_bres" = ok ] && [ ${#UCV[@]} -gt 0 ]; then
        _ucf=()
        while IFS= read -r _f; do
            case "/$_f" in
                *.uc|*.ut|*.mjs|*/rpcd/ucode/*) _ucf+=("$_f") ;;
                *) [ -f "$_pkg/$_f" ] && head -n 1 "$_pkg/$_f" | grep -q '^#!/usr/bin/ucode' && _ucf+=("$_f") ;;
            esac
        done < <(sed "s|^/||; s|^${_sub:+$_sub/}||" "$WORK/paths")
        if [ ${#_ucf[@]} -gt 0 ]; then
            for _v in "${UCV[@]}"; do
                while IFS= read -r _l; do
                    [ -n "$_l" ] && err "$_s: не компилируется ucode ${_v#*|} — $_l"
                done < <(bash "$ROOT/sh/ucode-check.sh" "${_v%%|*}" "$_pkg" "${_ucf[@]}")
            done
        fi
    fi

    # --- файлы JavaScript после серии на BASE: сжатие в сборке их не портит ---
    if [ "$_bres" = ok ] && [ -n "$JSMIN" ]; then
        _jsf=()
        while IFS= read -r _f; do
            case "/$_f" in */htdocs/*.js) _jsf+=("$_f") ;; esac
        done < <(sed "s|^/||; s|^${_sub:+$_sub/}||" "$WORK/paths")
        [ ${#_jsf[@]} -gt 0 ] && while IFS= read -r _l; do
            [ -n "$_l" ] && err "$_s: JavaScript — $_l"
        done < <(bash "$ROOT/sh/js-check.sh" "$JSMIN" "$_pkg" "${_jsf[@]}")
    fi

    # --- последний коммит ветки: как сделала бы сборка ---
    git -C "$_g" checkout -q -f --detach "$_head" 2>/dev/null && git -C "$_g" clean -q -fdx 2>/dev/null
    _ok=" "; _skipf=""; _bad=(); _applied=0; _present=0; _cnt=0
    for _p in "$WORK"/p.*.patch; do
        _pn=$(basename "$_p" .patch); _pn=${_pn#p.}
        _cnt=$((_cnt + 1)); _why=""
        if patch -p1 -d "$_pkg" -R -F 0 -f -s --dry-run < "$_p" >/dev/null 2>&1; then
            _ok="$_ok$_pn "; _present=$((_present + 1))
            continue
        fi
        for _req in $(sed -n '/^diff --git /q; s/^Requires:[[:space:]]*//p' "$_p"); do
            case "$_ok" in *" $_req "*) ;; *) _why="${_why:-нужен }$_req " ;; esac
        done
        if [ -z "$_why" ]; then
            _sup=$(patch_superseded "$_p" "$_pkg" | paste -sd, - | sed 's/,/, /g')
            [ -n "$_sup" ] && _why="у автора новая версия $_sup"
        fi
        if [ -z "$_why" ] && drift_on "$_s"; then
            _d=$(patch_drift "$_p" "$_pkg" "$_skipf")
            if [ -n "$_d" ]; then
                _why="у автора изменились $(printf '%s\n' "$_d" | paste -sd, - | sed 's/,/, /g')"
                _skipf="$_skipf$(patch_files "$_p")
"
            fi
        fi
        if [ -z "$_why" ]; then
            if patch -p1 -d "$_pkg" -F 0 -f -s --no-backup-if-mismatch < "$_p" >/dev/null 2>&1; then
                _ok="$_ok$_pn "; _applied=$((_applied + 1))
                continue
            fi
            _why="не ложится"
        fi
        _bad+=("$_pn (${_why% })")
    done
    rm -f "$WORK"/p.*.patch

    if [ ${#_bad[@]} -eq 0 ]; then
        _state="ложится: $_cnt"
        [ "$_present" -gt 0 ] && _state="$_state (уже у автора: $_present)"
    else
        _state="не лягут ${#_bad[@]} из $_cnt"
        warn "$_s: на последнем коммите ветки $_br у $_repo не лягут ${#_bad[@]} из $_cnt — $(printf '%s; ' "${_bad[@]}" | sed 's/; $//'). $(impact "$_s")"
    fi
    # shellcheck disable=SC2016  # обратные кавычки — разметка Markdown
    printf '| `%s` | [%s](https://github.com/%s), `%s` | [`%s`](https://github.com/%s/commit/%s) | %s | %s |\n' \
        "$_s" "$_repo" "$_repo" "$_br" "${_base:0:7}" "$_repo" "$_base" "$_new" "$_state" >> "$WORK/series.md"
    rm -rf "$_g"
done

#=================================================
# Отчёт
#=================================================
NE=$(grep -c . "$OUT/errors.txt"); NW=$(grep -c . "$OUT/warnings.txt")
{
    echo "## Проверка репозитория"
    echo
    echo "Ошибок: $NE, предупреждений: $NW."
    if [ "$NE" -gt 0 ]; then echo; echo "### Ошибки"; echo; sed 's/^/- /' "$OUT/errors.txt"; fi
    if [ "$NW" -gt 0 ]; then echo; echo "### Предупреждения"; echo; sed 's/^/- /' "$OUT/warnings.txt"; fi
    echo
    echo "### Серии патчей и код авторов"
    echo
    echo "Новых коммитов — после BASE в ветке (у пакетов фида LuCI — в папке пакета). Последний коммит — что сделала бы с серией сборка на нём."
    echo
    echo "| Серия | Репозиторий, ветка | BASE | Новых коммитов | Последний коммит |"
    echo "|---|---|---|---|---|"
    cat "$WORK/series.md"
    if [ -s "$WORK/ucode.md" ]; then
        echo
        echo "Файлы ucode из патчей (после серии на BASE) скомпилированы ucode из OpenWrt:"
        echo
        cat "$WORK/ucode.md"
    fi
} > "$OUT/summary.md"
echo ">>> Ошибок: $NE, предупреждений: $NW"
[ "$NE" -eq 0 ]
