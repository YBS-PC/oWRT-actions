#!/bin/sh

# ===============================================
#      UCI-DEFAULTS ОФЛАЙН-СКРИПТ НАСТРОЙКИ
# ===============================================
# Имя файла: /etc/uci-defaults/zz1-final-offline-setup.sh
# ===============================================

# Функции логирования (без local для POSIX-совместимости)
log_info()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] $*"; }
log_ok()    { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [OK]   $*"; }
ERROR_COUNT=0
log_err()   { ERROR_COUNT=$((ERROR_COUNT+1)); echo "[$(date '+%Y-%m-%d %H:%M:%S')] [ERR]  $*"; }

# Обёртка выполнения команды
run_cmd() {
    desc="$1"; shift
    log_info "$desc"
    if "$@"; then
        log_ok "$desc"
        return 0
    else
        rc=$?
        log_err "$desc (exit: $rc)"
        return $rc
    fi
}

# Только для команд, где ожидаемый "провал" не является ошибкой (uci -q delete и т.п.)
run_cmd_ign() {
    desc="$1"; shift
    log_info "$desc (ignoring errors)"
    "$@" 2>/dev/null
    log_ok "$desc"
}

# Проверка, что sed-патч по чужому (пакетному) файлу реально лёг.
# sed возвращает 0 даже когда ничего не совпало, поэтому run_cmd тут слеп.
patch_check() {   # <файл> <строка-после-правки> <описание>
    if grep -qF -- "$2" "$1" 2>/dev/null; then
        log_ok "$3: патч на месте"
    else
        log_err "$3: ПАТЧ НЕ ПРИМЕНЁН — якорь изменился в $1"
    fi
}

hp_insert() {   # <файл> <якорь-подстрока> <before|after> <файл-вставки>
    # Вставляет файл-вставку перед/после первой строки с якорем. Права и
    # владельца файла сохраняет (пишет поверх через cat, а не mv).
    grep -qF -- "$2" "$1" 2>/dev/null || return 1
    awk -v a="$2" -v w="$3" -v s="$4" '
        !done && index($0, a) {
            if (w == "after") print
            while ((getline l < s) > 0) print l
            close(s); done = 1
            if (w == "after") next
        }
        { print }' "$1" > "$1.zz1" && cat "$1.zz1" > "$1"
    _rc=$?; rm -f "$1.zz1"; return $_rc
}

# ========== НАЧАЛО СКРИПТА ==========

# Не включаем set -x, чтобы не дублировать структурированный лог
# set -x   # раскомментировать при отладке

# --- РЕЖИМ РАБОТЫ ---------------------------------------------------------
# firstboot   — запуск из /etc/uci-defaults на первой загрузке после прошивки
# maintenance — ручной запуск сохранённой копии после apk upgrade
# Признак — lock-файл; на первой загрузке после прошивки его нет.
# Лежит в /etc, а не в /root: /root часто целиком вписан в
# /etc/sysupgrade.conf, и тогда lock переживал бы прошивку с сохранением
# настроек — zz1 на новой прошивке шёл бы как maintenance. Синтаксиса
# исключений в sysupgrade.conf нет, а /etc целиком в бэкап не попадает
# (только конфиги пакетов и пути из sysupgrade.conf), поэтому lock здесь
# сбрасывается любой прошивкой и сохраняется при ручных запусках.
LOCK_FILE="/etc/zz1_setup_completed"
# Старое место lock-файла: он больше ни на что не влияет, убираем.
rm -f /root/.setup_completed
if [ -f "$LOCK_FILE" ]; then
    MODE="maintenance"
    SETUP_LOGFILE="/root/setup_log_maintenance.txt"
else
    MODE="firstboot"
    SETUP_LOGFILE="/root/setup_log.txt"
fi
: > "$SETUP_LOGFILE"
exec > >(tee -a "$SETUP_LOGFILE") 2>&1
log_info "Запуск zz1-final-offline-setup.sh (режим: $MODE)"

# -----------------------------
#      ПЕРЕМЕННЫЕ СИСТЕМЫ
# -----------------------------

KERNEL_VERSION=$(cat /proc/version | awk '{print $3}')
log_ok "KERNEL_VERSION=$KERNEL_VERSION"

ARCH_VERSION=$(grep ARCH /etc/os-release | cut -d'"' -f2)
log_ok "ARCH_VERSION=$ARCH_VERSION"

NAME_VALUE=$(grep '^NAME=' /etc/os-release | cut -d'=' -f2 | tr -d '"')
log_ok "NAME_VALUE=$NAME_VALUE"

case "$NAME_VALUE" in
    "OpenWrt")      ROUTER_NAME="oWRT" ;;
    "ImmortalWrt")  ROUTER_NAME="iWRT" ;;
    *)              ROUTER_NAME="WRT"  ;;
esac
log_ok "ROUTER_NAME=$ROUTER_NAME"

MY_ROUTER=$(ubus call system board | grep '"board_name"' | cut -d '"' -f 4 | cut -d ',' -f 2)
log_ok "MY_ROUTER=$MY_ROUTER"

MODEL_FULL=$(ubus call system board | grep '"model"' | cut -d '"' -f 4)
log_ok "MODEL_FULL=$MODEL_FULL"

ROUTER_MODEL=$(echo $MODEL_FULL | awk '{print $NF}')
ROUTER_MODEL_NAME=$(case "$ROUTER_MODEL" in
    "GL-MT2500")    echo "Brume2" ;;
    "R5S")          echo "R5S" ;;
    "R6S")          echo "R6S" ;;
    "GL-AXT1800")   echo "SLATEX" ;;
    "RB5009")       echo "RB5009" ;;
    *)              echo "$MY_ROUTER" ;;
esac)
log_ok "ROUTER_MODEL_NAME=$ROUTER_MODEL_NAME"

HOSTNAME_PATTERN="${ROUTER_MODEL_NAME}-${ROUTER_NAME}"
CURRENT_VARIANT=$(cat /etc/build_variant 2>/dev/null | head -n 1)
log_ok "Build Variant: ${CURRENT_VARIANT:-unknown}"

# forkop 2.x (ushan0v/forkop 2.0+, ядро sing-box-forkop) или ветка 1.x
# (forkop-mod; внутри сборки оба — вариант forkop). У 2.x другие настройки:
# dont_touch_dhcp, exclude_ntp и intercept_device_dns убраны, DNS вне секций —
# unmatched_dns_mode. Признак — эта опция в конфиге по умолчанию из пакета.
forkop_v2() {
    grep -qs "option unmatched_dns_mode" /usr/share/forkop/default-config
}

# --- БЛОК ЗАЩИТЫ ОТ ПОВТОРНОГО ЗАПУСКА ---
# LOCK_FILE определён выше, вместе с MODE
#if [ -f "$LOCK_FILE" ]; then
#if [ -f "$LOCK_FILE" ] && { [ "$CURRENT_VARIANT" = "clear" ] || [ "$CURRENT_VARIANT" = "crystal_clear" ]; }; then
#    echo "Скрипт уже был выполнен ранее."
#    exit 0
#fi
# --- БЛОК ЗАЩИТЫ ОТ ПОВТОРНОГО ЗАПУСКА ---

# --- Часы из далёкого будущего (роутер без RTC) ---
# sysfixtime при загрузке ставит время самого нового файла в /etc. Если там
# оказался файл из будущего, часы до NTP уходят туда же, и файлы, записанные
# до NTP (в том числе этим скриптом), снова получают это время — так при каждой
# загрузке. Фикс mtime в конце скрипта при таких часах пропускается, поэтому
# здесь: год после 2050 заведомо неверный — файлам новее 2050 года и часам
# ставится время сборки (mtime /rom/etc/openwrt_release), дальше часы
# поправит NTP.
if [ "$(date +%Y)" -gt 2050 ] && [ -f /rom/etc/openwrt_release ]; then
    BUILD_REF=/rom/etc/openwrt_release
    MTIME_REF="/tmp/.zz1_mtime_2050"
    touch -t 205001010000 "$MTIME_REF"
    FUTURE=$(find /etc -type f -newer "$MTIME_REF")
    rm -f "$MTIME_REF"
    if [ -n "$FUTURE" ]; then
        echo "$FUTURE" | xargs touch -r "$BUILD_REF"
        log_ok "Время сборки у файлов из будущего: $(echo "$FUTURE" | wc -l)"
    fi
    if date -s "@$(date -r "$BUILD_REF" +%s)" >/dev/null; then
        log_ok "Часы ($(date +%Y) после sysfixtime) поставлены на время сборки до NTP"
    else
        log_err "Не удалось поставить часы на время сборки"
    fi
fi

# ====================================================================
#      НАСТРОЙКИ
# ====================================================================

# Fullcone NAT
run_cmd "Удаление строки Fullcone NAT" sed -i "/option fullcone '1'/d" /etc/config/firewall

# Часовой пояс
run_cmd "Установка часового пояса" uci set system.@system[0].zonename='Europe/Moscow'
# Системный журнал в памяти: 128 КБ OpenWrt при обрыве WAN заполняют
# одинаковые строки dnsmasq. Размер, заданный вручную, не меняется.
case "$(uci -q get system.@system[0].log_size)" in
    ''|128) run_cmd "Системный журнал 1 МБ" uci set system.@system[0].log_size='1024' ;;
esac
run_cmd "Сохранение system" uci commit system
date

# Пакетный менеджер
if command -v apk >/dev/null 2>&1; then
    log_info "Пакетный менеджер APK"
    if ! grep -qF "${ARCH_VERSION}" /etc/apk/arch; then
        echo "${ARCH_VERSION}" > /etc/apk/arch
        log_ok "Архитектура записана"
    else
        log_ok "Архитектура уже прописана"
    fi
    DISTFEEDS_FILE="/etc/apk/repositories.d/distfeeds.list"
    CUSTOMFEEDS_FILE="/etc/apk/repositories.d/customfeeds.list"
    # Ключи подписи сторонних репозиториев: всё, что положено в
    # files/root/apps/*.pem, ставится в /etc/apk/keys/. Нет файлов — нет шага.
    for key in /root/apps/*.pem; do
        [ -f "$key" ] || continue
        key_name=$(basename "$key")
        if [ -f "/etc/apk/keys/$key_name" ]; then
            log_ok "Ключ $key_name уже установлен"
        else
            run_cmd "Установка ключа $key_name" cp "$key" /etc/apk/keys/
        fi
    done
elif command -v opkg >/dev/null 2>&1; then
    log_info "Пакетный менеджер OPKG"
    DISTFEEDS_FILE="/etc/opkg/distfeeds.conf"
    CUSTOMFEEDS_FILE="/etc/opkg/customfeeds.conf"
else
    log_err "Пакетный менеджер не найден"
fi

if [ -f "$DISTFEEDS_FILE" ]; then
    # Бэкап делаем один раз: на повторном прогоне в .bak лёг бы уже
    # отфильтрованный файл и оригинал был бы потерян навсегда.
    [ -f "${DISTFEEDS_FILE}.bak" ] || cp "$DISTFEEDS_FILE" "${DISTFEEDS_FILE}.bak"
    # Имя фида должно кончаться «/» (apk: …/luci/packages.adb) или концом
    # строки (opkg: …/luci). Без этого «luci» ловил и luciappbandix,
    # luciappbandixplus — фиды из feeds.conf сборки, которых на сервере нет.
    FILTERED_CONTENT=$(grep -E "targets|packages/${ARCH_VERSION}/(base|luci|packages|routing|telephony|video)(/|\$)" "$DISTFEEDS_FILE")
    if [ -n "$FILTERED_CONTENT" ]; then
        echo "$FILTERED_CONTENT" > "$DISTFEEDS_FILE"
        log_ok "Репозитории очищены"
    else
        log_err "Фильтрация не дала результатов"
    fi

    if command -v apk >/dev/null 2>&1; then
        KERNEL_PKG=$(apk list -I kernel 2>/dev/null | head -n1 | awk '{print $1}')
        # Откуда при сборке взят хеш ядра (шаг Kernel Hash): server, cache,
        # snapshot или local. С локальным хешем официальной папки kmods нет —
        # строку не добавляем, иначе apk update падал бы на ней.
        KHASH_SRC=$(awk 'NR == 1 {print $1}' /etc/build_kernel_hash 2>/dev/null)
        if [ "$KHASH_SRC" = local ]; then
            sed -i '\|/kmods/|d' "$DISTFEEDS_FILE"
            log_info "Прошивка собрана с локальным хешем ядра: репозиторий kmods не добавлен (официальные kmod-пакеты на неё не встанут)"
            KERNEL_PKG=""
        fi
        if [ -n "$KERNEL_PKG" ]; then
            # kernel-<версия>~<хеш>-r<release> -> <версия>-<release>-<хеш>
            # (имя папки kmods, как в include/feeds.mk OpenWrt)
            K_REL=${KERNEL_PKG##*-r}
            K_VER_TEMP=${KERNEL_PKG#kernel-}
            K_VER_TEMP=${K_VER_TEMP%-r*}
            K_MODS_DIR="${K_VER_TEMP%%~*}-${K_REL}-${K_VER_TEMP#*~}"
            BASE_REPO_URL=$(grep "/targets/.*/packages/packages.adb" "$DISTFEEDS_FILE" | head -n1)
            if [ -n "$BASE_REPO_URL" ]; then
                TARGET_BASE=$(echo "$BASE_REPO_URL" | sed 's|/packages/packages\.adb||')
                KMODS_URL="${TARGET_BASE}/kmods/${K_MODS_DIR}/packages.adb"
                # Строки kmods содержат /targets/ и переживают фильтр выше,
                # поэтому после смены ядра старые хеши копятся. Сносим их.
                sed -i '\|/kmods/|d' "$DISTFEEDS_FILE"
                if ! grep -q "$KMODS_URL" "$DISTFEEDS_FILE"; then
                    echo "$KMODS_URL" >> "$DISTFEEDS_FILE"
                    log_ok "Репозиторий kmods добавлен"
                fi
            fi
        fi
    fi
fi

# Создание customfeeds с проверкой (только firstboot — иначе затрёт добавленные фиды)
if [ "$MODE" = "firstboot" ]; then
cat << 'EOF' > "$CUSTOMFEEDS_FILE"
# add your custom package feeds here
#
# http://www.example.com/path/to/files/packages.adb
EOF
_RC=$?; [ $_RC -eq 0 ] && log_ok "$CUSTOMFEEDS_FILE создан" || log_err "Ошибка создания $CUSTOMFEEDS_FILE (exit: $_RC)"
else
    log_info "$CUSTOMFEEDS_FILE не трогаем (maintenance)"
fi

