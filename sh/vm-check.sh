#!/bin/bash
#=================================================
# Проверка на запущенном роутере: workflow Check.yml или локально:
# sh/vm-check.sh [каталог отчёта]. Права root не нужны.
#
# 1. Официальный образ OpenWrt x86/64 последнего выпуска ветки 25.12
#    запускается в QEMU (с KVM, если /dev/kvm доступен, иначе медленнее).
# 2. В него ставятся пакеты LuCI из репозитория OpenWrt, поверх — пакеты с
#    патчами этого репозитория (коммит из BASE, вся серия, JavaScript сжат
#    jsmin, перевод собран — как в сборке), ядро sing-box-extended и files/.
# 3. Перезагрузка: проходят uci-defaults и zz1, как после прошивки.
# 4. sh/vm-check-router.sh на роутере: homeproxy запускается с пробными
#    настройками, клиент LAN открывает страницу, DNS отвечает и блокирует,
#    после остановки всё возвращается.
# 5. sh/vm-check.js: каждая страница меню LuCI открывается в браузере,
#    переключаются вкладки и открываются окна «Изменить».
#
# Состав — как у варианта homeproxy; железо (порты, процессор, флеш) и
# остальные варианты так не проверить. Ошибки и предупреждения дописываются
# в errors.txt и warnings.txt каталога отчёта, итог — в summary.md (их
# начинает sh/check-repo.sh). Код 1, если есть ошибки.
# Нужны: qemu-system-x86_64, resize2fs, e2fsck, ssh, python3, node, cc, jq,
# Playwright (playwright или playwright-core) и Chrome или Chromium.
# VM_KEEP=1 — оставить роутер включённым после проверки.
#=================================================
set -u
export GIT_TERMINAL_PROMPT=0

ROOT=$(cd "$(dirname "$0")/.." && pwd) || exit 2
OUT=${1:-$ROOT/check-out}
mkdir -p "$OUT/vm" && OUT=$(cd "$OUT" && pwd) || exit 2
CACHE=${VM_CACHE:-$HOME/.cache/vm-check}
mkdir -p "$CACHE" || exit 2
W=$(mktemp -d) || exit 2
: >> "$OUT/errors.txt"; : >> "$OUT/warnings.txt"
BR=openwrt-25.12
MIRROR=https://downloads.openwrt.org
SSH_PORT=${VM_SSH_PORT:-2322}; WEB_PORT=${VM_WEB_PORT:-8322}; REL_PORT=${VM_RELAY_PORT:-8323}
cd "$ROOT" || exit 2

# Серия патчей, папка пакета в репозитории автора. Порядок — как установка.
PKGS='packages/luci-base modules/luci-base
packages/luci-theme-bootstrap themes/luci-theme-bootstrap
packages/luci-app-commands applications/luci-app-commands
packages/luci-app-filemanager applications/luci-app-filemanager
packages/luci-app-homeproxy .
feeds/internetdetector internet-detector
feeds/internetdetector luci-app-internet-detector'
# Пакеты из репозитория OpenWrt: LuCI, то, что нужно homeproxy, zz1 и самой проверке.
APKS='luci luci-compat luci-app-commands luci-app-filemanager luci-app-sqm
 luci-i18n-base-ru luci-i18n-firewall-ru luci-i18n-package-manager-ru sing-box-tiny curl
 kmod-nft-tproxy kmod-tun kmod-sched-cake kmod-sched-ctinfo kmod-veth ip-full tc-full
 ucode-mod-digest lua luaposix libuci-lua'

