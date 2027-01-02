#!/bin/sh
#=================================================
# Часть проверки, которая выполняется на виртуальном роутере (busybox ash).
# Запускает sh/vm-check.sh: vm-check-router.sh firstboot|service|detector|logs
#   firstboot — чем закончились uci-defaults и zz1;
#   service   — homeproxy с пробными настройками: запуск, DNS, соединение
#               клиента LAN, доступ к Clash API, счётчики трафика (и в
#               edge-panel), подписка, остановка и повторный запуск;
#   detector  — internet-detector с открытой страницей;
#   logs      — ошибки в журналах после всех проверок.
# Вывод: «ОШИБКА текст», «ВНИМАНИЕ текст», «ЕСТЬ/НЕТ проверка | итог»,
# последняя строка — ГОТОВО.
# Адреса и имена ниже существуют только внутри виртуальной машины.
#=================================================
RUN=/var/run/homeproxy
OUTIP=1.2.3.4       # «сервер в интернете»: отдельное сетевое пространство
bad()  { echo "ОШИБКА $*"; }
note() { echo "ВНИМАНИЕ $*"; }
yes()  { echo "ЕСТЬ $1 | $2"; }
no()   { echo "НЕТ $1 | $2"; bad "$1: $2"; }
u()    { uci -q "$@"; }
# ждать <секунд> <команда...>
wait_for() {
    _t=$1; shift
    while [ "$_t" -gt 0 ]; do
        "$@" >/dev/null 2>&1 && return 0
        _t=$((_t - 1)); sleep 1
    done
    return 1
}

firstboot() {
    _left=$(ls /etc/uci-defaults/ 2>/dev/null | tr '\n' ' ')
    if [ -z "$_left" ]; then yes "Скрипты uci-defaults" "выполнены все"
    else no "Скрипты uci-defaults" "не выполнились: $_left"; fi

    _log=/root/setup_log.txt
    if ! grep -q 'Настройка завершена' "$_log" 2>/dev/null; then
        no "zz1" "не дошёл до конца: $(tail -n 1 "$_log" 2>/dev/null)"
    else
        # Время с серверов NTP в виртуальной машине может быть недоступно
        _err=$(grep '\[ERR\]' "$_log" | grep -v 'ntpd')
        if [ -z "$_err" ]; then yes "zz1" "выполнен без ошибок"
        else
            echo "НЕТ zz1 | ошибок: $(echo "$_err" | wc -l)"
            echo "$_err" | sed 's/^/ОШИБКА zz1: /'
        fi
    fi
}

# Клиент LAN и «интернет» — сетевые пространства этой же машины. WAN
# переводится в этот «интернет»: sing-box выходит только через порт WAN.
net_up() {
    ip netns add lan; ip netns add inet
    ip link add v-lan type veth peer name eth0 netns lan
    ip link set v-lan master br-lan up
    ip -n lan addr add 192.168.1.50/24 dev eth0; ip -n lan link set eth0 up
    ip -n lan route add default via 192.168.1.1
    ip link add v-inet type veth peer name eth0 netns inet
    ip link set v-inet up
    ip -n inet addr add 192.0.2.2/24 dev eth0; ip -n inet addr add $OUTIP/32 dev eth0
    ip -n inet link set eth0 up; ip -n inet link set lo up
    ip -n inet route add default via 192.0.2.1
    uci -q delete network.wan6
    uci batch >/dev/null <<UCI
set network.wan.device='v-inet'
set network.wan.proto='static'
set network.wan.ipaddr='192.0.2.1'
set network.wan.netmask='255.255.255.0'
set network.wan.gateway='192.0.2.2'
set network.wan.dns='$OUTIP'
commit network
UCI
    /etc/init.d/network reload
    mkdir -p /tmp/inet /tmp/netns-lan
    echo "vm-check" > /tmp/inet/index.html
    head -c 65536 /dev/zero > /tmp/inet/64k
    printf '%s\n' 'fl=1' 'ip=192.0.2.1' 'loc=NL' > /tmp/inet/trace
    printf '%s\n' '! Title: vm-check' '||ads.example^' '@@||ok.ads.example^' > /tmp/inet/list.txt
    ip netns exec inet uhttpd -p $OUTIP:80 -h /tmp/inet
    # --local: на AAAA — пустой ответ, а не REFUSED
    ip netns exec inet dnsmasq -k -C /dev/null -R -h -u root -a $OUTIP -z -A "/#/$OUTIP" --local=/#/ >/dev/null 2>&1 &
    # resolv.conf клиента — роутер
    mkdir -p /etc/netns/lan; echo "nameserver 192.168.1.1" > /etc/netns/lan/resolv.conf
}
lan() { ip netns exec lan "$@"; }
ask() { lan nslookup "$1" 192.168.1.1 2>&1; }