# Ядро прошивки вместо ядра из резервной копии. tachyon перечисляет в
# /lib/upgrade/keep.d свои ядра: собственное ядро tachyon и метки ядра в
# /etc/tachyon, а прежние версии и /usr/bin/sing-box (резервную копию делает
# прежняя прошивка, поэтому её список может быть старым). sysupgrade кладёт такие
# файлы в копию, даже если они из прошивки, и после прошивки с сохранением
# настроек старое ядро восстанавливалось в overlay поверх нового из образа.
# Поэтому файл, который есть в образе (/rom), возвращается из образа.
# Ядра tachyon нет в образе — его и метки не трогаем: это ядро, поставленное
# на роутере. Только firstboot (в maintenance копия в overlay может быть
# поставлена на роутере намеренно). Путь, указанный в /etc/sysupgrade.conf,
# сохранён намеренно — его не трогаем. Ссылку сначала удаляем: cp поверх
# ссылки записал бы файл в то, на что она указывает (/usr/bin/sing-box ->
# ядро tachyon). Ниже sing-box из /root/apps, если он есть, ставится как раньше.
if [ "$MODE" = "firstboot" ]; then
    for _core in /usr/bin/sing-box /usr/bin/tachyon-core \
                 /etc/tachyon/tachyon-core-variant /etc/tachyon/tachyon-core-version; do
        { [ -e "/rom$_core" ] || [ -L "/rom$_core" ]; } || continue
        { [ -e "/overlay/upper$_core" ] || [ -L "/overlay/upper$_core" ]; } || continue
        if grep -qE "^[[:space:]]*${_core}[[:space:]]*\$" /etc/sysupgrade.conf 2>/dev/null; then
            log_info "$_core из резервной копии оставлен: указан в /etc/sysupgrade.conf"
        elif [ -L "/rom$_core" ] && [ -L "$_core" ] && [ "$(readlink "/rom$_core")" = "$(readlink "$_core")" ]; then
            log_ok "$_core из резервной копии совпадает с прошивкой"
        elif [ ! -L "/rom$_core" ] && [ ! -L "$_core" ] && cmp -s "/rom$_core" "$_core"; then
            log_ok "$_core из резервной копии совпадает с прошивкой"
        elif rm -f "$_core" && cp -a "/rom$_core" "$_core"; then
            log_ok "$_core из резервной копии заменён на файл прошивки"
        else
            log_err "Не удалось вернуть $_core прошивки вместо файла из резервной копии"
        fi
    done
    # Образ с ядром tachyon без sing-box (tachyon с sb=default): sing-box из
    # резервной копии прежней прошивки — лишние мегабайты во флеше, а с
    # меткой прежнего ядра tachyon взял бы его вместо ядра из образа.
    if [ -f /rom/usr/bin/tachyon-core ] && [ ! -e /rom/usr/bin/sing-box ] && [ ! -L /rom/usr/bin/sing-box ] \
       && { [ -e /overlay/upper/usr/bin/sing-box ] || [ -L /overlay/upper/usr/bin/sing-box ]; } \
       && ! grep -qE '^[[:space:]]*/usr/bin/sing-box[[:space:]]*$' /etc/sysupgrade.conf 2>/dev/null; then
        if rm -f /usr/bin/sing-box; then
            log_ok "sing-box из резервной копии удалён: в прошивке ядро tachyon по умолчанию"
        else
            log_err "Не удалось удалить sing-box из резервной копии"
        fi
    fi
fi

# Установка локальных пакетов
# Архив удаляем только после успешной установки: иначе падение tar
# оставило бы и без бинарника, и без исходного архива.
# Ядро forkop 2.x (пакет sing-box-forkop) не подменяем: forkop не запускается
# на другом sing-box. Файлы в /root/apps тогда остаются как есть.
if [ -f /usr/share/sing-box-forkop/version ] && { [ -f /root/apps/sing-box.tar.gz ] || [ -f /root/apps/sing-box ]; }; then
    log_info "sing-box из /root/apps не ставим: установлен sing-box-forkop $(cat /usr/share/sing-box-forkop/version), ядро forkop 2.x"
elif [ -f /root/apps/sing-box.tar.gz ]; then
    [ -x /etc/init.d/sing-box ] && run_cmd "Остановка sing-box" /etc/init.d/sing-box stop
    if run_cmd "Распаковка sing-box" tar -xzf /root/apps/sing-box.tar.gz -C /tmp/ \
       && run_cmd "Копирование sing-box" cp /tmp/sing-box /usr/bin/sing-box; then
        run_cmd "Права sing-box" chmod +x /usr/bin/sing-box
        rm -f /root/apps/sing-box.tar.gz /tmp/sing-box
    else
        log_err "sing-box не установлен, архив сохранён"
    fi
fi

# Установка неархивированных локальных пакетов
if [ -f /root/apps/sing-box ] && [ ! -f /usr/share/sing-box-forkop/version ]; then
    [ -x /etc/init.d/sing-box ] && run_cmd "Остановка sing-box" /etc/init.d/sing-box stop
    run_cmd "Копирование sing-box" cp /root/apps/sing-box /usr/bin/sing-box
    run_cmd "Права sing-box" chmod +x /usr/bin/sing-box
    rm /root/apps/sing-box
fi

# Страница состояния роутера /edge/ (edge-panel) из архива.
# Архив после установки удаляется: /root часто целиком вписан в
# /etc/sysupgrade.conf, и архив прежней прошивки из резервной копии иначе
# лёг бы поверх нового, а запуск в режиме maintenance возвращал бы старую
# версию. В варианте switch страница не нужна: там нет WAN.
if [ -f /root/apps/edge-panel.tar.gz ]; then
    if [ "$CURRENT_VARIANT" = "switch" ]; then
        log_info "edge-panel не ставим: вариант switch"
        rm -f /root/apps/edge-panel.tar.gz
    elif run_cmd "Распаковка edge-panel" tar -xzf /root/apps/edge-panel.tar.gz -C / \
         && run_cmd "Установка edge-panel" /usr/sbin/edge-panel install; then
        rm -f /root/apps/edge-panel.tar.gz
    else
        log_err "edge-panel не установлен, архив сохранён"
    fi
fi

if [ -f /root/apps/AdGuardHome ]; then
    # stop — только если служба запущена: на первой загрузке её ещё нет, и
    # stop печатал «Command failed: ubus call service delete … (Not found)»
    if [ -x /etc/init.d/adguardhome ] && /etc/init.d/adguardhome running >/dev/null 2>&1; then
        run_cmd "Остановка AdGuardHome" /etc/init.d/adguardhome stop
    fi
    run_cmd "Копирование AdGuardHome" cp /root/apps/AdGuardHome /usr/bin/AdGuardHome
    run_cmd "Права AdGuardHome" chmod +x /usr/bin/AdGuardHome
    rm /root/apps/AdGuardHome
fi

# Закрепление пакетов с подменённым бинарником
# Скачанный при сборке sing-box (sb=версия, extended, podkop-engine) и
# AdGuard Home (agh=latest или номер выпуска) лежат поверх пакета из фида: пакет в базе своей
# версии, а /usr/bin — другой. apk upgrade (opkg upgrade) поставил бы новый
# пакет из репозитория и вернул бинарник фида: пропали бы extended и патчи
# podkop-engine (вместе с его init-скриптом), AGH откатился бы. Поэтому пакет,
# у которого версия бинарника не совпадает с версией пакета, закрепляется на
# установленной: apk — строкой «имя=версия» в /etc/apk/world (так же OpenWrt
# закрепляет в образе kernel, libc и base-files), opkg — флагом hold.
# Остальные пакеты обновляются как обычно. Снять закрепление:
#   apk add sing-box          (строка в world снова без версии)
#   opkg flag user sing-box
pin_replaced() {   # <пакет> <версия бинарника>
    _ver=$(installed_ver "$1")
    if [ -z "$_ver" ]; then
        log_info "$1: пакет не установлен — закреплять нечего"
        return 0
    fi
    if [ -z "$2" ]; then
        log_err "$1: версию бинарника получить не удалось — пакет не закреплён"
        return 1
    fi
    # 1.13.21-r1 -> 1.13.21 (opkg до 24.10: 1.13.21-1)
    if [ "$2" = "$(echo "$_ver" | sed -E 's/-r?[0-9]+$//')" ]; then
        log_ok "$1 $_ver: бинарник из пакета, закреплять не нужно"
        return 0
    fi
    pin_world "$1" "$_ver" "бинарник $2"
}

# pin_world <пакет> <версия> <причина> — закрепить пакет на версии
pin_world() {
    if ! command -v apk >/dev/null 2>&1; then
        run_cmd "Закрепление $1 $2 ($3)" opkg flag hold "$1"
        return
    fi
    _world=/etc/apk/world
    if grep -qxF "$1=$2" "$_world" 2>/dev/null; then
        log_ok "$1 уже закреплён на $2 ($3)"
        return 0
    fi
    # Прежняя строка пакета (без версии, с другой версией или тегом) уходит
    awk -v n="$1" '{ d = $0; sub(/[<>=~@].*/, "", d); if (d != n) print }' "$_world" > "$_world.zz1" \
        && echo "$1=$2" >> "$_world.zz1" && cat "$_world.zz1" > "$_world"
    _rc=$?; rm -f "$_world.zz1"
    if [ $_rc -eq 0 ]; then
        log_ok "$1 закреплён на $2 в $_world ($3)"
    else
        log_err "$1: не удалось закрепить в $_world (exit: $_rc)"
    fi
}

# installed_ver <пакет> — версия установленного пакета или пусто
installed_ver() {
    if command -v apk >/dev/null 2>&1; then
        apk list --manifest "$1" 2>/dev/null | awk -v n="$1" '$1 == n {print $2; exit}'
    else
        opkg status "$1" 2>/dev/null | sed -n 's/^Version: //p'
    fi
}

[ -x /usr/bin/sing-box ] && pin_replaced sing-box \
    "$(/usr/bin/sing-box version 2>/dev/null | awk 'NR == 1 {print $3}')"
# Сборка из фида: «AdGuard Home, version 0.107.79», релиз — «… v0.107.79»
[ -x /usr/bin/AdGuardHome ] && pin_replaced adguardhome \
    "$(/usr/bin/AdGuardHome --version 2>/dev/null | awk 'NR == 1 {sub(/^v/, "", $NF); print $NF}')"

# Пакеты, собранные с патчами из patches/packages (список пишет сборка):
# в официальных фидах LuCI OpenWrt и ImmortalWrt они без наших правок, и
# apk upgrade поставил бы версию автора. Закрепляются вместе с русским
# переводом. Снять закрепление: apk add <пакет> (opkg flag user <пакет>).
if [ -s /etc/build_patched_pkgs ]; then
    while read -r _pkg; do
        [ -n "$_pkg" ] || continue
        for _p in "$_pkg" "luci-i18n-${_pkg#luci-app-}-ru"; do
            _ver=$(installed_ver "$_p" </dev/null)
            [ -n "$_ver" ] && pin_world "$_p" "$_ver" "собран с патчами" </dev/null
        done
    done < /etc/build_patched_pkgs
fi

# homeproxy
if [ -f "/etc/init.d/homeproxy" ]; then
    log_info "Настройка homeproxy"
    # dns_hijacked='1' — только в связке с AdGuard Home: DNS клиентов принимает
    # AGH и сам шлёт его в sing-box (127.0.0.1:5333). Без AGH (поле формы
    # agh=no) оставляем штатную схему homeproxy: иначе DNS шёл бы мимо sing-box.
    if [ -x /usr/bin/AdGuardHome ]; then
        run_cmd "Отключение dns_hijacked" sed -i "s/const dns_hijacked = uci\.get('dhcp', '@dnsmasq\[0\]', 'dns_redirect') || '0'/const dns_hijacked = '1'/" /etc/homeproxy/scripts/firewall_post.ut
        patch_check /etc/homeproxy/scripts/firewall_post.ut "const dns_hijacked = '1'" "firewall_post.ut"
    else
        log_info "AdGuard Home нет — dns_hijacked homeproxy не трогаем"
    fi

    # --- Clash API + панель YACD -----------------------------------------
    # Clash API включается опциями UCI (патч 010, без него zz1 вписывает
    # тот же код в генератор сам — см. ниже).
    # Каталог /opt/yacd НИКОГДА не должен быть пустым: при пустом каталоге
    # sing-box на каждом старте лезет качать панель с GitHub через дефолтный
    # outbound. Поэтому кладём заглушку сразу, а настоящую панель догружает
    # cron, когда появится интернет. Первая загрузка не тормозит.
    if [ ! -f /opt/yacd/index.html ]; then
        mkdir -p /opt/yacd
        cat << 'Y_STUB_EOF' > /opt/yacd/index.html
<!DOCTYPE html><html lang="ru"><head><meta charset="utf-8">
<title>YACD</title><meta http-equiv="refresh" content="60"></head>
<body style="font-family:sans-serif;padding:2em">
<h2>YACD ещё не установлена</h2>
<p>Панель догружается автоматически, как только появится интернет.
Проверка раз в 10 минут, страница обновится сама.</p>
</body></html>
Y_STUB_EOF
        touch /opt/yacd/.stub
        log_ok "Заглушка /opt/yacd создана"
    fi

    if [ -f /opt/yacd/.stub ]; then
    cat << 'Y_INST_EOF' > /usr/bin/yacd-install.sh
#!/bin/sh
# Догружает YACD в /opt/yacd, когда появится интернет.
# Снимает себя из cron после успеха. Вызывается из /etc/crontabs/root.
CRON_FILE="/etc/crontabs/root"
URL="https://github.com/MetaCubeX/Yacd-meta/archive/refs/heads/gh-pages.zip"
TMP_ZIP="/tmp/yacd.zip"
TMP_DIR="/tmp/yacd-unpack"

unhook() {
    sed -i '/yacd-install/d' "$CRON_FILE" 2>/dev/null
    /etc/init.d/cron reload 2>/dev/null
    rm -f /usr/bin/yacd-install.sh
}
cleanup() { rm -rf "$TMP_ZIP" "$TMP_DIR" /opt/yacd.new /opt/yacd.old; }
trap cleanup EXIT

# Настоящая панель уже стоит (метки заглушки нет) - больше делать нечего
if [ -f /opt/yacd/index.html ] && [ ! -f /opt/yacd/.stub ]; then
    unhook
    exit 0
fi

curl -fsSL --max-time 120 -o "$TMP_ZIP" "$URL" || exit 1
mkdir -p "$TMP_DIR"
unzip -qo "$TMP_ZIP" -d "$TMP_DIR" || exit 1

SRC_DIR=$(find "$TMP_DIR" -mindepth 1 -maxdepth 1 -type d | head -n1)
[ -n "$SRC_DIR" ] && [ -f "$SRC_DIR/index.html" ] || exit 1

rm -rf /opt/yacd.new
mkdir -p /opt/yacd.new
cp -r "$SRC_DIR"/. /opt/yacd.new/
[ -f /opt/yacd.new/index.html ] || exit 1