NE=0; NW=0; LIST=
annot() { local _s=${1//'%'/%25}; printf '%s' "${_s//$'\n'/%0A}"; }
err()  { NE=$((NE + 1)); LIST="$LIST- ❌ $*
"; printf 'роутер: %s\n' "$*" >> "$OUT/errors.txt";   printf '::error::роутер: %s\n' "$(annot "$*")"; }
warn() { NW=$((NW + 1)); LIST="$LIST- ⚠️ $*
"; printf 'роутер: %s\n' "$*" >> "$OUT/warnings.txt"; printf '::warning::роутер: %s\n' "$(annot "$*")"; }
say()  { printf '>>> [%3d с] %s\n' "$SECONDS" "$*"; }
retry() { local _i; for _i in 1 2 3; do "$@" && return 0; [ "$_i" = 3 ] || sleep 5; done; return 1; }

VM_PID=; REL_PID=
finish() {
    if [ -n "${VM_KEEP:-}" ]; then
        say "Роутер оставлен включённым: http://127.0.0.1:$WEB_PORT, ssh -p $SSH_PORT root@127.0.0.1; файлы — $W, процессы — $VM_PID $REL_PID"
        return
    fi
    [ -n "$VM_PID" ] && kill "$VM_PID" 2>/dev/null
    [ -n "$REL_PID" ] && kill "$REL_PID" 2>/dev/null
    rm -rf "$W"
}
trap finish EXIT
: > "$W/table"
report() {
    {
        echo
        echo "### Виртуальный роутер"
        echo
        if [ -s "$W/head" ]; then cat "$W/head"; echo; fi
        echo "Ошибок: $NE, предупреждений: $NW, время: $SECONDS с."
        if [ -n "$LIST" ]; then echo; printf '%s' "$LIST"; fi
        if [ -s "$W/table" ]; then echo; echo "| Проверка | Итог |"; echo "|---|---|"; cat "$W/table"; fi
    } >> "$OUT/summary.md"
    say "Ошибок: $NE, предупреждений: $NW"
    [ "$NE" -eq 0 ]; exit
}
# Дальше проверять нечего: роутер не готов.
fail() { err "$*"; echo "| Роутер готов к проверке | ❌ $* |" >> "$W/table"; report; }
row() { printf '| %s | %s |\n' "$1" "$2" >> "$W/table"; }

for _c in qemu-system-x86_64 resize2fs e2fsck ssh python3 node cc jq; do
    command -v "$_c" >/dev/null || fail "нет программы $_c"
done

#=================================================
say "1. Образ OpenWrt и ядро sing-box"
#=================================================
VER=$(retry git ls-remote --tags --refs https://github.com/openwrt/openwrt.git "v${BR#openwrt-}.*" 2>/dev/null |
      sed -n 's|.*refs/tags/v||p' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 2 | sort -rV)
SUMS=$W/sums; REL=
# Тег появляется раньше образов: тогда берётся предыдущий выпуск.
for _v in $VER; do
    if retry curl -fsS --max-time 60 -o "$SUMS" "$MIRROR/releases/$_v/targets/x86/64/sha256sums" 2>/dev/null; then REL=$_v; break; fi
done
[ -n "$REL" ] || fail "не удалось получить список файлов выпуска OpenWrt"
get_image() { # имя -> путь в кеше; сумма — из sha256sums выпуска
    local _s _f=$CACHE/$1
    _s=$(awk -v n="*$1" '$2 == n { print $1 }' "$SUMS")
    [ -n "$_s" ] || return 1
    if ! echo "$_s  $_f" | sha256sum -c --status 2>/dev/null; then
        retry curl -fsS --max-time 300 -o "$_f" "$MIRROR/releases/$REL/targets/x86/64/$1" || return 1
        echo "$_s  $_f" | sha256sum -c --status || { rm -f "$_f"; return 1; }
    fi
}
KERNEL=openwrt-$REL-x86-64-generic-kernel.bin
ROOTFS=openwrt-$REL-x86-64-generic-ext4-rootfs.img.gz
get_image "$KERNEL" && get_image "$ROOTFS" || fail "образ OpenWrt $REL не скачан или сумма не совпала"

# Ядро — та же сборка, что ставит workflow (sb=extended), для x86/64.
SB_REPO=shtorm-7/sing-box-extended
SB_TAG=$(retry git ls-remote --tags --refs "https://github.com/$SB_REPO.git" 2>/dev/null | sed 's|.*refs/tags/||' |
         grep -E '^v[0-9]+\.[0-9]+\.[0-9]+-extended-[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1)
SB_ASSET=sing-box-${SB_TAG#v}-linux-amd64.tar.gz
if [ -n "$SB_TAG" ] && { [ -s "$CACHE/$SB_ASSET" ] ||
     retry curl -fsSL --max-time 300 -o "$CACHE/$SB_ASSET" "https://github.com/$SB_REPO/releases/download/$SB_TAG/$SB_ASSET"; } &&
   bash sh/verify-sha256.sh "$CACHE/$SB_ASSET" "$SB_REPO" "$SB_TAG" "$SB_ASSET" >"$W/sha.log" 2>&1 &&
   mkdir "$W/sb" && tar -xzf "$CACHE/$SB_ASSET" -C "$W/sb"; then
    SB=$(find "$W/sb" -type f -name sing-box | head -n 1)
else
    rm -f "$CACHE/$SB_ASSET"
    SB=
fi
[ -n "$SB" ] || { SB_TAG="из репозитория OpenWrt"; warn "sing-box-extended для x86/64 не получен, проверка с sing-box из репозитория OpenWrt"; }
# Прежние выпуски в кеше не нужны
find "$CACHE" -maxdepth 1 -type f ! -name "$KERNEL" ! -name "$ROOTFS" ! -name "$SB_ASSET" -delete
echo "OpenWrt $REL, sing-box ${SB_TAG#v}" > "$W/head"

#=================================================
say "2. Пакеты с патчами"
#=================================================
# jsmin и po2lmo из фида LuCI (коммит серии luci-base)
_lb=$(head -n 1 patches/packages/luci-base/BASE | tr -d '\r')
src_fetch() { # репозиторий коммит каталог путь...
    local _u=https://github.com/$1.git _c=$2 _d=$3; shift 3
    git init -q "$_d" && git -C "$_d" remote add origin "$_u" &&
        retry git -C "$_d" fetch -q --no-tags --depth=1 --filter=blob:none origin "$_c" 2>/dev/null &&
        { [ "$1" = . ] || git -C "$_d" sparse-checkout set --no-cone "$@"; } &&
        retry git -C "$_d" checkout -q --detach "$_c" 2>/dev/null
}
if ! src_fetch openwrt/luci "$_lb" "$W/tools" /modules/luci-base/src/ ||
   ! make -s -C "$W/tools/modules/luci-base/src" CC=cc CFLAGS="-O2 -w" jsmin po2lmo >"$W/tools.log" 2>&1; then
    tail -n 5 "$W/tools.log" 2>/dev/null
    fail "не собрались jsmin и po2lmo из luci-base"
fi
TOOLS=$W/tools/modules/luci-base/src

mkdir -p "$W/tree"
DEPS=
while read -r _s _sub; do
    _repo=$(awk -F'|' -v d="\`$_s/\`" 'index($2, d) { r = $3; sub(/^ *\[/, "", r); sub(/\].*/, "", r); print r; exit }' patches/README.md)
    _base=$(head -n 1 "patches/$_s/BASE" | tr -d '\r')
    _g=$W/src/${_s//\//_}; _n=${_s##*/}
    if [ ! -d "$_g" ]; then
        if [ "$_repo" = openwrt/luci ]; then _paths=("/$_sub/"); _ap=(--directory="$_sub"); else _paths=(.); _ap=(); fi
        if ! src_fetch "$_repo" "$_base" "$_g" "${_paths[@]}"; then err "$_n: исходники не получены, пакет не проверен"; rm -rf "$_g"; continue; fi
        for _p in patches/"$_s"/*.patch; do
            sed 's/\r$//' "$_p" | git -C "$_g" apply "${_ap[@]}" 2>"$W/apply.log" ||
                { err "$_n: $(basename "$_p") не ложится на коммит из BASE"; break; }
        done
    fi
    _d=$_g/$_sub; _t=$W/tree
    [ -d "$_d" ] || continue
    # Как luci.mk; у пакета без него (internet-detector) файлы лежат в files/
    [ -d "$_d/root" ] && cp -a "$_d/root/." "$_t/"
    [ -d "$_d/files" ] && cp -a "$_d/files/." "$_t/"
    [ -d "$_d/ucode" ] && mkdir -p "$_t/usr/share/ucode/luci" && cp -a "$_d/ucode/." "$_t/usr/share/ucode/luci/"
    [ -d "$_d/luasrc" ] && mkdir -p "$_t/usr/lib/lua/luci" && cp -a "$_d/luasrc/." "$_t/usr/lib/lua/luci/"
    [ -d "$_d/htdocs" ] && mkdir -p "$_t/www" && cp -a "$_d/htdocs/." "$_t/www/"
    for _po in "$_d"/po/ru/*.po; do
        [ -f "$_po" ] || continue
        mkdir -p "$_t/usr/lib/lua/luci/i18n"
        "$TOOLS/po2lmo" "$_po" "$_t/usr/lib/lua/luci/i18n/$(basename "$_po" .po).ru.lmo"
    done
    # Зависимости пакета, кроме условных и ядра sing-box (оно своё)
    DEPS="$DEPS $(sed -e ':a' -e '/\\$/{N;s/\\\n//;ba' -e '}' "$_d/Makefile" 2>/dev/null |
        sed -nE 's/^[[:space:]]*(LUCI_DEPENDS|DEPENDS):=//p' | tr -s ' \t' '\n' | sed -nE 's/^\+([a-z0-9][a-zA-Z0-9._-]*)$/\1/p' |
        grep -vxE 'sing-box|luci-.*|internet-detector')"
done <<< "$PKGS"
find "$W/tree/www" -name '*.js' | while IFS= read -r _f; do
    if "$TOOLS/jsmin" < "$_f" > "$_f.o" 2>/dev/null; then mv "$_f.o" "$_f"; else rm -f "$_f.o"; fi
done
# Файлы образа: files/ и метки, которые пишет сборка
cp -a files/. "$W/tree/" && rm -f "$W/tree/README.md" "$W/tree/root/apps/README.md"
echo homeproxy > "$W/tree/etc/build_variant"
date +%Y-%m-%d > "$W/tree/etc/build_date"
date -u +%s > "$W/tree/etc/build_time"
git rev-parse HEAD > "$W/tree/etc/build_commit"
if [ -n "$SB" ]; then mkdir -p "$W/tree/usr/bin" && install -m 755 "$SB" "$W/tree/usr/bin/sing-box"; fi
chmod 755 "$W/tree"/etc/init.d/* "$W/tree"/etc/uci-defaults/*
tar -C "$W/tree" --owner=0 --group=0 --numeric-owner -czf "$W/tree.tgz" .

#=================================================
say "3. Запуск роутера"
#=================================================
gunzip -c "$CACHE/$ROOTFS" > "$W/vm.img" 2>/dev/null
truncate -s 1G "$W/vm.img" && { e2fsck -fy "$W/vm.img"; resize2fs "$W/vm.img"; } >"$W/fs.log" 2>&1 || fail "образ не подготовлен (resize2fs)"
if [ -w /dev/kvm ]; then ACC=kvm; else ACC=tcg,thread=multi; say "/dev/kvm недоступен: проверка пойдёт медленнее"; fi

# Пакеты роутер берёт через этот компьютер: так работает и за прокси. Подписи
# и суммы проверяет сам apk.
cat > "$W/relay.py" <<'PY'
import http.client, http.server, sys, time, urllib.error, urllib.request
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        # Связь оборвалась посреди файла — продолжить с того же места. Сдаться
        # после 8 неудач подряд
        at, size, bad = 0, None, 0
        while bad < 8:
            bad += 1
            try:
                q = urllib.request.Request(sys.argv[2] + self.path, headers={'Range': 'bytes=%d-' % at} if at else {})
                r = urllib.request.urlopen(q, timeout=20)
                if size is None:
                    size = int(r.headers['Content-Length'] or -1)
                    if size < 0:
                        return self.send_error(502, 'relay')
                    self.send_response(200)
                    self.send_header('Content-Length', str(size))
                    self.end_headers()
                elif at and r.headers['Content-Range'] != 'bytes %d-%d/%d' % (at, size - 1, size):
                    return
                while at < size:
                    b = r.read1(65536)
                    if not b:
                        break
                    try:
                        self.wfile.write(b)
                    except OSError:
                        return
                    at += len(b)
                    bad = 0
                if at >= size:
                    return
            except urllib.error.HTTPError as e:
                if size is None and e.code in (403, 404, 410):
                    return self.send_error(e.code)
            except (OSError, http.client.HTTPException):
                pass
            time.sleep(1)
        if size is None:
            self.send_error(502, 'relay')
    def log_message(self, *a):
        pass
http.server.ThreadingHTTPServer(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
PY
python3 -I "$W/relay.py" "$REL_PORT" "$MIRROR" 2>/dev/null &
REL_PID=$!

# -no-reboot: на перезагрузке QEMU завершается, и машину снова запускает
# reboot_vm (сброс с -kernel иногда зависает).
start_vm() {
    qemu-system-x86_64 -machine q35 -accel "$ACC" -cpu max -smp 2 -m 1024 -display none -no-reboot \
        -chardev "file,id=con,path=$OUT/vm/console.log,append=on" -serial chardev:con -kernel "$CACHE/$KERNEL" \
        -append "root=/dev/vda rootfstype=ext4 rootwait console=ttyS0" \
        -drive "file=$W/vm.img,format=raw,if=virtio" \
        -netdev "user,id=lan,net=192.168.1.0/24,host=192.168.1.2,dhcpstart=192.168.1.100,hostfwd=tcp:127.0.0.1:$SSH_PORT-192.168.1.1:22,hostfwd=tcp:127.0.0.1:$WEB_PORT-192.168.1.1:80" \
        -device virtio-net-pci,netdev=lan -netdev user,id=wan -device virtio-net-pci,netdev=wan 2>"$W/qemu.log" &
    VM_PID=$!
}
rm -f "$OUT/vm/console.log"
start_vm
# В официальном образе у root нет пароля
R() { ssh -p "$SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
          -o ConnectTimeout=5 -o ServerAliveInterval=15 -o BatchMode=yes root@127.0.0.1 "$@"; }
wait_up() { # секунд условие
    local _t=$((SECONDS + $1))
    while [ "$SECONDS" -lt "$_t" ]; do
        kill -0 "$VM_PID" 2>/dev/null || return 1
        timeout 15 ssh -n -p "$SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
            -o ConnectTimeout=3 -o BatchMode=yes root@127.0.0.1 "$2" >/dev/null 2>&1 && return 0
        sleep 1
    done
    return 1
}
wait_up 180 'ubus call network.interface.wan status | grep -q "\"up\": true"' || fail "OpenWrt $REL не запустился (console.log)"

say "4. Установка пакетов"
# shellcheck disable=SC2086  # список пакетов — отдельными словами
_a=$(echo $APKS $DEPS | tr ' ' '\n' | sort -u | tr '\n' ' ')
# Три попытки: загрузка из репозитория может сорваться из-за связи
if ! R "sed -i 's|$MIRROR|http://192.168.1.2:$REL_PORT|' /etc/apk/repositories.d/distfeeds.list
    for i in 1 2 3; do apk update && apk add $_a && exit 0; sleep 5; done; exit 1" </dev/null > "$OUT/vm/apk.log" 2>&1; then
    grep -E "ERROR|required by" "$OUT/vm/apk.log" | head -n 5
    fail "пакеты из репозитория OpenWrt не установились (apk.log)"
fi
# /etc/config/luci из luci-base заменяет файл, в который пакет перевода записал язык
R 'tar -xzf - -C / && for s in /etc/init.d/*; do "$s" enable; done 2>/dev/null; true' < "$W/tree.tgz" &&
    R "uci set luci.languages.ru='Русский (Russian)'; uci commit luci" </dev/null &&
    R 'cat > /root/vm-check.sh' < sh/vm-check-router.sh || fail "файлы пакетов не скопированы"

#=================================================
say "5. Первая загрузка: uci-defaults и zz1"
#=================================================
reboot_vm() { # секунд
    local _i
    R 'sync; reboot' </dev/null >/dev/null 2>&1
    for ((_i = 0; _i < 60; _i++)); do kill -0 "$VM_PID" 2>/dev/null || break; sleep 1; done
    kill "$VM_PID" 2>/dev/null; wait "$VM_PID" 2>/dev/null
    start_vm
    wait_up "$1" 'ubus call network.interface.lan status | grep -q "\"up\": true"'
}
# Строки «ОШИБКА текст» и «ЕСТЬ проверка | итог» от vm-check-router.sh
router() {
    local _l _k _any=0
    while IFS= read -r _l; do
        printf '    %s\n' "$_l"
        _k=${_l%% *}; _l=${_l#* }
        case "$_k" in
            ОШИБКА) err "$_l"; _any=1 ;;
            ВНИМАНИЕ) warn "$_l" ;;
            ЕСТЬ) row "${_l%% | *}" "✅ ${_l#* | }" ;;
            НЕТ) row "${_l%% | *}" "❌ ${_l#* | }" ;;
            ГОТОВО) _any=$((_any | 2)) ;;
        esac
    done < <(timeout "$2" ssh -n -p "$SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
                 -o LogLevel=ERROR -o ServerAliveInterval=15 -o BatchMode=yes root@127.0.0.1 "sh /root/vm-check.sh $1" 2>&1)
    [ $((_any & 2)) = 2 ] || err "проверка «$1» на роутере не дошла до конца"
}
reboot_vm 300 || fail "роутер не загрузился с пакетами и files/ (console.log)"
R 'cat /root/setup_log.txt' </dev/null > "$OUT/vm/setup_log.txt" 2>/dev/null
router firstboot 60
# zz1 перезагружает роутер сам через 120 с; здесь — сразу
reboot_vm 180 || fail "роутер не загрузился после zz1 (console.log)"

#=================================================
say "6. homeproxy с пробными настройками"
#=================================================
router service 300
router detector 60

#=================================================
say "7. Страницы LuCI в браузере"
#=================================================
# Длинный TMPDIR не подходит: путь к сокету Chrome в нём не помещается
if TMPDIR=/tmp node "$ROOT/sh/vm-check.js" "http://127.0.0.1:$WEB_PORT" "$OUT/vm" > "$W/pages.log" 2>&1; then _rc=0; else _rc=$?; fi
_np=0; _nb=0
while IFS= read -r _l; do
    case "$_l" in
        "ОШИБКА "*) err "${_l#ОШИБКА }"; _nb=$((_nb + 1)) ;;
        "СТРАНИЦА "*) _np=$((_np + 1)); printf '    %s\n' "${_l#СТРАНИЦА }" ;;
        *) printf '    %s\n' "$_l" ;;
    esac
done < "$W/pages.log"
[ "$_rc" -le 1 ] || err "проверка страниц не дошла до конца: $(tail -n 1 "$W/pages.log")"
if [ "$_np" -gt 0 ] && [ "$_nb" -eq 0 ] && [ "$_rc" = 0 ]; then row "Страницы LuCI" "✅ открылись без ошибок: $_np"
else row "Страницы LuCI" "❌ открыто $_np, ошибок $_nb"; fi

router logs 60
R 'logread' </dev/null > "$OUT/vm/logread.txt" 2>/dev/null
for _l in homeproxy.log sing-box-c.log dns-journal.log; do
    R "cat /var/run/homeproxy/$_l" </dev/null > "$OUT/vm/$_l" 2>/dev/null
done
report