settings() {
    /etc/init.d/homeproxy stop >/dev/null 2>&1
    uci batch >/dev/null <<UCI
set homeproxy.config.routing_mode='custom'
set homeproxy.config.main_node='nil'
set homeproxy.config.ipv6_support='0'
set homeproxy.config.log_level='info'
set homeproxy.config.traffic='1'
set homeproxy.routing.default_outbound='direct-out'
set homeproxy.routing.default_outbound_dns='d_up'
set homeproxy.dns.default_server='d_up'
set homeproxy.dns.lan_dns='1'
set homeproxy.dns.lan_dns_port='53'
set homeproxy.dns.journal='1'
set homeproxy.dns.fallback_mode='race'
add_list homeproxy.dns.fallback_server='d_tcp'
set homeproxy.d_up=dns_server
set homeproxy.d_up.label='Основной'
set homeproxy.d_up.enabled='1'
set homeproxy.d_up.type='udp'
set homeproxy.d_up.server='$OUTIP'
set homeproxy.d_up.server_port='53'
set homeproxy.d_up.outbound='direct-out'
set homeproxy.d_tcp=dns_server
set homeproxy.d_tcp.label='Резервный'
set homeproxy.d_tcp.enabled='1'
set homeproxy.d_tcp.type='tcp'
set homeproxy.d_tcp.server='$OUTIP'
set homeproxy.d_tcp.server_port='53'
set homeproxy.d_tcp.outbound='direct-out'
set homeproxy.n_ss=node
set homeproxy.n_ss.label='Узел 1'
set homeproxy.n_ss.type='shadowsocks'
set homeproxy.n_ss.address='$OUTIP'
set homeproxy.n_ss.port='8388'
set homeproxy.n_ss.shadowsocks_encrypt_method='aes-128-gcm'
set homeproxy.n_ss.password='vm-check'
set homeproxy.n_socks=node
set homeproxy.n_socks.label='Узел 2'
set homeproxy.n_socks.type='socks'
set homeproxy.n_socks.address='$OUTIP'
set homeproxy.n_socks.port='1080'
set homeproxy.n_socks.socks_version='5'
set homeproxy.r_ut=routing_node
set homeproxy.r_ut.label='Группа URLTest'
set homeproxy.r_ut.enabled='1'
set homeproxy.r_ut.node='urltest'
add_list homeproxy.r_ut.urltest_nodes='n_ss'
add_list homeproxy.r_ut.urltest_nodes='n_socks'
set homeproxy.r_fb=routing_node
set homeproxy.r_fb.label='Группа Fallback'
set homeproxy.r_fb.enabled='1'
set homeproxy.r_fb.node='fallback'
add_list homeproxy.r_fb.fallback_nodes='n_socks'
add_list homeproxy.r_fb.fallback_nodes='direct-out'
set homeproxy.rs_ag=ruleset
set homeproxy.rs_ag.label='Список AdGuard'
set homeproxy.rs_ag.enabled='1'
set homeproxy.rs_ag.type='remote'
set homeproxy.rs_ag.format='adguard'
set homeproxy.rs_ag.url='http://$OUTIP/list.txt'
set homeproxy.rs_own=ruleset
set homeproxy.rs_own.label='Свой список'
set homeproxy.rs_own.enabled='1'
set homeproxy.rs_own.type='list'
add_list homeproxy.rs_own.domain_suffix='node.example'
set homeproxy.dr_ag=dns_rule
set homeproxy.dr_ag.label='Блокировка'
set homeproxy.dr_ag.enabled='1'
set homeproxy.dr_ag.mode='default'
add_list homeproxy.dr_ag.rule_set='rs_ag'
set homeproxy.dr_ag.action='reject'
set homeproxy.dr_fb=dns_rule
set homeproxy.dr_fb.label='С резервом'
set homeproxy.dr_fb.enabled='1'
set homeproxy.dr_fb.mode='default'
add_list homeproxy.dr_fb.domain_suffix='back.example'
set homeproxy.dr_fb.action='route'
set homeproxy.dr_fb.server='d_up'
set homeproxy.dr_fb.fallback_mode='fallback_race'
add_list homeproxy.dr_fb.fallback_server='d_tcp'
set homeproxy.rr_own=routing_rule
set homeproxy.rr_own.label='Через группу'
set homeproxy.rr_own.enabled='1'
set homeproxy.rr_own.mode='default'
add_list homeproxy.rr_own.rule_set='rs_own'
set homeproxy.rr_own.outbound='r_fb'
set homeproxy.rr_in=routing_rule
set homeproxy.rr_in.label='Порт прокси'
set homeproxy.rr_in.enabled='1'
set homeproxy.rr_in.mode='default'
set homeproxy.rr_in.inbound='proxy'
add_list homeproxy.rr_in.domain='site.example'
set homeproxy.rr_in.action='reject'
set homeproxy.n_awg=node
set homeproxy.n_awg.label='AmneziaWG'
set homeproxy.n_awg.type='wireguard'
set homeproxy.n_awg.address='$OUTIP'
set homeproxy.n_awg.port='51820'
add_list homeproxy.n_awg.wireguard_local_address='10.99.0.2/32'
set homeproxy.n_awg.wireguard_private_key='AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA='
set homeproxy.n_awg.wireguard_peer_public_key='AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA='
set homeproxy.n_awg.wireguard_amnezia='Jc = 4
Jmin = 40
Jmax = 70
S1 = 20
H1 = 100-200'
set homeproxy.r_awg=routing_node
set homeproxy.r_awg.label='Узел AmneziaWG'
set homeproxy.r_awg.enabled='1'
set homeproxy.r_awg.node='n_awg'
commit homeproxy
UCI
}