mv /opt/yacd /opt/yacd.old 2>/dev/null
mv /opt/yacd.new /opt/yacd
rm -rf /opt/yacd.old
logger -t yacd-install "YACD установлена в /opt/yacd"
unhook
exit 0
Y_INST_EOF
    chmod +x /usr/bin/yacd-install.sh
    log_ok "Установщик YACD создан"

    CRON_FILE="/etc/crontabs/root"
    mkdir -p /etc/crontabs && touch "$CRON_FILE"
    if ! grep -q 'yacd-install' "$CRON_FILE"; then
        echo '*/10 * * * * /usr/bin/yacd-install.sh >/dev/null 2>&1' >> "$CRON_FILE"
        log_ok "Задание cron для догрузки YACD добавлено"
    fi
    run_cmd_ign "Включение cron" /etc/init.d/cron enable
    fi

    grep -q '^/opt/yacd$' /etc/sysupgrade.conf 2>/dev/null || echo '/opt/yacd' >> /etc/sysupgrade.conf

    GEN_UC="/etc/homeproxy/scripts/generate_client.uc"
    HOMEPROXY_INIT="/etc/init.d/homeproxy"
    if [ -f "$GEN_UC" ] && grep -q 'hiddify' "$GEN_UC"; then
        # Re:HomeProxy (вариант rehomeproxy, генератор знает hiddify-core):
        # у него свой многострочный блок clash_api с 127.0.0.1:9090, им
        # пользуются его страницы LuCI. Строки clash_api не удаляем (это
        # сломало бы синтаксис файла), а открываем тот же контроллер в LAN и
        # подключаем панель YACD. При повторном запуске адрес уже заменён.
        if grep -q "external_controller: '127.0.0.1:9090'" "$GEN_UC"; then
            run_cmd "Clash API в generate_client.uc (Re:HomeProxy)" \
                sed -i "s|external_controller: '127.0.0.1:9090'|external_controller: '0.0.0.0:9090', external_ui: '/opt/yacd'|" "$GEN_UC"
        fi
        patch_check "$GEN_UC" "external_ui: '/opt/yacd'" "generate_client.uc (Clash API)"
    elif [ -f "$GEN_UC" ]; then
        # luci-app-homeproxy: Clash API включается опциями UCI (патч 010).
        # zz1 запускают и после обновления пакетов: если пакет собран без
        # патчей или обновлён из фида, вписываем тот же код, что и патчи 010 и 101;
        # если доработка уже есть, файлы не трогаем.
        if grep -q 'clash_api_controller' "$GEN_UC"; then
            log_info "generate_client.uc: опция Clash API уже есть"
        else
            # Строка clash_api, которую вписывали прежние версии zz1
            sed -i "/clash_api: { external_controller: '0.0.0.0:9090', external_ui: '\/opt\/yacd' },/d" "$GEN_UC"
            if grep -qF '/* UCI config end */' "$GEN_UC" && grep -qF '/* Experimental end */' "$GEN_UC"; then
                cat << 'HP_EOF' > /tmp/zz1-hp.snip

/* Clash API, off unless a controller address is set */
const clash_api_controller = uci.get(uciconfig, uciinfra, 'clash_api_controller'),
      clash_api_ui = uci.get(uciconfig, uciinfra, 'clash_api_ui'),
      clash_api_secret = uci.get(uciconfig, uciinfra, 'clash_api_secret'),
      clash_api_origin = uci.get(uciconfig, uciinfra, 'clash_api_origin');
HP_EOF
                hp_insert "$GEN_UC" '/* UCI config end */' before /tmp/zz1-hp.snip
                cat << 'HP_EOF' > /tmp/zz1-hp.snip

/* The Clash API serves YACD-like panels and the connection list; it does
 * not depend on the routing mode. */
if (clash_api_controller) {
	config.experimental ||= {};
	config.experimental.clash_api = {
		external_controller: clash_api_controller,
		external_ui: clash_api_ui,
		secret: clash_api_secret,
		access_control_allow_origin: clash_api_origin || (clash_api_secret ? null : [ 'http://127.0.0.1' ])
	};
}
HP_EOF
                hp_insert "$GEN_UC" '/* Experimental end */' before /tmp/zz1-hp.snip &&
                    log_ok "Опция Clash API добавлена в generate_client.uc (как патч 010)"
                rm -f /tmp/zz1-hp.snip
            fi
            patch_check "$GEN_UC" "config.experimental.clash_api = {" "generate_client.uc (Clash API)"
        fi
        # Каталог панели должен быть виден sing-box внутри ujail
        if [ -f "$HOMEPROXY_INIT" ] && ! grep -q 'clash_api_ui' "$HOMEPROXY_INIT"; then
            cat << 'HP_EOF' > /tmp/zz1-hp.snip
			# The panel files of the Clash API (external_ui) must be seen in the jail.
			local clash_api_ui
			config_get clash_api_ui "infra" "clash_api_ui"
			[ -z "$clash_api_ui" ] || procd_add_jail_mount "$clash_api_ui"
HP_EOF
            hp_insert "$HOMEPROXY_INIT" 'procd_add_jail_mount "/etc/TZ"' after /tmp/zz1-hp.snip &&
                log_ok "Каталог панели Clash API добавлен в jail init homeproxy (как патч 010)"
            rm -f /tmp/zz1-hp.snip
            patch_check "$HOMEPROXY_INIT" 'procd_add_jail_mount "$clash_api_ui"' "homeproxy init (Clash API в jail)"
        fi
        # Свой адрес или секрет, заданные вручную, не трогаем.
        if ! grep -q 'clash_api_controller' "$GEN_UC"; then
            :   # генератор не удалось доработать, ошибка уже в логе
        elif [ -z "$(uci -q get homeproxy.infra.clash_api_controller)" ]; then
            uci -q set homeproxy.infra.clash_api_controller='0.0.0.0:9090'
            uci -q set homeproxy.infra.clash_api_ui='/opt/yacd'
            run_cmd "Clash API homeproxy (опции UCI)" uci commit homeproxy
        else
            log_info "Clash API homeproxy уже задан: $(uci -q get homeproxy.infra.clash_api_controller)"
        fi
    fi

    # Пункт меню LuCI -> YACD. Адрес берётся из SERVER_ADDR, то есть из того,
    # по которому открыт сам LuCI. hostname/port в query-параметрах избавляют
    # от ручного добавления бэкенда: по умолчанию YACD предлагает 127.0.0.1,
    # а это адрес браузера, а не роутера.
    # В 25.12 каталога controller в образе нет: luci-lua-runtime его не
    # содержит, а ни один включённый пакет не ставит Lua-контроллеры.
    # Поэтому проверяем сам Lua-рантайм и создаём каталог.
    if [ -f /usr/lib/lua/luci/dispatcher.lua ]; then
        mkdir -p /usr/lib/lua/luci/controller
        cat << 'EOF' > /usr/lib/lua/luci/controller/yacd.lua
module("luci.controller.yacd", package.seeall)
function index()
	entry({"admin", "network", "yacd"}, call("redirectToYACD"), _("YACD"), 41)
end
function redirectToYACD()
	-- Серверный 302, а не window.open: всплывающее окно блокируется
	-- браузерами (в частности Chrome на iOS), если открывается не по
	-- касанию пользователя. Фрагмент #/home Location-заголовок сохраняет.
	local router_ip = luci.http.getenv("SERVER_ADDR")
	luci.http.redirect("http://" .. router_ip .. ":9090/ui/?hostname=" .. router_ip .. "&port=9090#/home")
end
EOF
        _RC=$?; [ $_RC -eq 0 ] && log_ok "Контроллер LuCI для YACD создан" || log_err "Ошибка создания контроллера YACD (exit: $_RC)"
        rm -f /tmp/luci-indexcache* /tmp/luci-modulecache/* 2>/dev/null
    fi

    run_cmd "Отключение homeproxy" /etc/init.d/homeproxy disable

    HOMEPROXY_INIT="/etc/init.d/homeproxy"
    if [ -f "$HOMEPROXY_INIT" ]; then
        # Скрипт-помощник update_firewall_rules.sh прежних версий zz1 больше
        # не нужен: его заменяет правка init ниже (как патч 011).
        if grep -q 'update_firewall_rules' "$HOMEPROXY_INIT"; then
            sed -i '/update_firewall_rules\.sh/d' "$HOMEPROXY_INIT"
            log_ok "Вызовы старого скрипта-помощника убраны из init homeproxy"
        fi
        rm -f /etc/homeproxy/scripts/update_firewall_rules.sh

        # uci-defaults пакета всегда добавляет include-секции fw4, а файлы
        # для них init создаёт, только когда есть правила (TUN, сервер).
        # Без файлов fw4 на каждом reload пишет «unreachable path». Патч 011
        # создаёт их пустыми перед генераторами; без патча (сборка без патчей,
        # обновление из фида, Re:HomeProxy) вписываем те же строки сами.
        if grep -qF ': > "$RUN_DIR/fw4_forward.nft"' "$HOMEPROXY_INIT"; then
            log_info "Init homeproxy: пустые файлы include fw4 уже создаются"
        else
            cat << 'HP_EOF' > /tmp/zz1-hp.snip
	# The uci-defaults of the package always add the fw4 includes
	# homeproxy_forward, homeproxy_input and homeproxy_post. For a file that
	# does not exist fw4 prints "specifies unreachable path ..., ignoring
	# section" on every reload, and firewall_pre.uc writes its files only
	# when there are rules (TUN, server). Start from empty files, the
	# generators below fill them.
	: > "$RUN_DIR/fw4_forward.nft"
	: > "$RUN_DIR/fw4_input.nft"
	: > "$RUN_DIR/fw4_post.nft"
HP_EOF
            hp_insert "$HOMEPROXY_INIT" 'ucode "$HP_DIR/scripts/firewall_pre.uc"' before /tmp/zz1-hp.snip &&
                log_ok "Init homeproxy: пустые файлы include fw4 (как патч 011)"
            rm -f /tmp/zz1-hp.snip
            patch_check "$HOMEPROXY_INIT" ': > "$RUN_DIR/fw4_forward.nft"' "homeproxy init (include fw4)"
        fi

        # Секции возвращаем, если их удалял помощник прежних прошивок
        # (как их создаёт uci-defaults пакета).
        for _inc in forward input; do
            if [ -z "$(uci -q get firewall.homeproxy_${_inc})" ]; then
                uci -q batch <<-E_O_F
					set firewall.homeproxy_${_inc}=include
					set firewall.homeproxy_${_inc}.type=nftables
					set firewall.homeproxy_${_inc}.path="/var/run/homeproxy/fw4_${_inc}.nft"
					set firewall.homeproxy_${_inc}.position="chain-pre"
					set firewall.homeproxy_${_inc}.chain="${_inc}"
				E_O_F
                run_cmd "Include-секция firewall.homeproxy_${_inc}" uci commit firewall
            fi
        done
    fi
    run_cmd "Включение homeproxy" /etc/init.d/homeproxy enable

    NFT_RULE_FILE="/etc/nftables.d/bypass_homeproxy_ips.nft"
    if [ ! -f "$NFT_RULE_FILE" ]; then
        cat > "$NFT_RULE_FILE" << EOF
chain bypass_homeproxy_mark {
	type filter hook prerouting priority mangle - 1; policy accept;
	ip daddr @bypass_ips meta mark set 0x00000064 counter
}
EOF
        _RC=$?; [ $_RC -eq 0 ] && log_ok "Файл bypass_homeproxy_ips.nft создан" || log_err "Ошибка создания $NFT_RULE_FILE (exit: $_RC)"
    fi
else
    # /etc/nftables.d/ — conffiles пакета firewall4: каталог переживает
    # sysupgrade с сохранением настроек. После перехода на вариант без
    # homeproxy цепочка обхода работала бы вхолостую на каждом пакете —
    # метку 0x64 читают только цепочки homeproxy.
    # Набор @bypass_ips при этом остаётся (см. «Наборы адресов fw4» ниже).
    if [ -f /etc/nftables.d/bypass_homeproxy_ips.nft ]; then
        run_cmd "Удаление bypass_homeproxy_ips.nft (homeproxy не установлен)" \
            rm -f /etc/nftables.d/bypass_homeproxy_ips.nft
    fi

    # Include-секции homeproxy в /etc/config/firewall тоже переживают
    # sysupgrade. homeproxy_post создаёт uci-defaults пакета (luci-homeproxy),
    # homeproxy_forward/_input — скрипт-помощник выше в режимах TUN/сервер.
    # Без homeproxy их файлы в /var/run/homeproxy/ не появятся, и fw4 на каждом
    # reload пишет «specifies unreachable path ..., ignoring section».
    # При возврате на homeproxy его uci-defaults пересоздаст секцию сам.
    _FW_INC_DEL=0
    for _inc in homeproxy_post homeproxy_forward homeproxy_input; do
        if uci -q get "firewall.$_inc" >/dev/null; then
            uci -q delete "firewall.$_inc" && _FW_INC_DEL=1
        fi
    done
    if [ "$_FW_INC_DEL" = "1" ]; then
        run_cmd "Удаление include-секций homeproxy из firewall" uci commit firewall
    fi
fi

# Passwall
if [ ! -f "$LOCK_FILE" ] && [ "$CURRENT_VARIANT" = "passwall" ] && [ -f "/etc/init.d/passwall2" ]; then
    log_info "Настройка Passwall2"
    run_cmd "Остановка passwall2" /etc/init.d/passwall2 stop
    run_cmd "Отключение passwall2" /etc/init.d/passwall2 disable

    uci -q batch <<-EOF
        set passwall2.@global[0].dns_redirect='0'
        set passwall2.@global[0].enabled='1'
        commit passwall2
EOF
    _RC=$?; [ $_RC -eq 0 ] && log_ok "Конфигурация passwall2 обновлена" || log_err "Ошибка uci batch passwall2 (exit: $_RC)"

    run_cmd "Включение passwall2" /etc/init.d/passwall2 enable
fi
# dns_redirect=0: passwall2 не перехватывает DNS клиентов, а вписывает свои
# правила в dnsmasq (:54), к которому обращается AGH (см. блок AdGuardHome).
# Удалённый DNS passwall2 ходит через узел (remote_dns_detour=remote), поэтому
# адрес роутера 127.0.0.1:53, который раньше ставил сюда zz1, через узел
# недоступен, а с AGH → dnsmasq → Xray дал бы петлю. Возвращаем значение
# passwall2 по умолчанию; dns_shunt, china_dns и adblock — опции passwall 1,
# в passwall2 их нет.
if [ "$CURRENT_VARIANT" = "passwall" ] && [ -f "/etc/config/passwall2" ]; then
    _PW2_CHANGED=0
    if [ "$(uci -q get passwall2.@global[0].remote_dns)" = "127.0.0.1:53" ]; then
        uci -q set passwall2.@global[0].remote_dns='1.1.1.1' && _PW2_CHANGED=1
    fi
    for _o in dns_shunt china_dns adblock; do
        uci -q get "passwall2.@global[0].$_o" >/dev/null && uci -q delete "passwall2.@global[0].$_o" && _PW2_CHANGED=1
    done
    if [ "$_PW2_CHANGED" = "1" ]; then
        uci -q commit passwall2 && log_ok "passwall2: удалённый DNS 1.1.1.1 через узел, лишние опции убраны"
    fi
fi

# luci-app-xray: значения пакета по умолчанию — GeoIP direct «cn», bypassed
# domain rules «geosite:cn», Fast DNS не задан (пакет берёт 223.5.5.5).
# Меняем только эти нетронутые значения и только на первой загрузке: коды
# GeoIP и geosite и Fast DNS этой сборки — ниже, остальное — по правилам
# пакета.
# Нужны geoip.dat/geosite.dat (пакеты v2ray-geoip, v2ray-geosite в сборке):
# без них luci-app-xray молча отбрасывает все geoip:/geosite: правила.
if [ ! -f "$LOCK_FILE" ] && [ "$CURRENT_VARIANT" = "xray" ] && [ -f /etc/config/xray_core ]; then
    if [ "$(uci -q get xray_core.@general[0].geoip_direct_code_list)" = "cn" ] \
        && [ "$(uci -q get xray_core.@general[0].bypassed_domain_rules)" = "geosite:cn" ] \
        && [ -z "$(uci -q get xray_core.@general[0].fast_dns)" ]; then
        uci -q batch <<-EOF
            delete xray_core.@general[0].geoip_direct_code_list
            add_list xray_core.@general[0].geoip_direct_code_list='ru'
            delete xray_core.@general[0].geoip_direct_code_list_v6
            add_list xray_core.@general[0].geoip_direct_code_list_v6='ru'
            delete xray_core.@general[0].bypassed_domain_rules
            add_list xray_core.@general[0].bypassed_domain_rules='geosite:category-ru'
            set xray_core.@general[0].fast_dns='77.88.8.8:53'
            commit xray_core
EOF
        _RC=$?; [ $_RC -eq 0 ] && log_ok "xray_core: напрямую GeoIP ru и geosite:category-ru, Fast DNS 77.88.8.8" || log_err "Ошибка uci batch xray_core (exit: $_RC)"
    else
        log_info "xray_core уже настроен вручную — заводские правила не меняем"
    fi
    [ -s /usr/share/xray/geosite.dat ] && [ -s /usr/share/xray/geoip.dat ] \
        || log_err "xray: нет /usr/share/xray/geoip.dat или geosite.dat — правила geoip:/geosite: работать не будут"
fi

# Версия sing-box — вне вариантных блоков: бинарник ставится и в podkop,
# netshift, forkop, tachyon, passwall, где homeproxy нет.
if [ -x /usr/bin/sing-box ]; then
    SB_version=$(/usr/bin/sing-box version 2>/dev/null | sed -n '1s/.*version v\{0,1\}\([0-9][0-9.]*\).*/\1/p')
    [ -n "$SB_version" ] && log_ok "Версия sing-box: $SB_version" || log_info "sing-box есть, версию определить не удалось"
else
    log_info "sing-box не установлен"
fi

# --- Наборы адресов fw4 -------------------------------------------------------
# Создаются там, где их используют: все три — при youtubeUnblock, bypass_ips —
# ещё и при homeproxy (bypass_homeproxy_ips.nft). Без них наборы пустые и
# ни на что не влияют; такие ненужные наборы удаляются ниже, после блока
# youtubeUnblock (drop_fw_ipset), — если в них нет адресов и на них не
# ссылаются свои правила: файлы в /etc/nftables.d/ переживают sysupgrade, и
# ссылка на несуществующий набор роняет весь fw4 reload.
#   dpi_ips      — youtubeUnblock: reject UDP/443 и очередь UDP на прочие порты
#                  (TCP/443 и UDP/443 идут в очередь к любым адресам)
#                  (наполняет fwlist-dpi.sh)
#   bypass_ips   — метка 0x64: эти адреса идут мимо homeproxy
#                  И обход очереди youtubeUnblock для UDP кроме 443 (наполняет fwlist-bypass.sh)
#   bypass_local — обход очереди youtubeUnblock по адресу ИСТОЧНИКА, отсюда
#                  match=src_net, а не dest_net
# Новый набор создаётся без loadfile и без файла: файл включения (loadfile)
# подключается вручную (LuCI: «Наборы IP-адресов» → «Файл включения»).
# Существующая секция не меняется: указанный в ней loadfile остаётся.
# Каталог — для загрузки файлов из LuCI (по умолчанию он в /etc/luci-uploads).
mkdir -p /etc/luci-uploads
FIREWALL_CONFIG_CHANGED=0

add_fw_ipset() {   # <имя> <match> <комментарий>
    local _name="$1" _match="$2" _cmt="$3" _h
    # секция с таким именем уже есть — оставляем как есть
    uci show firewall | grep -qF ".name='${_name}'" && return 0
    _h=$(uci add firewall ipset)
    uci set firewall."$_h".name="$_name"
    uci set firewall."$_h".match="$_match"
    uci set firewall."$_h".family="ipv4"
    uci set firewall."$_h".comment="$_cmt"
    FIREWALL_CONFIG_CHANGED=1
    log_ok "ipset $_name создан (без файла включения)"
}

# drop_fw_ipset <имя> — удалить набор, который этой сборке не нужен. Остаётся,
# если в нём есть адреса (entry или непустой loadfile) или на него ссылается
# правило: nft-файл или option ipset в fw4. Файл loadfile не удаляется.
drop_fw_ipset() {
    local _name="$1" _sec _file
    _sec=$(uci show firewall | grep -F ".name='${_name}'" | head -n 1 | cut -d. -f2)
    [ -n "$_sec" ] && [ "$(uci -q get "firewall.${_sec}")" = "ipset" ] || return 0
    _file=$(uci -q get "firewall.${_sec}.loadfile")
    if [ -n "$(uci -q get "firewall.${_sec}.entry")" ] || { [ -n "$_file" ] && [ -s "$_file" ]; }; then
        log_info "ipset $_name: этой сборке не нужен, но в нём есть адреса — оставлен"
        return 0
    fi
    if grep -qsE "@${_name}([^A-Za-z0-9_]|\$)" /etc/nftables.d/*.nft /usr/share/nftables.d/*/*.nft \
       || uci show firewall | grep -qE "\.ipset='!?${_name}([ ']|\$)"; then
        log_info "ipset $_name: этой сборке не нужен, но на него ссылается правило — оставлен"
        return 0
    fi
    uci delete "firewall.${_sec}"
    FIREWALL_CONFIG_CHANGED=1
    log_ok "ipset $_name удалён: в этой сборке его ничто не использует"
}

# Те же условия, что у блоков ниже и выше: /usr/bin/youtubeUnblock, /etc/init.d/homeproxy
YTB_SETS=0; [ -x "/usr/bin/youtubeUnblock" ] && YTB_SETS=1
BYPASS_SET=$YTB_SETS; [ -f "/etc/init.d/homeproxy" ] && BYPASS_SET=1
if [ "$YTB_SETS" = 1 ]; then
    add_fw_ipset dpi_ips      dest_net "youtubeUnblock"
fi
if [ "$BYPASS_SET" = 1 ]; then
    add_fw_ipset bypass_ips   dest_net "Bypass HomeProxy and youtubeUnblock"
fi
if [ "$YTB_SETS" = 1 ]; then
    add_fw_ipset bypass_local src_net  "Bypass youtubeUnblock"
fi

[ "$FIREWALL_CONFIG_CHANGED" = 1 ] && uci commit firewall && log_ok "Firewall сохранён"

run_cmd "Правка ruleset.uc" sed -i 's/meta l4proto { tcp, udp } flow offload @ft;/meta l4proto { tcp, udp } ct original packets ge 30 flow offload @ft;/' /usr/share/firewall4/templates/ruleset.uc
patch_check /usr/share/firewall4/templates/ruleset.uc 'ct original packets ge 30 flow offload @ft' "ruleset.uc"

if [ -x "/usr/bin/youtubeUnblock" ]; then
    run_cmd "Остановка youtubeUnblock" /etc/init.d/youtubeUnblock stop
    run_cmd "Отключение youtubeUnblock" /etc/init.d/youtubeUnblock disable
    # Метка и номер очереди — из настроек youtubeUnblock (packet_mark и
    # queue_num в /etc/config/youtubeUnblock): своей меткой youtubeUnblock
    # помечает отправленные им пакеты, и правила ниже должны совпадать с
    # ней. Пакет ставит правило на 0x8000, и с другой меткой (524288 —
    # обход для GL-iNet из issue #185) оно не срабатывало. Файл пишется
    # здесь: если метку или очередь потом поменять в LuCI, этот скрипт надо
    # запустить снова.
    # Метка в uci десятичная (youtubeUnblock читает её как %ld); ведущие
    # нули снимаются, иначе printf принял бы число за восьмеричное. Метка
    # пакета — 32 бита.
    YTB_MARK_RAW=$(uci -q get youtubeUnblock.youtubeUnblock.packet_mark)
    YTB_MARK=$(echo "${YTB_MARK_RAW:-32768}" | sed 's/^0*//; s/^$/0/')
    case "$YTB_MARK" in
    *[!0-9]*|???????????*) YTB_MARK=0 ;;
    esac
    [ "$YTB_MARK" -le 4294967295 ] || YTB_MARK=0
    YTB_MARK=$(printf '0x%x' "$YTB_MARK")
    if [ "$YTB_MARK" = 0x0 ]; then
        log_err "youtubeUnblock: packet_mark '$YTB_MARK_RAW' — не число от 1 до 4294967295, в правилах 0x8000"
        YTB_MARK=0x8000
    fi
    YTB_QUEUE=$(uci -q get youtubeUnblock.youtubeUnblock.queue_num)
    YTB_QUEUE=${YTB_QUEUE:-537}
    case "$YTB_QUEUE" in
    *[!0-9]*) YTB_QUEUE=-1 ;;
    esac
    if [ "$YTB_QUEUE" -lt 0 ] || [ "$YTB_QUEUE" -gt 65535 ]; then
        log_err "youtubeUnblock: queue_num — не число от 0 до 65535, в правилах 537"
        YTB_QUEUE=537
    fi
    log_info "youtubeUnblock: метка $YTB_MARK, очередь $YTB_QUEUE"
    cat << EOF > /usr/share/nftables.d/ruleset-post/537-youtubeUnblock.nft
#!/usr/sbin/nft -f
# This file will be applied automatically for nftables <table> <chain> position <number> <condition> <action>

# Drop (reject) UDP to dest port 443 to DPI IPs
add rule inet fw4 prerouting ip daddr @dpi_ips udp dport 443 reject with icmp port-unreachable

# DPI through youtubeUnblock
add chain inet fw4 youtubeUnblock { type filter hook postrouting priority mangle - 1; policy accept; }

# Packets of youtubeUnblock itself (its mark $YTB_MARK: fakes and resent
# originals) go out at once instead of waiting in the queue behind the packet
# being handled, so the fakes leave before the original
add rule inet fw4 youtubeUnblock meta mark and $YTB_MARK == $YTB_MARK counter return

# Exclusion of the guest network by tag (traffic will bypass the queue)
add rule inet fw4 youtubeUnblock meta mark 0x00000042 counter return

# Source IP in the bypass_local list: exit the chain
add rule inet fw4 youtubeUnblock ip saddr @bypass_local counter return

# TCP/443 and QUIC to any address, before the bypass_ips check: an address
# can be in bypass_ips and not in dpi_ips and still need the queue.
# youtubeUnblock picks connections by SNI itself (--sni-domains; for QUIC
# with --udp-filter-quic=parse), the rest pass through unchanged.
add rule inet fw4 youtubeUnblock tcp dport 443 ct original packets < 20 counter queue num $YTB_QUEUE bypass
add rule inet fw4 youtubeUnblock udp dport 443 ct original packets < 9 counter queue num $YTB_QUEUE bypass

# Destination IP in the bypass_ips list: exit the chain
add rule inet fw4 youtubeUnblock ip daddr @bypass_ips counter return

# Other UDP ports only to DPI IPs
add rule inet fw4 youtubeUnblock ip daddr @dpi_ips meta l4proto udp ct original packets < 9 counter queue num $YTB_QUEUE bypass

# Packets of youtubeUnblock (mark $YTB_MARK) are accepted at the start of
# output: a fake is out of state for conntrack and must not be dropped
insert rule inet fw4 output mark and $YTB_MARK == $YTB_MARK counter accept

# ...and at the start of mangle_output, before a proxy that takes the
# router's own UDP: homeproxy in tproxy mode marks every such packet without
# its own mark for sing-box (mark 101, route to lo). It would overwrite the
# mark of a fake or resent original, which then went into sing-box instead
# of the internet, and youtubeUnblock, no longer seeing its mark, queued and
# faked its own packets again.
insert rule inet fw4 mangle_output mark and $YTB_MARK == $YTB_MARK counter accept
EOF
    _RC=$?; [ $_RC -eq 0 ] && log_ok "Файл youtubeUnblock.nft записан" || log_err "Ошибка записи правил (exit: $_RC)"
    chmod 0644 /usr/share/nftables.d/ruleset-post/537-youtubeUnblock.nft
    # Перезапуск при падении: init пакета запускает youtubeUnblock без
    # respawn, и упавший процесс никто не поднимал — очередь 537 с bypass
    # пропускала трафик без обработки до перезагрузки или ручного старта.
    # procd перезапускает до 5 раз подряд (если процесс живёт меньше часа).
    if ! grep -q 'procd_set_param respawn' /etc/init.d/youtubeUnblock; then
        run_cmd "youtubeUnblock: перезапуск при падении" \
            sed -i '/procd_set_param stderr 1/a\	procd_set_param respawn' /etc/init.d/youtubeUnblock
    fi
    patch_check /etc/init.d/youtubeUnblock 'procd_set_param respawn' "init youtubeUnblock (respawn)"
    run_cmd "Включение youtubeUnblock" /etc/init.d/youtubeUnblock enable
else
    log_info "youtubeUnblock не установлен"
    # Файл пишет этот же скрипт; остаётся, если пакет удалили на живой системе.
    # Очередь 537 без youtubeUnblock никто не слушает.
    if [ -f /usr/share/nftables.d/ruleset-post/537-youtubeUnblock.nft ]; then
        run_cmd "Удаление 537-youtubeUnblock.nft (youtubeUnblock не установлен)" \
            rm -f /usr/share/nftables.d/ruleset-post/537-youtubeUnblock.nft
    fi
fi