answers() { ask "$1" | grep -q "$OUTIP"; }
# Проверки ниже повторяет wait_for. Список AdGuard скачивается после запуска, и
# homeproxy применяет его: DNS и соединения при этом ненадолго пропадают, а
# журнал подключается к sing-box заново. Поэтому блокировка — это отказ
# (REFUSED), а не молчание.
blocks()  { ask "$1" | grep -q REFUSED; }
dns_ok() {
    _bad=
    answers site.example || _bad="$_bad обычное имя;"
    answers a.back.example || _bad="$_bad правило с резервными серверами;"
    blocks ads.example || _bad="$_bad домен из списка AdGuard не заблокирован;"
    answers ok.ads.example || _bad="$_bad исключение @@ из списка AdGuard;"
    [ -z "$_bad" ]
}
pages_ok() {
    _page=$(lan curl -s -m 10 http://site.example/ 2>&1); _node=$(lan curl -s -m 20 http://node.example/ 2>&1)
    [ "$_page" = vm-check ] && [ "$_node" = vm-check ]
}
# Кнопка «Внешний адрес всех»: настоящий сайт отсюда недоступен, вместо него
# своя страница
exit_ok() {
    HP_NODE_TEST=/tmp/exit.json HP_NODE_TEST_PORT=5347 HP_NODE_TEST_NODES=n_socks \
        ucode -S /etc/homeproxy/scripts/generate_client.uc >/dev/null 2>&1
    echo 'direct-out exit' | sh /etc/homeproxy/scripts/node_test.sh /tmp/exit.json 5347 "http://$OUTIP/trace" /tmp/exit.out
    _exit=$(cat /tmp/exit.out)
    _dead=$(ubus call luci.homeproxy node_test '{"nodes":["n_socks"],"kind":"exit"}' | jsonfilter -e '@.results.n_socks.error')
    [ "$_exit" = 'direct-out exit 0 192.0.2.1 NL' ] && [ -n "$_dead" ]
}
# Правило для порта прокси запрещает site.example только там (клиенту LAN он
# открывается, см. pages_ok), остальное через порт идёт по другим правилам
inbound_ok() {
    _in=$(curl -s -m 10 --noproxy '' -x "socks5h://127.0.0.1:5330" http://site.example/ 2>&1)
    _other=$(curl -s -m 20 --noproxy '' -x "socks5h://127.0.0.1:5330" http://node.example/ 2>&1)
    [ "$_in" != vm-check ] && [ "$_other" = vm-check ]
}
journal_ok() {
    ask site.example >/dev/null; ask ads.example >/dev/null
    grep -q '"site.example"' $RUN/dns-journal.log && grep -q '"ads.example".*"blocked"' $RUN/dns-journal.log
}
# Принято через правило, группу Fallback и её второй узел («Напрямую»).
# Запрос нужен, чтобы sing-box прислал новые данные.
traffic_get() {
    lan curl -s -m 5 -o /dev/null http://site.example/
    _tr=$(ubus call luci.homeproxy traffic 2>/dev/null)
    set -- "$(echo "$_tr" | jsonfilter -e '@.rules.rr_own[0]')" "$(echo "$_tr" | jsonfilter -e '@.groups.r_fb[0]')" \
           "$(echo "$_tr" | jsonfilter -e '@.nodes["direct-out"][0]')"
    _rule=${1:-0}; _group=${2:-0}; _direct=${3:-0}
}
traffic_ok() {
    traffic_get
    for _v in "$_rule" "$_group" "$_direct"; do
        [ "$_v" -ge 65536 ] && [ "$_v" -lt 70000 ] || return 1
    done
}
traffic_kept() { traffic_get; [ "$_group" -ge 65536 ]; }
# Страница /edge/: счётчик nftables видит клиента LAN, хотя его соединение ведёт sing-box
panel_ok() {
    lan curl -s -m 5 -o /dev/null http://node.example/64k
    _pan=$(nft list set inet edge_panel down 2>/dev/null | sed -n 's/.*192\.168\.1\.50 counter packets [0-9]* bytes \([0-9]*\).*/\1/p')
    [ "${_pan:=0}" -ge 65536 ] && curl -s 'http://127.0.0.1/cgi-bin/edge-panel?live' | grep -q '"192\.168\.1\.50":\['
}
# Clash API без пароля: роутеру отвечает, а CORS для чужого сайта закрыт
# (WebSocket он не касается)
clash_ok() {
    _url=http://127.0.0.1:${1##*:}/configs
    [ "$(curl -s -m 5 -o /dev/null -w '%{http_code}' "$_url")" = 200 ] || return 1
    ! { curl -s -m 5 -D - -o /dev/null -H 'Origin: http://site.example' "$_url"
        curl -s -m 5 -D - -o /dev/null -X OPTIONS -H 'Origin: http://site.example' \
            -H 'Access-Control-Request-Method: PATCH' "$_url"; } | grep -qi '^access-control-allow-origin'
}
# Подписка с роутера: $1 — остаток трафика в имени первого узла. Ключи пробные
sub_update() {
    _q="encryption=mlkem768x25519plus.native.0rtt._ppTnvjqijpY4h-5qg1_Er_oV1ROQzyPhRMz1O9hVgE&security=reality&sni=example.com"
    # Без sing-box-extended (не скачался) узел с XHTTP был бы пропущен
    _q="$_q&pbk=tqhSkeDR6jsqC-BYCnZWBrdL33g705ba8tV5-ZboWTM&sid=ab&support-x25519mlkem768=true"
    if ubus call luci.homeproxy singbox_get_features | grep -q '"hp_has_xhttp": true'; then _q="$_q&type=xhttp&path=%2Fp&mode=auto"
    else _q="$_q&type=tcp"; fi
    cat > /www/vm-check-sub.txt <<SUB
socks://127.0.0.1:1080#Message
vless://11111111-2222-4333-8444-555555555555@sub.example.com:443?$_q#Sub1%7C$1
trojan://vm-check@sub.example.com:444?security=reality&sni=example.com&pbk=tqhSkeDR6jsqC-BYCnZWBrdL33g705ba8tV5-ZboWTM&type=tcp#Sub2
hysteria2://vm-check@sub.example.com:445?sni=example.com&obfs=salamander&obfs-password=a+b&mport=5000-6000#Sub3
SUB
    # Ссылка AmneziaWG из 3x-ui: файл конфигурации в base64
    if ubus call luci.homeproxy singbox_get_features | grep -q '"hp_has_amnezia": true'; then
        printf '%s\n' '[Interface]' 'PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=' \
            'Address = 10.99.0.2/32' 'MTU = 1380' 'S1 = 46' 'H1 = 100-200' '' '# Sub4' '[Peer]' \
            'PublicKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=' 'Endpoint = sub.example.com:446' |
            ucode -e 'import { stdin } from "fs"; print("vpn://", replace(b64enc(stdin.read("all")), /=+$/, ""), "\n");' \
            >> /www/vm-check-sub.txt
    fi
    /etc/homeproxy/scripts/update_subscriptions.uc >/dev/null 2>&1
}
sub_node() { u show homeproxy | sed -n "s/^homeproxy\.\(.*\)\.label='$1'\$/\1/p" | head -n 1; }
# Узел с новым именем остаётся на месте, сообщение сервера узлом не становится,
# настройки ссылки доходят до узла, конфигурация с ним проходит проверку
subscription() {
    u set homeproxy.subscription.update_via_proxy='1'
    u add_list homeproxy.subscription.subscription_url='http://127.0.0.1/vm-check-sub.txt'; u commit homeproxy
    sub_update 50GB; _n1=$(sub_node 'Sub1|50GB'); _n2=$(sub_node Sub2); _n3=$(sub_node Sub3); _n4=$(sub_node Sub4); _bad=
    if [ -z "$_n1" ] || [ -z "$_n2" ] || [ -z "$_n3" ]; then _bad=" узлы не добавлены;"
    else
        [ -z "$(sub_node Message)" ] || _bad="$_bad сообщение сервера стало узлом;"
        case $(u get "homeproxy.$_n1.vless_encryption") in mlkem768x25519plus.*) ;; *) _bad="$_bad нет шифрования VLESS;" ;; esac
        [ "$(u get "homeproxy.$_n2.tls_reality")" = 1 ] || _bad="$_bad нет REALITY у Trojan;"
        [ "$(u get "homeproxy.$_n3.hysteria_obfs_password")$(u get "homeproxy.$_n3.hysteria_hopping_port")" = 'a b5000:6000' ] || _bad="$_bad не те obfs или порты Hysteria2;"
        if grep -q '^vpn:' /www/vm-check-sub.txt; then
            [ "$(u get "homeproxy.$_n4.wireguard_amnezia" | tr '\n' ' ')" = 'S1 = 46 H1 = 100-200 ' ] || _bad="$_bad нет настроек AmneziaWG;"
        fi
        u set homeproxy.r_sub=routing_node; u set homeproxy.r_sub.label='Подписка'; u set homeproxy.r_sub.enabled='1'
        u set homeproxy.r_sub.node="$_n1"; u commit homeproxy
        sub_update 43GB
        [ "$(u get "homeproxy.$_n1.label")" = 'Sub1|43GB' ] || _bad="$_bad узел с новым именем не остался на месте;"
        /etc/init.d/homeproxy check_config >/dev/null 2>&1 || _bad="$_bad конфигурация с узлом не проходит проверку;"
    fi
    if [ -z "$_bad" ]; then yes "Подписка homeproxy" "настройки ссылок на месте, узел с новым именем остаётся"
    else no "Подписка homeproxy" "не так:$_bad $(grep SUBSCRIBE $RUN/homeproxy.log | tail -n 3 | cut -d']' -f2- | tr '\n' ' ')"; fi
    u delete homeproxy.r_sub; for _n in $_n1 $_n2 $_n3 $_n4; do u delete "homeproxy.$_n"; done
    u delete homeproxy.subscription.subscription_url; u commit homeproxy; rm -f /www/vm-check-sub.txt
}
hp_log() { grep -iE 'error|unable to|fatal|not found' $RUN/homeproxy.log 2>/dev/null | tail -n 3 | tr '\n' ' '; }

service() {
    [ -x /etc/init.d/homeproxy ] || { no "homeproxy" "не установлен"; return; }
    wait_for 60 pidof dnsmasq || note "dnsmasq не запущен"
    _dns0=$(u get dhcp.@dnsmasq[0].port)
    net_up 2>&1 | grep -v '^$' | sed 's/^/ВНИМАНИЕ сеть проверки: /'
    wait_for 20 curl -fs -m 2 -o /dev/null http://$OUTIP/ || { no "Сеть проверки" "http://$OUTIP не открывается с роутера"; return; }
    settings

    /etc/init.d/homeproxy enable
    /etc/init.d/homeproxy start >/tmp/start.log 2>&1
    if wait_for 60 pgrep -f 'sing-box.*run' && wait_for 40 answers site.example; then
        yes "homeproxy запускается" "$(sing-box version 2>/dev/null | sed -n '1s/^sing-box version //p')"
    else
        no "homeproxy запускается" "sing-box не работает или DNS не отвечает: $(hp_log)$(tail -n 2 $RUN/sing-box-c.log 2>/dev/null | tr '\n' ' ')$(tail -n 2 /tmp/start.log | tr '\n' ' ')"
        return
    fi

    if wait_for 45 dns_ok; then yes "DNS для LAN" "отвечает, список AdGuard блокирует, исключение действует"
    else no "DNS для LAN" "не так:$_bad"; fi

    wait_for 5 pages_ok
    if [ "$_page" != vm-check ]; then no "Соединение клиента LAN" "страница не открылась: $_page"
    elif ! grep -qE 'inbound/(redirect|tproxy|tun|mixed)' $RUN/sing-box-c.log; then no "Соединение клиента LAN" "прошло мимо sing-box"
    elif [ "$_node" != vm-check ]; then no "Соединение клиента LAN" "через группу Fallback не открылась (первый узел не отвечает): $_node"
    else yes "Соединение клиента LAN" "идёт через sing-box, группа Fallback перешла на второй узел"; fi

    if wait_for 10 inbound_ok; then yes "Правило по входу" "действует только на порт прокси"
    else no "Правило по входу" "через порт прокси — site.example: $_in, node.example: $_other"; fi

    # Без sing-box-extended (не скачался) трафик такого узла блокируется
    if ! ubus call luci.homeproxy singbox_get_features | grep -q '"hp_has_amnezia": true'; then note "узел AmneziaWG не проверен: ядро его не умеет"
    elif [ "$(jsonfilter -i $RUN/sing-box-c.json -e '@.endpoints[0].amnezia.h1')" = 100-200 ]; then yes "Узел AmneziaWG" "настройки дошли до sing-box, он их принял"
    else no "Узел AmneziaWG" "настроек нет в конфигурации sing-box"; fi

    if exit_ok; then yes "Внешний адрес узла" "адрес и страна прочитаны, узел без ответа отмечен"
    else no "Внешний адрес узла" "ответ сайта: $_exit, узел без ответа: $_dead"; fi

    if wait_for 20 journal_ok; then yes "Журнал DNS" "запросы и блокировки записаны"
    else no "Журнал DNS" "нет записи о запросе или блокировке"; fi

    _ctl=$(u get homeproxy.infra.clash_api_controller)
    if [ -z "$_ctl" ]; then note "Clash API не проверен: zz1 не задал адрес"
    elif clash_ok "$_ctl"; then yes "Clash API" "отвечает, CORS для других сайтов закрыт"
    else no "Clash API" "не отвечает или разрешает CORS любому сайту"; fi

    if [ ! -s $RUN/traffic.json ]; then
        note "счётчики трафика не проверены: $(grep 'Traffic counters' $RUN/homeproxy.log | tail -n 1 | cut -d']' -f2-)"
    else
        lan curl -s -m 20 -o /dev/null http://node.example/64k
        if ! wait_for 20 traffic_ok; then no "Счётчики трафика" "после 64 КиБ — правило: $_rule, группа: $_group, узел: $_direct"
        else
            ubus call luci.homeproxy traffic_reset '{"table":"rules","rows":["rr_own"]}' >/dev/null 2>&1; traffic_get
            if [ "$_rule" -lt 1000 ] && [ "$_group" -ge 65536 ]; then yes "Счётчики трафика" "правило, группа и узел считаются, сброс действует"
            else no "Счётчики трафика" "после сброса правила — правило: $_rule, группа: $_group"; fi
        fi
    fi

    if [ -x /usr/sbin/edge-panel ]; then
        # Метка сверенных часов: без NTP служба начала бы считать только через 10 минут
        mkdir -p /var/state; touch /var/state/dnsmasqsec; /etc/init.d/edge-panel restart >/dev/null 2>&1
        if wait_for 30 panel_ok; then yes "Трафик устройств в edge-panel" "клиент LAN считается и через sing-box"
        else no "Трафик устройств в edge-panel" "после 64 КиБ — счётчик клиента: $_pan"; fi
    fi

    subscription

    # Изменение настроек без перезапуска sing-box и перезагрузка правил firewall
    _pid=$(pgrep -f 'sing-box.*run' | head -n 1)
    uci set homeproxy.dr_fb.enabled='0'; uci commit homeproxy
    /etc/init.d/homeproxy reload >/dev/null 2>&1; /etc/init.d/firewall reload >/dev/null 2>&1
    if wait_for 30 answers site2.example && [ "$(lan curl -s -m 10 http://site2.example/)" = vm-check ]; then
        if [ "$_pid" = "$(pgrep -f 'sing-box.*run' | head -n 1)" ]; then yes "Применение настроек" "без перезапуска sing-box"
        else yes "Применение настроек" "работает, sing-box перезапущен"; fi
    else no "Применение настроек" "после reload соединения нет: $(hp_log)"; fi

    /etc/init.d/homeproxy stop >/dev/null 2>&1; sleep 3
    _bad=
    pgrep -f 'sing-box.*run' >/dev/null && _bad="$_bad sing-box работает;"
    nft list table inet fw4 2>/dev/null | grep -qE 'redirect to|tproxy' && _bad="$_bad правила перенаправления остались;"
    answers site.example || _bad="$_bad dnsmasq не отвечает на порту 53;"
    [ "$(u get dhcp.@dnsmasq[0].port)" = "$_dns0" ] || _bad="$_bad порт dnsmasq изменён;"
    if [ -z "$_bad" ]; then yes "Остановка homeproxy" "правила сняты, dnsmasq отвечает на порту 53"
    else no "Остановка homeproxy" "не так:$_bad"; fi

    # Для страниц LuCI служба должна работать
    uci set homeproxy.dr_fb.enabled='1'; uci commit homeproxy
    /etc/init.d/homeproxy start >/dev/null 2>&1
    wait_for 60 answers site.example || no "Повторный запуск homeproxy" "DNS не отвечает: $(hp_log)"
    [ ! -s $RUN/traffic.json ] || wait_for 10 traffic_kept || no "Счётчики трафика" "после остановки и запуска — группа: $_group"
}

# internet-detector в режиме «Web UI only»: страница открыта, ответ приходит
# через 4 с, и опрос страницы (сигнал экземпляру) не должен оборвать проверку
detector() {
    command -v internet-detector >/dev/null || { no "internet-detector" "не установлен"; return; }
    mkdir -p /tmp/inet/cgi-bin
    printf '#!/bin/sh\nsleep 4\nprintf "Status: 200 OK\\r\\n\\r\\nok"\n' > /tmp/inet/cgi-bin/slow
    chmod 755 /tmp/inet/cgi-bin/slow
    uci batch >/dev/null <<UCI
set internet-detector.config.mode='2'
set internet-detector.vmcheck=instance
set internet-detector.vmcheck.enabled='1'
set internet-detector.vmcheck.check_type='2'
set internet-detector.vmcheck.http_method='get'
add_list internet-detector.vmcheck.urls='http://$OUTIP/cgi-bin/slow'
set internet-detector.vmcheck.connection_timeout='5'
set internet-detector.vmcheck.mod_public_ip_enabled='0'
commit internet-detector
UCI
    _n=20; _st=
    while [ "$_n" -gt 0 ]; do
        _st=$(ubus call luci.internet-detector UIPoll 2>/dev/null | tr -d ' \t\n' | grep -o '{"instance":"vmcheck"[^}]*}')
        case "$_st" in *'"inet":0'*|*'"inet":1'*) break ;; esac
        _n=$((_n - 1)); sleep 1
    done
    case "$_st" in
        *'"inet":0'*) yes "internet-detector" "ответ через 4 с при открытой странице — «Подключено»" ;;
        *) no "internet-detector" "ответ через 4 с при открытой странице не засчитан: ${_st:-экземпляр не запустился}" ;;
    esac
    uci -q delete internet-detector.vmcheck; uci commit internet-detector
}

logs() {
    # Ошибки ucode (rpcd, uhttpd, скрипты) и падения программ
    _e=$(logread | grep -E 'Syntax error|Reference error|Type error|Runtime error|left-hand side|Unable to compile|segfault|Oops|Out of memory' |
         sed 's/^.*20[0-9][0-9] [a-z]*\.[a-z]* //' | sort | uniq -c | sort -rn | head -n 5)
    if [ -z "$_e" ]; then yes "Системный журнал" "ошибок ucode и падений программ нет"
    else
        echo "НЕТ Системный журнал | есть ошибки"
        echo "$_e" | sed 's/^ */ОШИБКА системный журнал: /'
    fi
    _e=$(hp_log)
    if [ -z "$_e" ]; then yes "Журнал homeproxy" "ошибок нет"; else no "Журнал homeproxy" "$_e"; fi
}

case "$1" in
    firstboot|service|detector|logs) "$1" ;;
    *) echo "vm-check-router.sh firstboot|service|detector|logs"; exit 2 ;;
esac
echo ГОТОВО