# ByeDPI (пакет byedpi, forkop-mod при ytb=default): ciadpi запускает и
# останавливает forkop-mod сам, отдельная служба пакета ему мешает (при её
# автозапуске forkop-mod пишет предупреждение при каждом старте). В образе
# служба выключена (enabled 0 в /etc/config/byedpi), здесь снимается автозапуск.
if [ "$CURRENT_VARIANT" = "forkop" ] && ! forkop_v2 && [ -x /etc/init.d/byedpi ]; then
    if /etc/init.d/byedpi running >/dev/null 2>&1; then
        run_cmd "Остановка службы byedpi" /etc/init.d/byedpi stop
    fi
    if /etc/init.d/byedpi enabled >/dev/null 2>&1; then
        run_cmd "Автозапуск службы byedpi выключен (ciadpi запускает forkop-mod)" /etc/init.d/byedpi disable
    else
        log_info "Автозапуск службы byedpi уже выключен"
    fi
fi

# Ненужные этой сборке наборы — после удаления 537-youtubeUnblock.nft выше:
# пока файл есть, он ссылается на наборы
FIREWALL_CONFIG_CHANGED=0
[ "$YTB_SETS" = 1 ] || { drop_fw_ipset dpi_ips; drop_fw_ipset bypass_local; }
[ "$BYPASS_SET" = 1 ] || drop_fw_ipset bypass_ips
[ "$FIREWALL_CONFIG_CHANGED" = 1 ] && uci commit firewall && log_ok "Firewall сохранён"

# internet-detector
# Служба выключена: детектор работает в режиме «Web UI only» (mode 2) — rpcd
# запускает его, пока открыт LuCI, и он сам выходит через 30 с после закрытия
# страницы. В режиме «Service» (mode 1, так в конфиге пакета) индикатор лишь
# читает статус работающей службы, и без неё в LuCI навсегда «Undefined», а
# модули (публичный IP и т.п.) не запускаются. Поэтому mode 1 -> 2; выбранные
# вручную 0 (выключен) и 2 не трогаем.
[ -f "/etc/init.d/internet-detector" ] && {
    run_cmd "Отключение internet-detector" /etc/init.d/internet-detector disable
    run_cmd "Смена START на 99" sed -i 's/START=[0-9][0-9]/START=99/' /etc/init.d/internet-detector
    if [ "$(uci -q get internet-detector.config.mode)" = "1" ]; then
        uci -q set internet-detector.config.mode='2' && uci commit internet-detector \
            && log_ok "internet-detector: режим Service -> Web UI only (служба выключена)" \
            || log_err "internet-detector: не удалось переключить режим на Web UI only"
    fi
}

# attendedsysupgrade: сервер сборок (owut, LuCI) — по платформе.
# ImmortalWrt перенёс ASU на sysupgrade.kyarucloud.moe (так в его пакете
# attendedsysupgrade-common); прежний asu-2.kyarucloud.moe не отвечает
# (HTTP 530). Значение ставится через uci, а не заменой одного известного
# адреса sed'ом: тот молча ничего не делал, если в конфиге стоял третий адрес.
if [ -f /etc/config/attendedsysupgrade ]; then
    if [ "$NAME_VALUE" = "OpenWrt" ]; then
        ASU_URL="https://sysupgrade.openwrt.org"
    else
        ASU_URL="https://sysupgrade.kyarucloud.moe"
    fi
    if [ "$(uci -q get attendedsysupgrade.server.url)" = "$ASU_URL" ]; then
        log_ok "owut: сервер $ASU_URL уже задан"
    else
        run_cmd "Настройка owut ($NAME_VALUE): $ASU_URL" uci set attendedsysupgrade.server.url="$ASU_URL"
        uci commit attendedsysupgrade
    fi
else
    log_info "attendedsysupgrade не установлен, сервер owut не настраиваем"
fi

# AdGuardHome
if [ -x "/usr/bin/AdGuardHome" ] && [ -f "/etc/config/adguardhome" ]; then
    log_info "Настройка AdGuardHome"
    # stop — только если служба запущена (см. выше про первую загрузку)
    if /etc/init.d/adguardhome running >/dev/null 2>&1; then
        run_cmd "Остановка adguardhome" /etc/init.d/adguardhome stop
    fi
    run_cmd "Отключение adguardhome" /etc/init.d/adguardhome disable
    mkdir -p /opt/AdGuardHome
    run_cmd "chown /opt/AdGuardHome" chown -R root:root /opt/AdGuardHome
    run_cmd "chmod /opt/AdGuardHome" chmod 755 /opt/AdGuardHome

    grep -q '^adguardhome:' /etc/group || echo "adguardhome:x:853:" >> /etc/group
    grep -q '^adguardhome:' /etc/passwd || echo "adguardhome:x:853:853:AdGuard Home:/var/lib/adguardhome:/bin/false" >> /etc/passwd

    uci -q batch <<EOF
        set adguardhome.config.work_dir='/opt/AdGuardHome'
        set adguardhome.config.user='root'
        set adguardhome.config.group='root'
        commit adguardhome
EOF
    _RC=$?; [ $_RC -eq 0 ] && log_ok "UCI adguardhome применён" || log_err "Ошибка uci batch AdGuardHome (exit: $_RC)"

    # Конфиг новее бинарника (agh = номер выпуска старше пакета, или откат):
    # ветка 1.x пишет schema_version 35, бинарник 0.x такой конфиг не читает
    # и не запускается. Схема 35 отличается от 34 только номером (переход
    # 34→35 меняет поля лишь при запуске с --no-etc-hosts, init OpenWrt его
    # не передаёт), поэтому номер возвращается на 34. Прежний файл —
    # adguardhome.yaml.schema35. Другие сочетания не трогаются.
    _agh_yaml=/etc/adguardhome/adguardhome.yaml
    _agh_ver=$(/usr/bin/AdGuardHome --version 2>/dev/null | awk 'NR == 1 {sub(/^v/, "", $NF); print $NF}')
    if [ -f "$_agh_yaml" ] && [ "${_agh_ver%%.*}" = 0 ] && grep -q '^schema_version: 35$' "$_agh_yaml"; then
        cp -p "$_agh_yaml" "$_agh_yaml.schema35"
        if sed -i 's/^schema_version: 35$/schema_version: 34/' "$_agh_yaml" \
           && grep -q '^schema_version: 34$' "$_agh_yaml"; then
            log_ok "adguardhome.yaml: схема 35 → 34 для AdGuard Home $_agh_ver (копия — $_agh_yaml.schema35)"
        else
            log_err "adguardhome.yaml: не удалось сменить схему 35 → 34 — AdGuard Home $_agh_ver может не запуститься"
        fi
    fi

    mkdir -p /usr/lib/lua/luci/controller   # в образе 25.12 каталога нет
    cat << 'EOF' > /usr/lib/lua/luci/controller/adguardhome_net.lua
module("luci.controller.adguardhome_net", package.seeall)

function index()
	entry({"admin", "network", "adguardhome"}, call("redirectToAdGuardHome"), _("AdGuardHome"), 40)
end

function redirectToAdGuardHome()
	-- Серверный 302 вместо window.open: всплывающее окно блокируется
	-- браузером, если открывается не по касанию пользователя.
	local router_ip = luci.http.getenv("SERVER_ADDR")
	luci.http.redirect("http://" .. router_ip .. ":8080")
end
EOF
    _RC=$?; [ $_RC -eq 0 ] && log_ok "Контроллер LuCI создан" || log_err "Ошибка создания контроллера (exit: $_RC)"

    if [ "$CURRENT_VARIANT" = "clear" ]; then
        # clear — главный роутер: upstream DNS AGH задаётся в его настройках
        # вручную, серверы dnsmasq остаются (на них может ссылаться AGH, через
        # 127.0.0.1:54). Порт 53 AGH забирает, только когда он уже настроен:
        # без yaml AGH слушает лишь мастер на :3000, и с dnsmasq на :54 DNS
        # пропал бы у всей сети.
        if [ -f /etc/adguardhome/adguardhome.yaml ]; then
            run_cmd "Смена порта dnsmasq" uci set dhcp.@dnsmasq[0].port="54"
        elif [ "$(uci -q get dhcp.@dnsmasq[0].port)" != "54" ]; then
            log_info "clear: AGH ещё не настроен — dnsmasq остаётся на :53. Включить AGH: uci set dhcp.@dnsmasq[0].port='54'; uci commit dhcp; /etc/init.d/dnsmasq restart — и сразу пройти мастер AGH (порт 3000), DNS — порт 53"
        fi
        # dnsmasq не на :53 не сообщает клиентам DHCP свой адрес как DNS
        # (опция 6). 0.0.0.0 dnsmasq заменяет адресом интерфейса, к которому
        # подключён клиент: одна запись подходит для каждой сети. Секции, где
        # опция 6 уже задана или DHCP выключен, не меняются.
        for _sec in $(uci -q show dhcp | sed -n "s/^dhcp\.\([^.=]*\)=dhcp$/\1/p"); do
            [ "$(uci -q get dhcp."$_sec".ignore)" = "1" ] && continue
            _has6=0
            for _o in $(uci -q get dhcp."$_sec".dhcp_option); do
                case "$_o" in 6,*|option:dns-server,*) _has6=1 ;; esac
            done
            [ "$_has6" = 1 ] && continue
            run_cmd "DHCP $_sec: DNS — адрес роутера (опция 6)" uci add_list dhcp."$_sec".dhcp_option='6,0.0.0.0'
        done
    else
        run_cmd "Смена порта dnsmasq" uci set dhcp.@dnsmasq[0].port="54"
        run_cmd_ign "Удаление серверов dnsmasq" uci delete dhcp.@dnsmasq[0].server
    fi
    run_cmd "Сохранение dhcp" uci commit dhcp

    # Журнал AdGuard Home — в файл, а не в syslog (он забивает системный
    # журнал). Файл лежит в /tmp/log (он же /var/log, создаётся при каждой
    # загрузке), и этот каталог подключается в песочницу ujail на запись:
    # прежний /var/AdGuardHome.log из песочницы недоступен. Без ujail
    # работает так же.
    run_cmd "Журнал adguardhome → /tmp/log/AdGuardHome.log" \
        sed -i -e 's|--logfile syslog|--logfile /tmp/log/AdGuardHome.log|' \
               -e 's|--logfile /var/AdGuardHome.log|--logfile /tmp/log/AdGuardHome.log|' /etc/init.d/adguardhome
    patch_check /etc/init.d/adguardhome '--logfile /tmp/log/AdGuardHome.log' "adguardhome init (журнал)"
    uci -q del_list adguardhome.config.jail_mount_rw='/tmp/log'
    uci -q add_list adguardhome.config.jail_mount_rw='/tmp/log'
    run_cmd "Каталог журнала в песочнице adguardhome" uci commit adguardhome
    # --- Upstream DNS в AGH yaml ------------------------------------------
    # Зависит от варианта сборки:
    #   forkop, tachyon, tachyon2, podkop, netshift → 127.0.0.42:53 (DNS
    #                     inbound их sing-box или ядра tachyon)
    #   xray            → 127.0.0.1:5300 (DNS-вход Xray luci-app-xray: FakeDNS,
    #                     Fast/Secure DNS и правила доменов работают в нём)
    #   passwall, v2raya → 127.0.0.1:54 (dnsmasq). passwall2 при
    #                     dns_redirect=0 вписывает в dnsmasq свои правила:
    #                     по умолчанию — DNS-вход своего Xray (порт выбирается
    #                     при каждом запуске), адреса узлов — DNS провайдера.
    #                     v2rayA свой DNS на :53 при AGH не поднимает (порт
    #                     занят), а трафик всё равно разводит по сниффингу.
    #   clear           → не меняется: upstream задаётся в настройках AGH вручную
    #   homeproxy и остальные → 127.0.0.1:5333 (DNS-порт sing-box homeproxy)
    # Любой из этих адресов, оставшийся от прошлого варианта, заменяется на
    # нужный. Правим yaml напрямую: AGH хранит upstream только там, не в UCI.
    # AGH должен быть остановлен в этот момент (выше есть stop).
    # Меняется только пункт списка upstream_dns целиком: 127.0.0.1:54 стоит
    # ещё в local_ptr_upstreams и в правиле [/lan/arpa/local/]127.0.0.1:54,
    # их трогать нельзя. Повтор нужного адреса в списке не оставляется.
    AGH_YAML="/etc/adguardhome/adguardhome.yaml"
    case "$CURRENT_VARIANT" in
        forkop|tachyon|tachyon2|podkop|netshift) _AGH_EXPECTED='127.0.0.42:53' ;;
        xray)          _AGH_EXPECTED='127.0.0.1:5300' ;;
        passwall|v2raya) _AGH_EXPECTED='127.0.0.1:54' ;;
        clear)         _AGH_EXPECTED='' ;;
        *)             _AGH_EXPECTED='127.0.0.1:5333' ;;
    esac
    if [ -z "$_AGH_EXPECTED" ]; then
        log_info "AGH upstream не меняем ($CURRENT_VARIANT): задаётся в настройках AGH"
    elif [ -f "$AGH_YAML" ]; then
        # $1: файл; new — адрес для замены (пусто — только проверить наличие)
        agh_upstream() {
            awk -v new="$2" -v want="$_AGH_EXPECTED" -v q="'" '
                function val(s) { sub(/^[[:space:]]*-[[:space:]]*/, "", s); gsub(/[" \t]/, "", s); gsub(q, "", s); return s }
                /^[[:space:]]*upstream_dns:[[:space:]]*$/ { inb = 1; print; next }
                inb && /^[[:space:]]*-/ {
                    v = val($0)
                    if (new != "" && (v == "127.0.0.1:5333" || v == "127.0.0.42:53" || v == "127.0.0.1:5300" || v == "127.0.0.1:54")) {
                        if (done) next
                        sub(/-.*/, "- " new); v = new; done = 1
                    }
                    if (new == "" && v == want) found = 1
                    print; next
                }
                inb && !/^[[:space:]]*$/ { inb = 0 }
                { print }
                END { if (new == "") exit !found }
            ' "$1"
        }
        if agh_upstream "$AGH_YAML" "$_AGH_EXPECTED" > "$AGH_YAML.zz1" && [ -s "$AGH_YAML.zz1" ]; then
            cat "$AGH_YAML.zz1" > "$AGH_YAML"   # cat, а не mv: права и владелец файла остаются
        else
            log_err "adguardhome.yaml: не удалось заменить upstream DNS"
        fi
        rm -f "$AGH_YAML.zz1"
        if agh_upstream "$AGH_YAML" "" >/dev/null; then
            log_ok "AGH upstream → $_AGH_EXPECTED ($CURRENT_VARIANT)"
        else
            log_err "adguardhome.yaml upstream DNS: $_AGH_EXPECTED не найден в upstream_dns"
        fi
    else
        # Чистая прошивка без сохранённых настроек: yaml появится после мастера AGH
        log_info "AGH yaml не найден ($AGH_YAML): после первой настройки AGH укажите upstream DNS $_AGH_EXPECTED (или запустите сохранённую копию zz1)"
    fi
    # Настройки варианта — и без yaml: хозяин :53 всё равно AGH (dnsmasq выше перенесён на :54).
    if [ "$_AGH_EXPECTED" = '127.0.0.42:53' ] && [ "$CURRENT_VARIANT" = "forkop" ] && forkop_v2; then
        # forkop 2.x dnsmasq не трогает, а DNS клиентов (порт 53 с
        # интерфейсов источника) и самого роутера (127.0.0.1:53) забирает
        # себе nft-перенаправлением. Наш патч 002 (patches/feeds/forkop)
        # добавляет intercept_device_dns: с '0' запросы клиентов идут в AGH,
        # и он видит каждого; в forkop — только устройства из фильтров
        # секций, им нужен свой ответ. AGH отправляет запросы на 127.0.0.42:
        # там домены секций получают FakeIP, остальные отвечают DNS-серверы
        # forkop (правила «вне секций → роутер» на этом входе нет, петли
        # нет). FakeIP-соединения исключённых устройств патч 002 отправляет
        # напрямую. Без патча опция ни на что не влияет: клиенты в журнале
        # AGH видны как 127.0.0.1.
        # unmatched_dns_mode=router — для тех, кого forkop перехватывает
        # (устройства из фильтров, сам роутер): DNS вне секций — тоже через
        # AGH (его сокет помечен, повторно не перехватывается).
        uci -q set forkop.settings.intercept_device_dns='0' 2>/dev/null \
            && uci -q set forkop.settings.unmatched_dns_mode='router' 2>/dev/null \
            && uci commit forkop 2>/dev/null \
            && log_ok "forkop 2.x: intercept_device_dns=0 (AGH видит клиентов), unmatched_dns_mode=router"
    elif [ "$_AGH_EXPECTED" = '127.0.0.42:53' ] && [ "$CURRENT_VARIANT" != "tachyon2" ]; then
        # Сами они перенастраивают dnsmasq на 127.0.0.42 (dont_touch_dhcp=0), а хозяин :53 — AGH.
        # У tachyon2 UCI нет — та же настройка в его tachyon.yaml (блок tachyon 2 ниже).
        # tachyon перехватывает DNS только устройств со своей секцией.
        uci -q set "$CURRENT_VARIANT".settings.dont_touch_dhcp='1' 2>/dev/null \
            && uci commit "$CURRENT_VARIANT" 2>/dev/null \
            && log_ok "$CURRENT_VARIANT: dont_touch_dhcp=1 (AGH остаётся хозяином на :53)"
    fi
    # xray: AGH ходит прямо в DNS-вход Xray (:5300); passwall/v2raya — в dnsmasq (:54) с их правилами.

    run_cmd "Включение adguardhome" /etc/init.d/adguardhome enable
    run_cmd "Запуск adguardhome" /etc/init.d/adguardhome start
else
    log_info "AdGuardHome не найден"
    # Пункт меню Network → AdGuardHome (создаётся блоком выше) без AdGuard Home
    # ведёт на пустой порт 8080: убираем его, если он наш.
    _AGH_CTRL=/usr/lib/lua/luci/controller/adguardhome_net.lua
    if [ -f "$_AGH_CTRL" ] && grep -q 'redirectToAdGuardHome' "$_AGH_CTRL"; then
        if rm -f "$_AGH_CTRL"; then
            rm -f /tmp/luci-indexcache* /tmp/luci-modulecache/* 2>/dev/null
            log_ok "Пункт меню LuCI AdGuardHome удалён (AdGuard Home в прошивке нет)"
        else
            log_err "Не удалось удалить $_AGH_CTRL"
        fi
    fi
    # dnsmasq на :54 — настройка для AdGuard Home (блок выше). Она остаётся в
    # /etc/config/dhcp после прошивки с сохранением настроек на сборку без
    # AdGuard Home, и порт 53 тогда никто не слушает: у клиентов нет DNS.
    # На первой загрузке возвращаем порт по умолчанию; при ручном запуске
    # только сообщаем — другой DNS-сервер на :53 мог быть поставлен вручную.
    if [ "$(uci -q get dhcp.@dnsmasq[0].port)" = "54" ]; then
        if [ "$MODE" != "firstboot" ]; then
            log_info "dnsmasq на порту 54, AdGuard Home нет: вернуть порт 53 — uci delete dhcp.@dnsmasq[0].port; uci commit dhcp"
        elif uci -q delete dhcp.@dnsmasq[0].port && uci commit dhcp; then
            log_ok "dnsmasq возвращён на порт 53 (AdGuard Home в прошивке нет)"
        else
            log_err "Не удалось вернуть dnsmasq на порт 53"
        fi
    fi
fi

# Свои пункты меню LuCI (Lua-контроллеры) из /root/apps/luci-controllers/.
# Папка есть только на роутере (в репозитории её нет: там личные ссылки) и
# переживает sysupgrade через /etc/sysupgrade.conf. Копируются только те
# файлы, которых на роутере ещё нет: правки, сделанные на роутере, не
# затираются. Нужен Lua-рантайм LuCI (luci-lua-runtime / luci-compat).
# Пункты самих программ — adguardhome_net.lua и yacd.lua — пропускаются, если
# в прошивке нет AdGuard Home или sing-box: они вели бы на пустой порт.
LUCI_CTRL_SRC="/root/apps/luci-controllers"
LUCI_CTRL_DST="/usr/lib/lua/luci/controller"
if [ -d "$LUCI_CTRL_SRC" ]; then
    # Строка каталогом, а не списком файлов: новые файлы в папке попадут в
    # резервную копию сами. sysupgrade берёт каталог целиком через find.
    grep -qxE "$LUCI_CTRL_SRC/?" /etc/sysupgrade.conf 2>/dev/null \
        || { echo "$LUCI_CTRL_SRC" >> /etc/sysupgrade.conf && log_ok "$LUCI_CTRL_SRC добавлен в /etc/sysupgrade.conf"; }
fi
if ls "$LUCI_CTRL_SRC"/*.lua >/dev/null 2>&1; then
    if [ -f /usr/lib/lua/luci/dispatcher.lua ]; then
        mkdir -p "$LUCI_CTRL_DST"
        _CTRL_NEW=0
        for _ctrl in "$LUCI_CTRL_SRC"/*.lua; do
            _ctrl_name=$(basename "$_ctrl")
            case "$_ctrl_name" in
                adguardhome_net.lua) _CTRL_BIN=/usr/bin/AdGuardHome ;;
                yacd.lua)            _CTRL_BIN=/usr/bin/sing-box ;;
                *)                   _CTRL_BIN="" ;;
            esac
            if [ -n "$_CTRL_BIN" ] && [ ! -x "$_CTRL_BIN" ]; then
                log_info "Контроллер LuCI $_ctrl_name пропущен: нет $_CTRL_BIN"
            elif [ -f "$LUCI_CTRL_DST/$_ctrl_name" ]; then
                log_ok "Контроллер LuCI $_ctrl_name уже есть, не трогаем"
            elif cp "$_ctrl" "$LUCI_CTRL_DST/$_ctrl_name"; then
                chmod 644 "$LUCI_CTRL_DST/$_ctrl_name"
                log_ok "Контроллер LuCI $_ctrl_name скопирован"
                _CTRL_NEW=1
            else
                log_err "Не удалось скопировать контроллер LuCI $_ctrl_name"
            fi
        done
        [ "$_CTRL_NEW" = 1 ] && rm -f /tmp/luci-indexcache* /tmp/luci-modulecache/* 2>/dev/null
    else
        log_info "Свои контроллеры LuCI пропущены: нет Lua-рантайма LuCI"
    fi
fi

# forkop/tachyon/podkop/netshift: NTP мимо прокси. Штатная опция вставляет «udp dport
# 123 return» в цепочку mangle их nft-таблицы (у forkop и в mangle_output).
# Иначе NTP к адресам из списков прокси уходил бы в TPROXY — та же проблема,
# что была с ntpd на homeproxy.
for _pk in forkop tachyon podkop netshift; do
    [ -f "/etc/config/$_pk" ] || continue
    # tachyon2: /etc/config/tachyon — только от прежней версии, настройки — в tachyon.yaml (ниже)
    [ "$_pk" = "tachyon" ] && [ "$CURRENT_VARIANT" = "tachyon2" ] && continue
    # forkop 2.x: опции нет, NTP-серверы роутера он сам резолвит через
    # bootstrap DNS, а трафик роутера в секции не берёт без пункта «Система»
    if [ "$_pk" = "forkop" ] && forkop_v2; then
        log_info "forkop 2.x: exclude_ntp нет — пропуск"
        continue
    fi
    if [ "$(uci -q get "$_pk".settings.exclude_ntp)" = "1" ]; then
        log_ok "$_pk: exclude_ntp уже включён"
    elif uci -q set "$_pk".settings.exclude_ntp='1' && uci commit "$_pk"; then
        log_ok "$_pk: exclude_ntp=1 (NTP мимо прокси)"
    else
        log_err "$_pk: не удалось выставить exclude_ntp"
    fi
done

# forkop/tachyon/podkop/netshift + youtubeUnblock: QUIC мимо sing-box не пускаем.
# Эти пакеты отдают доменам из своих списков (и из секций «Исключение» — в
# netshift они тоже идут через FakeIP) адреса FakeIP 198.18.0.0/15. Правило
# youtubeUnblock «ip daddr @dpi_ips udp dport 443 reject» видит только настоящие
# адреса, поэтому QUIC клиента к FakeIP проходил бы в sing-box, а оттуда — в
# очередь 537 как обычный UDP, а не как QUIC. Штатная опция disable_quic
# ставит в sing-box правило reject для QUIC на входе tproxy: браузер сразу
# переходит на TCP, который youtubeUnblock обрабатывает. HTTP/3 при этом не
# используется и для остальных соединений через sing-box.
# Без youtubeUnblock (forkop-mod — у него свой Zapret, tachyon — desync ядра; forkop 2.x —
# если youtubeUnblock не выбран) опцию не трогаем.
if [ -x /usr/bin/youtubeUnblock ]; then
    for _pk in forkop tachyon podkop netshift; do
        [ -f "/etc/config/$_pk" ] || continue
        [ "$_pk" = "tachyon" ] && [ "$CURRENT_VARIANT" = "tachyon2" ] && continue
        if [ "$(uci -q get "$_pk".settings.disable_quic)" = "1" ]; then
            log_ok "$_pk: disable_quic уже включён"
        elif uci -q set "$_pk".settings.disable_quic='1' && uci commit "$_pk"; then
            log_ok "$_pk: disable_quic=1 (QUIC через FakeIP отклоняется, браузер идёт по TCP для youtubeUnblock)"
        else
            log_err "$_pk: не удалось выставить disable_quic"
        fi
    done
fi

# tachyon 2 (вариант tachyon2): настройки — в /etc/tachyon/tachyon.yaml, UCI у
# него нет (/etc/config/tachyon и tachyon.json прежних версий он сам переносит
# в этот файл, копия JSON — в backup-pre-yaml). Те же настройки, что у tachyon
# выше, ставятся в раздел router → settings:
#   dont_touch_dhcp — при AdGuard Home: хозяин :53 — он, upstream
#                     127.0.0.42:53 (блок AdGuardHome выше); без AGH tachyon
#                     сам направляет dnsmasq на 127.0.0.42;
#   exclude_ntp     — NTP мимо прокси;
#   disable_quic    — при youtubeUnblock (почему — выше).
# Файла ещё нет (первая загрузка без сохранённых настроек) или остался
# tachyon.json — файл создаёт сам tachyon командой config_plan: она читает
# настройки (и переносит прежние), печатает план и выходит, службу не
# запускает. Файл пишет tachyon: ключ раздела settings — строка «ключ:
# значение» с отступом 4 пробела, раздел — до строки с меньшим отступом.
# Правка — awk: меняются только эти строки, остальное остаётся как есть. Служба
# держит настройки в памяти и записала бы их поверх, поэтому при ручном запуске
# zz1 она останавливается на время записи (только если файл меняется); на
# первой загрузке её ещё нет — tachyon стартует после uci-defaults.
# Панель (порт listen_port, по умолчанию 1680) при выключенном входе
# (panel_auth_enabled) пускает без пароля клиентов с частных адресов, а адреса
# за WAN этого роутера тоже бывают частными. Правило
# fw4 tachyon_panel_wan отклоняет этот порт из зоны wan; оно стоит первым из
# правил, чтобы его не перекрыло правило, разрешающее вход с wan. Панель
# открывается по адресу LAN.
# tachyon2_settings <файл> <ключ=значение>... — печатает файл с этими значениями
# в router → settings. Код: 0 — что-то меняется, 1 — всё уже так, 2 — раздела нет.
tachyon2_settings() {
    _t2_f=$1; shift
    awk -v kv="$*" '
        function rest(  i) {
            for (i = 1; i <= n; i++) if (!(k[i] in seen)) { print "    " k[i] ": " v[k[i]]; seen[k[i]] = 1; ch = 1 }
        }
        BEGIN {
            n = split(kv, a, " ")
            for (i = 1; i <= n; i++) { p = index(a[i], "="); k[i] = substr(a[i], 1, p - 1); v[k[i]] = substr(a[i], p + 1) }
        }
        st == 2 && $0 != "" && $0 !~ /^    / { rest(); st = 3 }
        st == 2 && /^    [A-Za-z0-9_]+:/ {
            key = $0; sub(/^ +/, "", key); sub(/:.*/, "", key)
            if (key in v) {
                seen[key] = 1; cur = $0; sub(/^[^:]*: */, "", cur)
                if (cur != v[key]) { $0 = "    " key ": " v[key]; ch = 1 }
            }
        }
        { print }
        st == 1 && /^[^ ]/ { st = 0 }
        st == 0 && $0 == "router:" { st = 1 }
        st == 1 && $0 == "  settings:" { st = 2; found = 1 }
        END { if (st == 2) rest(); exit found ? (ch ? 0 : 1) : 2 }
    ' "$_t2_f"
}
# tachyon2_setting <файл> <ключ> — значение ключа из router → settings
tachyon2_setting() {
    awk -v key="$2" '
        st == 2 && $0 != "" && $0 !~ /^    / { exit }
        st == 2 && index($0, "    " key ":") == 1 { sub(/^[^:]*: */, ""); print; exit }
        st == 1 && /^[^ ]/ { st = 0 }
        st == 0 && $0 == "router:" { st = 1 }
        st == 1 && $0 == "  settings:" { st = 2 }
    ' "$1"
}
if [ "$CURRENT_VARIANT" = "tachyon2" ] && [ -x /usr/bin/tachyon ]; then
    T2_CONF=/etc/tachyon/tachyon.yaml
    if [ ! -s "$T2_CONF" ] || [ -f /etc/tachyon/tachyon.json ]; then
        mkdir -p /etc/tachyon
        _t2_had=0; [ -s "$T2_CONF" ] && _t2_had=1
        _t2_json=0; [ -f /etc/tachyon/tachyon.json ] && _t2_json=1
        TACHYON_DATA_DIR=/etc/tachyon /usr/bin/tachyon config_plan >/dev/null 2>&1
        if [ ! -s "$T2_CONF" ]; then
            log_err "tachyon 2: не удалось создать $T2_CONF (tachyon config_plan)"
        elif [ -f /etc/tachyon/tachyon.json ]; then
            log_info "tachyon 2: tachyon.json старше $T2_CONF, tachyon его не берёт"
        elif [ "$_t2_json" = 1 ]; then
            log_ok "tachyon 2: tachyon.json перенесён в $T2_CONF (копия — в backup-pre-yaml)"
        elif [ "$_t2_had" = 0 ]; then
            log_ok "tachyon 2: создан $T2_CONF"
        fi
    fi
    _t2_set="exclude_ntp=true"
    [ -x /usr/bin/AdGuardHome ] && _t2_set="$_t2_set dont_touch_dhcp=true"
    [ -x /usr/bin/youtubeUnblock ] && _t2_set="$_t2_set disable_quic=true"
    if [ -s "$T2_CONF" ]; then
        # shellcheck disable=SC2086  # пары ключ=значение — нарочно по словам
        tachyon2_settings "$T2_CONF" $_t2_set >/dev/null 2>&1
        _rc=$?
        if [ "$_rc" = 1 ]; then
            log_ok "tachyon 2: уже $_t2_set"
        elif [ "$_rc" = 0 ]; then
            _t2_run=0
            /etc/init.d/tachyon running >/dev/null 2>&1 && _t2_run=1
            [ "$_t2_run" = 1 ] && run_cmd "Остановка tachyon" /etc/init.d/tachyon stop
            # shellcheck disable=SC2086
            if tachyon2_settings "$T2_CONF" $_t2_set > "$T2_CONF.zz1" 2>/dev/null; [ -s "$T2_CONF.zz1" ] \
               && cat "$T2_CONF.zz1" > "$T2_CONF"; then   # cat, а не mv: права файла остаются
                log_ok "tachyon 2: $_t2_set"
            else
                log_err "tachyon 2: не удалось записать $T2_CONF"
            fi
            rm -f "$T2_CONF.zz1"
            [ "$_t2_run" = 1 ] && run_cmd "Запуск tachyon" /etc/init.d/tachyon start
        else
            log_err "tachyon 2: в $T2_CONF нет раздела router → settings, настройки не изменены"
        fi
    fi
    _t2_port=$(tachyon2_setting "$T2_CONF" listen_port 2>/dev/null)
    case "$_t2_port" in ''|*[!0-9]*) _t2_port=1680 ;; esac
    if uci -q show firewall | grep -q "^firewall\.[^.]*\.name='wan'$"; then
        _t2_fw=""
        [ "$(uci -q get firewall.tachyon_panel_wan)" = "rule" ] || { uci -q set firewall.tachyon_panel_wan=rule; _t2_fw=1; }
        for _kv in "name=Reject-tachyon-panel-wan" "src=wan" "proto=tcp" "dest_port=$_t2_port" "target=REJECT"; do
            [ "$(uci -q get "firewall.tachyon_panel_wan.${_kv%%=*}")" = "${_kv#*=}" ] && continue
            uci -q set "firewall.tachyon_panel_wan.${_kv%%=*}=${_kv#*=}"; _t2_fw=1
        done
        # первым из правил: номер первой секции rule среди всех секций
        _t2_first=$(uci -q show firewall | grep -E '^firewall\.[^.=]+=' | grep -n '=rule$' | head -n 1)
        if [ "${_t2_first#*:}" != "firewall.tachyon_panel_wan=rule" ] && [ -n "$_t2_first" ]; then
            uci -q reorder "firewall.tachyon_panel_wan=$(( ${_t2_first%%:*} - 1 ))"; _t2_fw=1
        fi
        if [ -z "$_t2_fw" ]; then
            log_ok "tachyon 2: порт панели $_t2_port из wan уже отклоняется"
        elif uci commit firewall; then
            log_ok "tachyon 2: порт панели $_t2_port из wan отклоняется (firewall.tachyon_panel_wan)"
        else
            log_err "tachyon 2: не удалось записать правило firewall.tachyon_panel_wan"
        fi
    else
        log_info "tachyon 2: зоны wan нет, правило для порта панели не нужно"
    fi
fi

# bandix-plus (clear): какие интерфейсы считать. Пакет ставит list iface 'br-lan';
# пока список не меняли, вместо него берутся устройства сетей из зон firewall:
# мосты и VLAN локальных сетей и WAN (для PPPoE — pppoe-<сеть>). Список,
# изменённый вручную, не трогается.
if [ -f /etc/config/bandix_plus ] && [ "$(uci -q get bandix_plus.general.iface)" = "br-lan" ]; then
    _bxp_devs=""
    for _net in $(uci -q show firewall | sed -n "s/^firewall\.[^.]*\.network=//p" | tr -d "'"); do
        case "$(uci -q get network."$_net".proto)" in
            pppoe) _dev="pppoe-$_net" ;;
            static|dhcp) _dev=$(uci -q get network."$_net".device) ;;
            *) continue ;;
        esac
        case "$_dev" in ''|@*) continue ;; esac
        case " $_bxp_devs " in *" $_dev "*) ;; *) _bxp_devs="$_bxp_devs $_dev" ;; esac
    done
    if [ -n "$_bxp_devs" ]; then
        uci -q delete bandix_plus.general.iface
        for _dev in $_bxp_devs; do
            uci -q add_list bandix_plus.general.iface="$_dev"
        done
        if uci commit bandix_plus; then
            log_ok "bandix-plus: интерфейсы$_bxp_devs"
        else
            log_err "bandix-plus: не удалось записать интерфейсы"
        fi
    else
        log_info "bandix-plus: в зонах firewall нет сетей с устройством, остаётся br-lan"
    fi
fi

# PPPoE: быстрее переподключаться после обрыва. По умолчанию pppd ждёт ответа
# провайдера на завершение сессии 6 с (два запроса по 3 с), а потом ищет его
# с паузами 5, 10 и 20 с. Здесь — один запрос (3 с) и паузы 2, 4 и 8 с.
# - lcp-max-terminate работает, когда обрыв заметил сам pppd (keepalive).
#   Если сессию закрыл провайдер (Modem hangup), этого ожидания нет вовсе.
# - padi_timeout — паузы и поиска провайдера (PADI), и запроса сессии (PADR).
# - keepalive не меняется, поэтому рабочая сессия рвётся не чаще. Он и решает,
#   когда обрыв замечен: '5 1' (по умолчанию) — через 5 с, '5 10' — через 50 с.
# Настройки ставятся только парой (первая без второй лишь сдвигает попытки):
# если одна из них уже задана или в pppd_options список uci из нескольких
# значений, интерфейс не трогается. Список из одного становится строкой.
# Удалять настройки бесполезно: следующий запуск поставит их снова. Прежнее
# поведение — lcp-max-terminate 2 в pppd_options и padi_timeout='5'.
_ppp_set=""
for _net in $(uci -q show network | sed -n "s/^network\.\([^.=]*\)\.proto='pppoe'\$/\1/p"); do
    [ -z "$(uci -q get "network.$_net.padi_timeout")" ] || continue
    case "$(uci -q show "network.$_net.pppd_options")" in
        *lcp-max-terminate*|*"' '"*) continue ;;
    esac
    _opts=$(uci -q get "network.$_net.pppd_options")
    uci set "network.$_net.pppd_options=${_opts:+$_opts }lcp-max-terminate 1"
    uci set "network.$_net.padi_timeout=2"
    _ppp_set="$_ppp_set $_net"
done
if [ -n "$_ppp_set" ]; then
    if uci commit network; then
        log_ok "PPPoE: быстрое переподключение после обрыва —$_ppp_set"
    else
        log_err "PPPoE: не удалось записать настройки переподключения"
    fi
fi

# SQM: diffserv4 и приоритеты на загрузке — скрипт cake_ctinfo.qos.
# Он лежит в прошивке (/usr/lib/sqm), в пакет sqm-scripts не входит, поэтому
# run.sh больше не патчится и apk upgrade sqm-scripts ничего не ломает.
if [ -f "/usr/lib/sqm/run.sh" ]; then
    log_info "Настройка SQM"

    # Прежние zz1 вставляли в run.sh загрузчик /opt/sqm_custom.conf. После
    # прошивки run.sh и так новый, а при ручном запуске на старой установке
    # загрузчик надо убрать: он перекрывал бы опции из LuCI.
    if grep -q "sqm_custom.conf" /usr/lib/sqm/run.sh; then
        sed -i '/# --- Load Custom Config (\/opt\/sqm_custom.conf) ---/,/^    fi$/d' /usr/lib/sqm/run.sh
        if grep -q "sqm_custom.conf" /usr/lib/sqm/run.sh; then
            log_err "Загрузчик /opt/sqm_custom.conf в run.sh не удалён"
        else
            log_ok "Загрузчик /opt/sqm_custom.conf удалён из run.sh"
        fi
    fi

    # /opt/sqm_custom.conf прежних zz1 → опции UCI (в LuCI: «Qdisc options»).
    # Переносим только в очереди, где свои опции ещё не заданы; файл
    # переименовывается, чтобы перенос не повторялся.
    if [ -f /opt/sqm_custom.conf ]; then
        cust_i=$(grep "^option iqdisc_opts" /opt/sqm_custom.conf | cut -d"'" -f2)
        cust_e=$(grep "^option eqdisc_opts" /opt/sqm_custom.conf | cut -d"'" -f2)
        for _q in $(uci -q show sqm | sed -n "s/^sqm\.\([^.=]*\)=queue$/\1/p"); do
            [ -z "$(uci -q get sqm.$_q.iqdisc_opts)$(uci -q get sqm.$_q.eqdisc_opts)" ] || continue
            [ -n "$cust_i" ] && uci set sqm.$_q.iqdisc_opts="$cust_i"
            [ -n "$cust_e" ] && uci set sqm.$_q.eqdisc_opts="$cust_e"
            # без этих флагов LuCI при сохранении формы удаляет опции
            uci set sqm.$_q.qdisc_advanced='1'
            uci set sqm.$_q.qdisc_really_really_advanced='1'
            log_ok "SQM $_q: опции из /opt/sqm_custom.conf перенесены в UCI"
        done
        uci commit sqm
        mv -f /opt/sqm_custom.conf /opt/sqm_custom.conf.migrated
    fi

    # piece_of_cake.qos у прежних zz1 и так работал как diffserv4 (через
    # загрузчик), cake_ctinfo.qos — то же самое плюс приоритеты на загрузке.
    if [ -f /usr/lib/sqm/cake_ctinfo.qos ]; then
        for _q in $(uci -q show sqm | sed -n "s/^sqm\.\([^.=]*\)=queue$/\1/p"); do
            if [ "$(uci -q get sqm.$_q.script)" = "piece_of_cake.qos" ]; then
                uci set sqm.$_q.script='cake_ctinfo.qos'
                log_ok "SQM $_q: piece_of_cake.qos → cake_ctinfo.qos"
            fi
        done
        uci commit sqm
    else
        log_err "Нет /usr/lib/sqm/cake_ctinfo.qos"
    fi

    if [ ! -d /sys/module/act_ctinfo ] && [ -z "$(find /lib/modules/$(uname -r) -name 'act_ctinfo.ko' 2>/dev/null)" ]; then
        log_info "kmod-sched-ctinfo не установлен: приоритеты будут только на отдаче"
    fi

    # Шаблон правил приоритета: все строки закомментированы, файл ничего не
    # делает, пока правила не включены. Свой файл с тем же именем не
    # трогается: /etc/nftables.d/ переживает sysupgrade.
    PRIO_NFT="/etc/nftables.d/10-priority-mangle.nft"
    if [ ! -f "$PRIO_NFT" ]; then
        mkdir -p /etc/nftables.d
        cat > "$PRIO_NFT" <<'NFT'
# Приоритеты для SQM (скрипт cake_ctinfo.qos, diffserv4). Уровни cake:
#   EF    → Voice       — высший, без очереди до 25% канала (игры, звонки)
#   AF21  → Video       — нормальный, преимущество до 50% канала
#   CS0   → Best Effort — низкий
#   LE    → Bulk        — наименьший (фоновые загрузки)
# ct mark = (DSCP << 26) | 0x01000000 сохраняет метку в соединении,
# cake_ctinfo.qos восстанавливает её для входящих пакетов (нужен
# kmod-sched-ctinfo). Значения: EF 0xb9000000, AF21 0x49000000,
# CS0 0x01000000, LE 0x05000000.
# Адреса — сети автора (VLAN 10, 20, 30 роутера в варианте clear).
# Раскомментируйте цепочку (на другой сети — замените адреса) и выполните
#   fw4 check && service firewall restart
#
#chain priority_mangle_prerouting_dscp {
#	type filter hook prerouting priority mangle; policy accept;
#	ip saddr 192.168.110.3 meta l4proto udp counter ip dscp set ef ct mark set 0xb9000000 return comment "Console UDP: Voice"
#	ip saddr 192.168.110.0/24 counter ip dscp set af21 ct mark set 0x49000000 return comment "LAN: Video"
#	ip saddr 192.168.130.0/24 counter ip dscp set cs0 ct mark set 0x01000000 return comment "Guest: Best Effort"
#	ip saddr 192.168.150.0/24 counter ip dscp set lephb ct mark set 0x05000000 return comment "Outdoor: Bulk"
#}
NFT
        _RC=$?; [ $_RC -eq 0 ] && log_ok "Шаблон $PRIO_NFT создан" || log_err "Ошибка создания $PRIO_NFT (exit: $_RC)"
    else
        log_ok "$PRIO_NFT уже существует, не трогаем"
    fi

    # Включена хотя бы одна очередь (не только первая в списке)
    if uci -q show sqm | grep -q "^sqm\.[^.]*\.enabled='1'\$"; then
        # Интерфейса очереди ещё нет (pppoe-wan до подключения при первой
        # загрузке) — SQM запустит hotplug sqm-scripts, когда он поднимется;
        # restart сейчас дал бы в журнале «SQM: ERROR: … does currently not exist»
        SQM_IFACES=""; SQM_MISSING=""
        for _q in $(uci -q show sqm | sed -n "s/^sqm\.\([^.]*\)\.enabled='1'\$/\1/p"); do
            _dev=$(uci -q get "sqm.${_q}.interface")
            [ -n "$_dev" ] || continue
            if [ -e "/sys/class/net/$_dev" ]; then SQM_IFACES="$SQM_IFACES $_dev"; else SQM_MISSING="$SQM_MISSING $_dev"; fi
        done
        if [ -n "$SQM_IFACES" ]; then
            run_cmd "Перезапуск SQM" /etc/init.d/sqm restart
        fi
        [ -z "$SQM_MISSING" ] || log_info "SQM на$SQM_MISSING запустится, когда интерфейс появится (hotplug sqm-scripts)"
    else
        /etc/init.d/sqm disable 2>/dev/null
    fi
else
    log_info "SQM не установлен"
fi

# Очистка временных файлов конфигурации
# -delete есть только в GNU find; в варианте switch findutils вырезан part3
find /etc/config/ -type f \( -name '*-opkg' -o -name '*apk-new' \) -exec rm -f {} + 2>/dev/null
log_info "Временные файлы удалены"

# FullCone NAT
if [ -f "/lib/modules/$(uname -r)/nft_fullcone.ko" ] || lsmod | grep -q nft_fullcone; then
    run_cmd "Включение FullCone NAT" uci set firewall.@defaults[0].fullcone='1'
    uci commit firewall
fi

# MPTCP
# Сам роутер Multipath TCP не использует (транзитный трафик устройств эта
# настройка не затрагивает), а мешает он так: Go 1.24+ (sing-box, Xray)
# по умолчанию слушает с MPTCP. MPTCP-соединение устройства из LAN
# (так делают, например, iPhone для сервисов Apple) попадает на вход
# redirect, а исходный адрес (SO_ORIGINAL_DST) ядро для MPTCP-сокета не
# отдаёт: соединение обрывается с «get redirect destination: operation not
# supported». Без MPTCP Go слушает обычный TCP, и устройство переходит на
# него само. Своя строка net.mptcp.enabled в sysctl.conf (например, = 1)
# не трогается; /etc/sysctl.conf сохраняется при перепрошивке.
if [ -f /proc/sys/net/mptcp/enabled ]; then
    if grep -q '^[[:space:]]*net\.mptcp\.enabled' /etc/sysctl.conf 2>/dev/null; then
        log_info "net.mptcp.enabled уже задан в /etc/sysctl.conf — оставлен как есть"
    else
        sed -i -e :a -e '/^\n*$/{$d;N;ba' -e '}' /etc/sysctl.conf
        echo -e "\n# MPTCP\nnet.mptcp.enabled = 0" >> /etc/sysctl.conf
        log_ok "MPTCP выключен"
    fi
fi

# TCP BBR
# Блок «# TCP BBR» этого скрипта пересоздаётся при каждом запуске: из него
# убираются строки со своими значениями (default_qdisc = fq_codel или fq,
# tcp_congestion_control = bbr), а «tcp_congestion_control = bbr» — и вне
# блока. Строка net.ipv4.tcp_congestion_control с другим значением (например,
# = cubic, в том числе исправленная внутри блока) не трогается, и блок тогда
# не добавляется: так от BBR отказываются насовсем — /etc/sysctl.conf
# сохраняется при перепрошивке.
if [ -f "/lib/modules/$(uname -r)/tcp_bbr.ko" ] || grep -q bbr /proc/sys/net/ipv4/tcp_available_congestion_control; then
    _SYSCTL_TMP="/tmp/zz1-sysctl.$$"
    if awk '
        /^[[:space:]]*#[[:space:]]*TCP BBR[[:space:]]*$/ { blk = 1; next }
        blk && /^[[:space:]]*-?net[.\/]core[.\/]default_qdisc[[:space:]]*=[[:space:]]*fq(_codel)?[[:space:]]*$/ { next }
        { blk = 0 }
        /^[[:space:]]*-?net[.\/]ipv4[.\/]tcp_congestion_control[[:space:]]*=[[:space:]]*bbr[[:space:]]*$/ { next }
        /^[[:space:]]*$/ { if (pb) next; pb = 1; print; next }
        { pb = 0; print }
    ' /etc/sysctl.conf > "$_SYSCTL_TMP" 2>/dev/null; then
        cat "$_SYSCTL_TMP" > /etc/sysctl.conf
    fi
    rm -f "$_SYSCTL_TMP"
    sed -i -e :a -e '/^\n*$/{$d;N;ba' -e '}' /etc/sysctl.conf
    _CC_OWN=$(sed -n 's/^[[:space:]]*-\{0,1\}net[./]ipv4[./]tcp_congestion_control[[:space:]]*=[[:space:]]*\([^[:space:]#]*\).*/\1/p' /etc/sysctl.conf | tail -n 1)
    if [ -n "$_CC_OWN" ]; then
        log_info "TCP BBR не включается: в /etc/sysctl.conf своя строка net.ipv4.tcp_congestion_control = $_CC_OWN"
    else
        echo -e "\n# TCP BBR\nnet.core.default_qdisc = fq_codel\nnet.ipv4.tcp_congestion_control = bbr" >> /etc/sysctl.conf
        log_ok "TCP BBR включён"
    fi
fi


[ -x "/etc/init.d/phy-leds" ] && run_cmd "Отключение phy-leds" /etc/init.d/phy-leds disable

# =========================================================
# SWITCH MODE
# =========================================================
if [ ! -f "$LOCK_FILE" ] && [ "$CURRENT_VARIANT" = "switch" ]; then
    log_info "Активация режима коммутатора"
    run_cmd_ign "Удаление lan"   uci delete network.lan
    run_cmd_ign "Удаление wan"   uci delete network.wan
    run_cmd_ign "Удаление wan6"  uci delete network.wan6

    RAW_PORTS=$(ls /sys/class/net/)
    EXCLUDE_PATTERN="^lo$|^sit|^tun|^br-|^wlan|^phy|^mon|^bond|^veth|^docker"
    if echo "$RAW_PORTS" | grep -qE "^p[0-9]+"; then
        FILTERED_PORTS=$(echo "$RAW_PORTS" | grep -vE "$EXCLUDE_PATTERN|^eth0$" | tr '\n' ' ')
    else
        FILTERED_PORTS=$(echo "$RAW_PORTS" | grep -vE "$EXCLUDE_PATTERN" | tr '\n' ' ')
    fi
    FILTERED_PORTS=$(echo $FILTERED_PORTS)

    uci set network.@device[0].name='br-lan'
    uci set network.@device[0].type='bridge'
    uci set network.@device[0].ports="$FILTERED_PORTS"
    # STP выключен: у коммутатора один uplink, колец нет. С STP мост Linux
    # держит каждый поднявшийся порт ~17 с в listening/learning (устройство
    # без сети после включения) и шлёт topology change, сбрасывающий таблицы
    # MAC. Если появятся два кабеля к одной сети (кольцо), включите stp='1'.
    uci set network.@device[0].stp='0'
    uci set network.@device[0].igmp_snooping='1'
    uci set network.@device[0].multicast_querier='1'
    uci set network.@device[0].ipv6='0'
    uci set network.lan=interface
    uci set network.lan.device='br-lan'
    uci set network.lan.proto='dhcp'
    uci set network.lan.ip6assign='0'
    uci set network.globals.packet_steering='2'
    run_cmd_ign "Удаление ULA" uci delete network.globals.ula_prefix

    uci set dhcp.lan.ignore='1'
    uci set dhcp.lan.dhcpv6='disabled'
    uci set dhcp.lan.ra='disabled'
    uci -q delete dhcp.odhcpd
    uci set dhcp.odhcpd=odhcpd
    uci set dhcp.odhcpd.disabled='1'
    run_cmd "Отключение odhcpd" /etc/init.d/odhcpd disable

    uci -q delete firewall.@zone[1]
    uci -q delete firewall.@forwarding[0]
    uci set firewall.@defaults[0].flow_offloading='1'
    uci set firewall.@defaults[0].flow_offloading_hw='1'
    uci set firewall.@zone[0].name='lan'
    uci set firewall.@zone[0].network='lan'
    uci set firewall.@zone[0].input='ACCEPT'
    uci set firewall.@zone[0].output='ACCEPT'
    uci set firewall.@zone[0].forward='ACCEPT'
    while uci -q delete firewall.@rule[0]; do :; done
    run_cmd_ign "Удаление dhcp.wan" uci delete dhcp.wan
    run_cmd "Сохранение switch" uci commit
fi

[ "$CURRENT_VARIANT" = "switch" ] && HOSTNAME_PATTERN="${ROUTER_MODEL_NAME}-${CURRENT_VARIANT}"

# =========================================================
# СИНХРОНИЗАЦИЯ ВРЕМЕНИ И БАННЕР
# =========================================================
# Аппаратные часы (RTC) читаются, только если системные заведомо неверны —
# раньше времени сборки (mtime /rom/etc/openwrt_release). При загрузке их уже
# прочитал sysfixtime, а RTC бывает неточным (на RB5009 сильно отстаёт) и
# переводил бы верные часы назад.
# Без RTC hwclock падает и даёт ложную ошибку в логе
BUILD_TIME=$(date -r /rom/etc/openwrt_release +%s 2>/dev/null)
if [ "$(date +%s)" -lt "${BUILD_TIME:-0}" ] && command -v hwclock >/dev/null 2>&1 &&
   { [ -e /dev/rtc0 ] || [ -e /dev/rtc ]; }; then
    run_cmd "Часы раньше времени сборки, чтение RTC" hwclock -s -u
fi

if ping -c 1 -W 1 8.8.8.8 >/dev/null 2>&1; then
    log_info "Интернет есть, принудительная NTP синхронизация"
    /etc/init.d/sysntpd stop 2>/dev/null
    # IP-литералы, а не имя: AdGuardHome перезапущен секундой раньше
    # и ещё не слушает :53, DNS у роутера в этот момент недоступен
    if ntpd -q -n -p 162.159.200.123 -p 162.159.200.1 -p 216.239.35.0 2>/dev/null; then
        log_ok "NTP синхронизировано"; NTP_OK=1
    else
        log_err "Ошибка ntpd"; NTP_OK=0
    fi
    /etc/init.d/sysntpd start 2>/dev/null
    CUR_YEAR=$(date +%Y)
    if [ "$NTP_OK" = "1" ] || { [ "$CUR_YEAR" -ge 2025 ] && [ "$CUR_YEAR" -le 2050 ]; }; then
        { [ -e /dev/rtc0 ] || [ -e /dev/rtc ]; } && hwclock -w -u 2>/dev/null && log_ok "RTC обновлён"
    else
        log_info "Часы недостоверны ($CUR_YEAR) — RTC не перезаписываем"
    fi
else
    /etc/init.d/sysntpd restart 2>/dev/null
    log_info "Пинг 8.8.8.8 пока не доступен"
fi

sleep 2

[ -f /etc/banner.bak ] || cp /etc/banner /etc/banner.bak
sed -i 's/W I R E L E S S/N E T W O R K/g' /etc/banner
sed -i "/Build Variant:/d; /Kernel Version:/d" /etc/banner

if [ -f "/etc/build_date" ]; then
    DATE_STR=$(cat /etc/build_date)
else
    CURRENT_YEAR=$(date +%Y)
    if [ "$CURRENT_YEAR" -ge 2025 ] && [ "$CURRENT_YEAR" -le 2050 ]; then
        DATE_STR=$(date +'%Y-%m-%d')
    else
        DATE_STR="***"
    fi
fi
echo " Kernel Version: $KERNEL_VERSION" >> /etc/banner
# Фиды: tag — коммиты релизного тега, repo — репозитория пакетов
# (поле feeds_latest); первая строка /etc/build_feeds пишется при сборке.
FEEDS_STR=$(head -n 1 /etc/build_feeds 2>/dev/null)
# Коммит репозитория oWRT-actions, из которого собрана прошивка
COMMIT_STR=$(head -c 7 /etc/build_commit 2>/dev/null)
echo " Build Variant: $CURRENT_VARIANT ($DATE_STR${FEEDS_STR:+, feeds: $FEEDS_STR}${COMMIT_STR:+, commit: $COMMIT_STR})" >> /etc/banner
log_ok "Баннер обновлён"

# Имя хоста — только на первой загрузке, чтобы ручной прогон не сбрасывал
# переименованный роутер обратно в шаблон
if [ "$MODE" = "firstboot" ]; then
    run_cmd "Установка hostname" uci set system.@system[0].hostname="$HOSTNAME_PATTERN"
    run_cmd "Сохранение system" uci commit system
    run_cmd "Установка commonname" uci set uhttpd.defaults.commonname="$HOSTNAME_PATTERN"
    uci commit uhttpd
else
    log_info "hostname/commonname не трогаем (maintenance)"
fi

FM_MENU="/usr/share/luci/menu.d/luci-app-filemanager.json"
if [ -f "$FM_MENU" ]; then
    sed -i "s/File Manager/Файловый менеджер/" "$FM_MENU"
    patch_check "$FM_MENU" 'Файловый менеджер' "filemanager menu"
else
    log_info "luci-app-filemanager не установлен, меню не правим"
fi

# --- Фикс mtime из будущего (иначе sysfixtime отбросит часы вперёд при загрузке) ---
# Область /etc выбрана верно: sysfixtime сканирует ровно её.
CUR_YEAR=$(date +%Y)
if [ "$CUR_YEAR" -ge 2025 ] && [ "$CUR_YEAR" -le 2050 ]; then
    MTIME_REF="/tmp/.zz1_mtime_ref"
    touch "$MTIME_REF"
    FUTURE=$(find /etc -type f -newer "$MTIME_REF")
    rm -f "$MTIME_REF"
    if [ -n "$FUTURE" ]; then
        echo "$FUTURE" | xargs touch
        log_ok "Исправлено mtime в будущем: $(echo "$FUTURE" | wc -l) файлов"
    else
        log_ok "Файлов с mtime в будущем нет"
    fi
else
    log_info "Часы не синхронизированы ($CUR_YEAR) — фикс mtime пропущен"
fi

# Копия скрипта для режима maintenance (ручной запуск, например после
# apk upgrade): на первой загрузке — из этой прошивки. Папка /root часто
# сохраняется через sysupgrade.conf, и без этого после прошивки оставалась
# бы копия от прежней сборки. Прежняя копия, если отличалась, — в .bak.
ZZ1_SELF="/etc/uci-defaults/zz1-final-offline-setup.sh"
ZZ1_COPY="/root/setup.sh"
if [ "$MODE" = "firstboot" ] && [ -f "$ZZ1_SELF" ]; then
    if [ -f "$ZZ1_COPY" ] && cmp -s "$ZZ1_SELF" "$ZZ1_COPY"; then
        log_ok "$ZZ1_COPY совпадает с этой прошивкой"
    else
        [ -f "$ZZ1_COPY" ] && cp -p "$ZZ1_COPY" "$ZZ1_COPY.bak"
        if cp "$ZZ1_SELF" "$ZZ1_COPY.zz1" && chmod 755 "$ZZ1_COPY.zz1" && mv -f "$ZZ1_COPY.zz1" "$ZZ1_COPY"; then
            log_ok "Копия скрипта для maintenance: $ZZ1_COPY"
        else
            rm -f "$ZZ1_COPY.zz1"
            log_err "Не удалось сохранить копию скрипта в $ZZ1_COPY"
        fi
    fi
fi

touch "$LOCK_FILE"

# Гарантированная запись лога перед уходом в фон
sync
log_info "Отложенная перезагрузка через 120 секунд (процесс в фоне)"
(sleep 120; sync; reboot) &

log_info "Настройка завершена. Количество ошибок в логе: $ERROR_COUNT"
exit 0
