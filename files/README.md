Все, что положите в эту директорию, будет в точности скопировано в корень файловой системы (/) прошивки в самом конце сборки, перезаписывая любые существующие файлы. Исключение — описания `README.md` (этот файл и `root/apps/README.md`): workflow их в образ не кладёт.
files: Корневая папка для кастомных файлов.
usr/bin/: Структура внутри files должна точно повторять путь в итоговой прошивки.

# Справочник изменений uci-defaults скрипта

Скрипт: `/etc/uci-defaults/zz1-final-offline-setup.sh`.

## 0. Режимы работы
| Режим | Когда | Лог |
|-------|-------|-----|
| `firstboot` | первая загрузка после прошивки (нет `/etc/zz1_setup_completed`), в том числе после прошивки с сохранением настроек | `/root/setup_log.txt` |
| `maintenance` | ручной запуск копии `/root/setup.sh`, например после `apk upgrade` | `/root/setup_log_maintenance.txt` |

Пометка **(firstboot)** ниже означает, что пункт выполняется только на первой загрузке.
В обоих режимах скрипт в конце создаёт `/etc/zz1_setup_completed` и перезагружает роутер через 120 секунд.
Lock-файл лежит в `/etc`, а не в `/root`: `/root` часто целиком вписан в `/etc/sysupgrade.conf`
(исключений этот файл не поддерживает), и lock переживал бы прошивку. Файл в `/etc` в бэкап не
попадает, поэтому после любой прошивки (с сохранением настроек или без) скрипт идёт как `firstboot`.
Старый `/root/.setup_completed` скрипт удаляет.

---

## 1. `/etc/config/firewall`
**Всегда:**
- Удаляется строка `option fullcone '1'`; если модуль `nft_fullcone` есть в ядре — `defaults.fullcone='1'` ставится обратно
- Создаются наборы адресов (ipset) fw4, если их ещё нет, — только там, где их используют: все три при установленном youtubeUnblock, `bypass_ips` ещё и при homeproxy:

| Имя | match | Назначение |
|-----|-------|------------|
| `dpi_ips` | `dest_net` | адреса для youtubeUnblock |
| `bypass_ips` | `dest_net` | исключения: метка `0x64` (мимо homeproxy) и пропуск очереди youtubeUnblock для UDP кроме 443 (порт 443 идёт в очередь всегда) |
| `bypass_local` | `src_net` | пропуск очереди youtubeUnblock по адресу источника |

  Все наборы `family 'ipv4'`. Новый набор создаётся пустым, без `loadfile`: файл включения подключается вручную (LuCI: «Наборы IP-адресов» → «Файл включения»), сам файл скрипт не создаёт.
  Существующая секция не меняется: указанный в ней `loadfile` остаётся. Создаётся только каталог `/etc/luci-uploads` (туда LuCI загружает файлы).
- Набор, который сборке не нужен (нет youtubeUnblock, для `bypass_ips` — нет и homeproxy), удаляется. Остаётся, если в нём есть адреса (`entry` или непустой loadfile) или на него ссылается правило (`@имя` в `/etc/nftables.d/*.nft`, `/usr/share/nftables.d/*/*.nft`, `option ipset` в fw4); тогда в журнале — почему оставлен. Файл loadfile не удаляется.

**Если homeproxy НЕ установлен:**
- Удаляются include-секции `homeproxy_post`, `homeproxy_forward`, `homeproxy_input` (остаются после sysupgrade с другого варианта)

**Только в режиме `switch` (firstboot):**
- Удаляется вся зона WAN (`zone[1]`) и правило `forwarding[0]`
- Удаляются все `rule` секции
- В зоне LAN устанавливается `input/output/forward = ACCEPT`
- Включается `flow_offloading='1'` и `flow_offloading_hw='1'`

**Чтобы откатить ipset:** `uci delete firewall.cfgXXXXXX` (id смотреть в `uci show firewall | grep ipset`), затем `uci commit firewall`.

## 2. `/etc/config/system`
**Всегда:**
```
option zonename 'Europe/Moscow'
option log_size '1024'            ← системный журнал в памяти, КБ; только если было 128 или не задано.
                                    Если задан log_file, это и предел размера файла
```
**(firstboot):**
```
option hostname 'R6S-oWRT'        ← <модель>-oWRT / -iWRT; в switch: <модель>-switch
```

**Чтобы откатить:**
```sh
uci set system.@system[0].zonename='UTC'
uci set system.@system[0].hostname='OpenWrt'
uci set system.@system[0].log_size='256'   # любое своё число, кроме 128: его zz1 снова заменит
uci commit system
```

## 3. `/etc/config/uhttpd`
**(firstboot):**
```
option commonname 'R6S-oWRT'      ← имя в самоподписанном сертификате HTTPS
```

**Чтобы откатить:**
```sh
uci set uhttpd.defaults.commonname='OpenWrt'
uci commit uhttpd
```

## 4. `/etc/config/dhcp`
**Если установлен AdGuardHome:**
- `dnsmasq[0].port` меняется с `53` на `54` — dnsmasq уступает порт 53 AdGuardHome
- Удаляется список `server` у dnsmasq (если был)

**Вариант `clear` с AdGuardHome** (главный роутер; upstream DNS AGH задаётся
в его настройках вручную):
- `dnsmasq[0].port` → `54`, только если AGH уже настроен (есть
  `/etc/adguardhome/adguardhome.yaml`). Без yaml AGH слушает только мастер
  первой настройки на порту 3000, и с dnsmasq на 54 DNS не стало бы у всей
  сети; тогда dnsmasq остаётся на 53, а zz1 пишет в лог команду переноса,
  после которой сразу проходится мастер AGH (DNS — порт 53)
- список `server` у dnsmasq не удаляется (на dnsmasq может ссылаться AGH,
  через `127.0.0.1:54`)
- в каждую секцию DHCP (кроме выключенных, `ignore='1'`), где нет опции 6,
  добавляется `list dhcp_option '6,0.0.0.0'`: dnsmasq не на порту 53 не
  сообщает клиентам свой адрес как DNS-сервер, а `0.0.0.0` он заменяет
  адресом интерфейса, к которому подключён клиент

**Если AdGuardHome в прошивке нет, а `dnsmasq[0].port` равен `54`** (настройки
сохранены при прошивке со сборки с AdGuardHome):
- firstboot — опция `port` удаляется, dnsmasq снова слушает порт 53 (иначе
  порт 53 никто не обслуживает)
- maintenance — только запись в лог с командой возврата: другой DNS-сервер
  на порту 53 мог быть установлен вручную

**Только в режиме `switch` (firstboot):**
- `lan.ignore = '1'` — отключает выдачу DHCP на LAN
- `lan.dhcpv6 = 'disabled'`, `lan.ra = 'disabled'`
- `odhcpd.disabled = '1'`, сервис odhcpd отключается
- Удаляется секция `dhcp.wan`

**Чтобы откатить (если AGH удалён):**
```sh
uci set dhcp.@dnsmasq[0].port='53'
uci commit dhcp
```

## 5. `/etc/config/network`
**`switch` (firstboot):**
- Удаляются интерфейсы `lan`, `wan`, `wan6`
- Все физические порты собираются в мост `br-lan` (IGMP snooping, multicast querier, без IPv6; STP выключен —
  у коммутатора один uplink, а с STP каждый поднявшийся порт ~17 с не пропускает трафик)
- `lan` получает адрес по DHCP, `packet_steering='2'`, ULA-префикс удаляется

**Интерфейсы PPPoE (`proto='pppoe'`, любой вариант):** быстрее переподключаться после обрыва.
- `pppd_options='lcp-max-terminate 1'` — ответа на завершение оборванной сессии pppd ждёт 3 с, а не 6.
  Свои опции pppd остаются, эта дописывается к ним. Если сессию закрыл сам провайдер
  (`Modem hangup` в журнале), этого ожидания нет и без настройки
- `padi_timeout='2'` — повторные запросы к провайдеру при подключении (и поиск, и запрос сессии)
  идут через 2, 4 и 8 с, а не через 5, 10 и 20 с. Если ответа нет 14 с (было 35), pppd начинает
  подключение заново

После долгого обрыва связь возвращается в среднем на несколько секунд раньше, а наибольшее
ожидание короче. Отдельный обрыв может и затянуться на несколько секунд: моменты попыток
сдвинулись.

`keepalive` не меняется, поэтому рабочая сессия рвётся не чаще. От него зависит, когда обрыв
замечен: `5 1` (по умолчанию) — через 5 с, `5 10` — через 50 с. Чем больше это время, тем меньше
заметен выигрыш: он только в завершении сессии (3 с) и в паузах между запросами (до 12 с).

Настройки ставятся только вместе. Если `lcp-max-terminate` или `padi_timeout` уже заданы (или в
`pppd_options` список uci из нескольких значений), интерфейс не трогается. Список из одного
значения становится строкой, на работу это не влияет.

**Чтобы откатить** (для интерфейса `wan`; удалённые настройки zz1 поставит снова, поэтому задаются
прежние значения; свои опции в `pppd_options`, если они есть, нужно оставить в строке):
```sh
uci set network.wan.pppd_options='lcp-max-terminate 2'; uci set network.wan.padi_timeout='5'
uci commit network; ifup wan
```

## 6. AdGuardHome
**Если есть `/usr/bin/AdGuardHome` и `/etc/config/adguardhome`:**
- `/etc/config/adguardhome`:
```
option work_dir '/opt/AdGuardHome'
option user 'root'
option group 'root'
```
- Создаются группа и пользователь `adguardhome` (uid/gid 853), если их нет
- `/etc/adguardhome/adguardhome.yaml`, если бинарник AGH ветки 0.x, а конфиг записан веткой 1.x (`schema_version: 35`): номер схемы возвращается на 34 (схемы отличаются только номером), прежний файл — `adguardhome.yaml.schema35`. Без этого AGH 0.x с таким конфигом не запускается
- `/etc/init.d/adguardhome`: `--logfile syslog` (или `/var/AdGuardHome.log` прежних версий) → `--logfile /tmp/log/AdGuardHome.log` — журнал в файл, а не в syslog
- `/etc/config/adguardhome`: `list jail_mount_rw '/tmp/log'` — каталог журнала доступен для записи из песочницы ujail
- `/etc/adguardhome/adguardhome.yaml` — upstream DNS зависит от варианта (yaml правится, только если он есть: на чистой прошивке без сохранённых настроек он появляется после мастера AGH, и zz1 пишет в лог адрес, который нужно указать; настройки варианта ниже выставляются и без yaml):
  - `forkop`, `tachyon`, `podkop`, `netshift` → `127.0.0.42:53` (DNS-вход их ядра), плюс `<вариант>.settings.dont_touch_dhcp='1'`
  - `tachyon2` → тоже `127.0.0.42:53`; `dont_touch_dhcp` ставится в его `tachyon.yaml` (раздел 11)
  - tachyon сам перенаправляет DNS на свой вход только у устройств, для которых есть своя секция (фильтр устройств): их запросы AGH не видит, остальных клиентов видит
  - forkop 2.x вместо `dont_touch_dhcp` (опции нет: dnsmasq он не трогает) получает `forkop.settings.intercept_device_dns='0'` (наш патч 002) и `forkop.settings.unmatched_dns_mode='router'`. Без перехвата запросы клиентов идут в AGH, и он видит каждого; AGH пересылает их на `127.0.0.42:53`, где домены секций получают FakeIP, а остальные отвечают DNS-серверы forkop (правило «вне секций → роутер» на этом входе не действует, петли нет). Запросы на чужой DNS (8.8.8.8 и т.п.) патч тоже отправляет в AGH. Перехватываются только устройства из фильтров секций (им нужен ответ по адресу клиента) и сам роутер; их DNS вне секций с `router` уходит в AGH. FakeIP-соединения исключённых устройств патч 002 отправляет через sing-box напрямую. Без патча (сборка без `apply_patches`) опция ни на что не влияет, и клиенты в журнале AGH видны как `127.0.0.1`. forkop 2.x отличается от forkop-mod (ветка 1.x) по опции `unmatched_dns_mode` в `/usr/share/forkop/default-config`
  - `xray` → `127.0.0.1:5300` (DNS-вход Xray luci-app-xray)
  - `passwall`, `v2raya` → `127.0.0.1:54` (dnsmasq): passwall2 при `dns_redirect=0` вписывает в dnsmasq свои правила (по умолчанию — DNS-вход своего Xray, порт которого выбирается при каждом запуске); v2rayA при занятом AGH порте 53 свой DNS не поднимает
  - `clear` → не меняется: upstream задаётся в настройках AGH вручную
  - остальные → `127.0.0.1:5333` (DNS homeproxy sing-box)
  - адрес, оставшийся от другого варианта (любой из четырёх), заменяется. Меняется только пункт списка `upstream_dns` целиком: `local_ptr_upstreams` и правило `[/lan/arpa/local/]127.0.0.1:54` не трогаются
- `/usr/lib/lua/luci/controller/adguardhome_net.lua` — пункт меню `Network → AdGuardHome` (редирект на `http://IP_роутера:8080`)

**Если AdGuardHome нет:** `adguardhome_net.lua`, созданный zz1 (в нём есть
`redirectToAdGuardHome`), удаляется вместе с кешем меню LuCI: пункт вёл бы
на пустой порт 8080.

**Чтобы откатить:**
```sh
uci set adguardhome.config.work_dir='/var/lib/adguardhome'
uci commit adguardhome
rm /usr/lib/lua/luci/controller/adguardhome_net.lua
```

## 7. homeproxy
**Если установлен (`/etc/init.d/homeproxy`, в том числе Re:HomeProxy):**
- `/etc/homeproxy/scripts/firewall_post.ut`: строка
  `const dns_hijacked = uci.get('dhcp', '@dnsmasq[0]', 'dns_redirect') || '0'`
  заменяется на `const dns_hijacked = '1'` — homeproxy не трогает правила dnsmasq.
  Только при установленном AdGuardHome; без него строка не меняется
- Доработки патчей 010 и 011 проверяются по меткам в файлах: если пакет
  собран без патчей или обновлён из фида (zz1 запускают и после
  `apk upgrade`), в файлы вписывается тот же код, что и в патчах; если
  доработка уже есть, файл не трогается. Повторный запуск ничего не меняет.
- Clash API (панель YACD на `:9090`):
  - luci-app-homeproxy: в `/etc/homeproxy/scripts/generate_client.uc` нет
    `clash_api_controller` → вписывается код патча 010 (чтение опций
    `clash_api_controller` / `clash_api_ui` / `clash_api_secret` /
    `clash_api_origin` (101) и блок
    `config.experimental.clash_api`); строка `clash_api: {...}` прежних
    версий zz1 удаляется. В `/etc/init.d/homeproxy` нет `clash_api_ui` →
    после первой строки `procd_add_jail_mount "/etc/TZ"` (клиент)
    вписывается подключение каталога панели в ujail;
  - затем задаются опции `homeproxy.infra.clash_api_controller='0.0.0.0:9090'`
    и `homeproxy.infra.clash_api_ui='/opt/yacd'`, если адрес ещё не задан
    (свой адрес или `clash_api_secret` не перезаписываются);
  - Re:HomeProxy (вариант `rehomeproxy`): блок `clash_api` у него уже есть с
    `127.0.0.1:9090` — адрес меняется на `0.0.0.0:9090` и добавляется
    `external_ui: '/opt/yacd'`. Список источников (CORS) у него не задаётся.
- Include-секции fw4 `homeproxy_forward` / `homeproxy_input` (в том числе
  Re:HomeProxy): в `/etc/init.d/homeproxy` нет `: > "$RUN_DIR/fw4_forward.nft"`
  → перед `ucode "$HP_DIR/scripts/firewall_pre.uc"` вписывается код патча 011
  (пустые `fw4_forward.nft`, `fw4_input.nft`, `fw4_post.nft`). Вызовы
  `update_firewall_rules.sh` прежних версий zz1 убираются из init, сам
  скрипт удаляется; секции добавляются, если их удалил этот скрипт.
- `/etc/nftables.d/bypass_homeproxy_ips.nft` (если нет): цепочка ставит метку `0x64` пакетам к адресам из `@bypass_ips`

**Если НЕ установлен:** файл `/etc/nftables.d/bypass_homeproxy_ips.nft` удаляется.

**Чтобы проверить, что доработки на месте:**
```sh
grep -c 'clash_api_controller' /etc/homeproxy/scripts/generate_client.uc
grep -n 'clash_api_ui\|fw4_forward.nft' /etc/init.d/homeproxy
```

## 8. Панель YACD (вместе с homeproxy)
- `/opt/yacd/index.html` — заглушка «YACD ещё не установлена» (с меткой `/opt/yacd/.stub`), чтобы sing-box не качал панель сам
- `/usr/bin/yacd-install.sh` + задание cron `*/10` в `/etc/crontabs/root`: когда появится интернет, качает YACD-meta в `/opt/yacd` и снимает себя из cron
- `/opt/yacd` добавляется в `/etc/sysupgrade.conf`
- `/usr/lib/lua/luci/controller/yacd.lua` — пункт меню `Network → YACD` (редирект на `http://IP_роутера:9090/ui/`)

## 9. `/usr/share/nftables.d/ruleset-post/537-youtubeUnblock.nft`
**Если `/usr/bin/youtubeUnblock` существует** — файл перезаписывается целиком:
- reject UDP/443 к адресам `@dpi_ips` (клиент переходит с QUIC на TCP)
- метка и номер очереди берутся из настроек youtubeUnblock (`packet_mark`, `queue_num`; по умолчанию 32768 = `0x8000`
  и 537). Пакет ставит правило на `0x8000`, и с другой меткой (например 524288 из issue #185 пакета для GL-iNet)
  оно не срабатывало. Если метку или очередь потом поменять в LuCI, zz1 надо запустить снова
- цепочка `youtubeUnblock` по порядку: пропуск пакетов, которые youtubeUnblock отправляет сам (с его меткой: они
  уходят сразу, а не ждут в очереди за обрабатываемым пакетом, и порядок отправки сохраняется); пропуск гостевой сети (метка `0x42`) и `@bypass_local` (по адресу источника);
  очередь NFQUEUE для TCP/443 и UDP/443 (QUIC) к **любым** адресам; пропуск `@bypass_ips` (по адресу назначения);
  очередь для UDP на прочие порты к `@dpi_ips`.
  Порт 443 идёт в очередь до проверки `@bypass_ips`: адрес может быть в `@bypass_ips` и не быть в `@dpi_ips`.
  Какие соединения обрабатывать, приложение решает само по SNI (`--sni-domains`), остальные пропускает без
  изменений. В очередь уходят только первые пакеты соединения (TCP — 20, UDP — 8).
  Для QUIC по SNI фильтрует только режим `--udp-filter-quic=parse`; при `all` youtubeUnblock обрабатывает начало
  всех QUIC-соединений
- в начале `output` — приём пакетов с меткой youtubeUnblock: для conntrack они вне состояния и не должны отбрасываться
- в начале `mangle_output` — то же самое, до прокси, который забирает UDP самого роутера: homeproxy в режиме tproxy
  ставит такому UDP без своей метки метку 101 и заворачивает его в sing-box. Он перезаписывал метку пакетов
  youtubeUnblock: они уходили в sing-box, а не в WAN, а youtubeUnblock, не видя своей метки, снова брал свои же
  пакеты в очередь

В `/etc/init.d/youtubeUnblock` добавляется `procd_set_param respawn` (если его ещё нет): init пакета
запускает программу без перезапуска, и после падения очередь 537 (с `bypass`) пропускала трафик без
обработки до перезагрузки. procd перезапускает до 5 раз подряд, если процесс живёт меньше часа.

**Если НЕ установлен** — файл удаляется (очередь 537 никто не слушает).

**ByeDPI** (forkop-mod, пакет `byedpi` при `ytb=default` или `ytb=byedpi`): автозапуск службы
`/etc/init.d/byedpi` выключается (в образе служба уже выключена: `enabled '0'`
в `/etc/config/byedpi`). `ciadpi` запускает и останавливает сам forkop-mod;
при включённом автозапуске службы он пишет предупреждение при каждом старте.

**Чтобы проверить текущее содержимое:**
```sh
cat /usr/share/nftables.d/ruleset-post/537-youtubeUnblock.nft
```

## 10. `/usr/share/firewall4/templates/ruleset.uc`
**Всегда:**
- Строка `meta l4proto { tcp, udp } flow offload @ft;`
- Меняется на `meta l4proto { tcp, udp } ct original packets ge 30 flow offload @ft;`

Смысл: flow offload включается только после 30 пакетов, давая youtubeUnblock время обработать начало соединения.

forkop-mod после каждой перезагрузки fw4 добавляет к этому правилу в работающем наборе `ct mark 0` (`nft replace rule`); условие `ct original packets ge 30` при этом остаётся только с его патчем 002 (`patches/README.md`).

**Чтобы откатить:**
```sh
sed -i 's/ct original packets ge 30 flow offload @ft/flow offload @ft/' /usr/share/firewall4/templates/ruleset.uc
```

## 11. Прочие сервисы
- **Passwall2** (вариант `passwall`, firstboot): `dns_redirect='0'`, `enabled='1'`. В обоих режимах: `remote_dns='127.0.0.1:53'`, который ставили прежние версии zz1, меняется на `1.1.1.1` (удалённый DNS ходит через узел, адрес роутера там недоступен), опции passwall 1 `dns_shunt`, `china_dns`, `adblock` удаляются
- **luci-app-xray** (вариант `xray`, firstboot, только если в `xray_core` остались значения пакета по умолчанию: GeoIP direct `cn`, bypassed `geosite:cn`, Fast DNS не задан): они заменяются на GeoIP direct `ru` (IPv4 и IPv6), `geosite:category-ru` и Fast DNS `77.88.8.8:53`; Forwarded/Blocked domain rules не трогаются. Если нет `/usr/share/xray/geoip.dat` или `geosite.dat`, в лог пишется ошибка
- **forkop, tachyon, podkop, netshift** (если есть `/etc/config/forkop`, `/etc/config/tachyon`, `/etc/config/podkop` или `/etc/config/netshift`): `<пакет>.settings.exclude_ntp='1'` — NTP мимо прокси (кроме forkop 2.x: опции нет, NTP-серверы роутера он резолвит через bootstrap DNS, а трафик роутера в секции не берёт без пункта «Система»); если установлен youtubeUnblock — ещё `<пакет>.settings.disable_quic='1'`: QUIC клиента к адресам FakeIP (198.18.0.0/15) не попадает под правило `reject` youtubeUnblock и шёл бы через sing-box в очередь 537, а так sing-box его отклоняет и браузер идёт по TCP
- **tachyon 2** (вариант `tachyon2`): UCI у него нет, настройки — в `/etc/tachyon/tachyon.yaml` (прежние `/etc/config/tachyon` и `tachyon.json` он переносит туда сам, копия JSON — в `backup-pre-yaml`). Если файла ещё нет или остался `tachyon.json`, файл создаёт `tachyon config_plan` (читает и переносит настройки и выходит, службу не запускает). В раздел `router` → `settings` ставятся `exclude_ntp: true`, при AdGuard Home — `dont_touch_dhcp: true`, при youtubeUnblock — `disable_quic: true` (смысл — как у пунктов выше); остальное в файле не меняется. Правит awk: ключ раздела — строка «ключ: значение» с отступом 4 пробела, так файл пишет сам tachyon; служба, если работает (ручной запуск), останавливается на время записи и запускается снова — только когда файл меняется. Правило fw4 `firewall.tachyon_panel_wan` (первым из правил) отклоняет из зоны `wan` порт панели (`listen_port`, по умолчанию 1680): при выключенном входе (`panel_auth_enabled`) панель без пароля пускает клиентов с частных адресов, а за WAN роутера адреса тоже бывают частными. Панель открывается по адресу LAN (пункт LuCI «Службы → Tachyon» ведёт туда же)
- **internet-detector**: сервис отключается, `START=99`; режим «Service» (`internet-detector.config.mode='1'`, так в конфиге пакета) меняется на «Web UI only» (`'2'`): без работающей службы в режиме Service индикатор в LuCI навсегда «Undefined», а в Web UI only детектор запускается, пока открыт LuCI. Выбранные вручную `0` и `2` не меняются
- **phy-leds**: сервис отключается
- **Прерывания сетевых портов NanoPi R6S** (не zz1, а `/etc/hotplug.d/iface/25-irq-affinity`; драйвер `r8125`, очереди `eth1-0`…): при подъёме любой сети `eth0` закрепляется за ядром 3, очереди `eth1` и `eth2` — за ядрами 4–7. На других устройствах файл ничего не делает. Ветку R6S в штатном `/etc/hotplug.d/net/40-net-smp-affinity` убирает сборка: он не знает имён очередей `eth1-0` и задерживал события на 24 с. Своя раскладка — правкой этого файла: `/etc/rc.local` выполняется раньше, чем поднимется последняя сеть
- **bandix-plus** (сейчас в сборке отключён; вариант `clear`, если в `bandix_plus.general.iface` всё ещё `br-lan` из пакета): список интерфейсов заменяется устройствами сетей из зон firewall — `device` у сетей `static` и `dhcp`, `pppoe-<сеть>` у PPPoE (сети `dhcpv6` и псевдонимы `@…` пропускаются). Так считаются все VLAN и мосты локальных сетей и WAN. Список, изменённый вручную, не трогается
- **SQM** (если установлен, вариант `clear`). Скрипт очередей `/usr/lib/sqm/cake_ctinfo.qos` лежит в прошивке
  (`files/usr/lib/sqm/`), в пакет sqm-scripts не входит, поэтому `run.sh` не патчится и `apk upgrade` его не затирает:
  - во всех очередях `script='piece_of_cake.qos'` меняется на `cake_ctinfo.qos` (прежние zz1 и так превращали
    piece_of_cake в diffserv4 через `/opt/sqm_custom.conf`)
  - загрузчик `/opt/sqm_custom.conf`, вставленный в `/usr/lib/sqm/run.sh` прежними zz1, удаляется
  - если `/opt/sqm_custom.conf` есть — его строки переносятся в `iqdisc_opts`/`eqdisc_opts` очередей, где свои опции ещё
    не заданы (плюс `qdisc_advanced='1'`, `qdisc_really_really_advanced='1'`, иначе LuCI сотрёт опции при сохранении),
    файл переименовывается в `/opt/sqm_custom.conf.migrated`
  - `/etc/nftables.d/10-priority-mangle.nft` создаётся, если его нет: шаблон правил приоритета, все строки закомментированы
  - если модуля `act_ctinfo` нет — запись в лог (приоритеты останутся только на отдаче)
  - SQM перезапускается, если включена хотя бы одна очередь, иначе сервис отключается. Если интерфейса очереди ещё нет (`pppoe-wan` до подключения при первой загрузке), перезапуска для неё нет: SQM запустит hotplug sqm-scripts, когда интерфейс поднимется (в журнале — строка INFO)

  **Что делает `cake_ctinfo.qos`.** Это `piece_of_cake.qos` с опциями `diffserv4 dual-srchost` на отдаче и
  `diffserv4 dual-dsthost ingress` на загрузке (опции из LuCI «Qdisc options» идут после и перекрывают их).
  Фильтр на входе WAN перед перенаправлением в IFB выполняет
  `action ctinfo dscp 0xfc000000 0x01000000`: DSCP, сохранённый правилом nftables в `ct mark` соединения, ставится
  и входящим пакетам, поэтому загрузка делится по тем же уровням, что и отдача. Без `kmod-sched-ctinfo` фильтр
  ставится без ctinfo, как в piece_of_cake.

  Опцию `nat` добавляет сам sqm-scripts (`defaults.sh`), скрипт её не убирает: cake делит канал между
  устройствами по адресам до NAT. Чтобы делить по соединениям, в «Qdisc options» обеих сторон вписывается
  `nonat`.

  Если на том же интерфейсе уже стоит `clsact` (его ставит bandix-plus для своих программ eBPF), qdisc
  `ingress` рядом с ним ядро не создаёт. Тогда фильтр перенаправления в IFB добавляется к `clsact`, а при
  остановке SQM снимается отдельно: фильтр, оставшийся после удаления IFB, отбрасывал бы весь входящий трафик.

  С включённым flow offload (Firewall → Routing/NAT Offloading) SQM работает не полностью: пакеты соединения
  идут мимо правил nftables, и DSCP на отдаче не ставится, а на PPPoE загрузка обходит и SQM — без ограничения
  скорости. Соединения, которые взял на себя порт (аппаратный offload), до SQM не доходят вовсе. Скрипт пишет
  об этом ошибку в журнал. zz1 в варианте `clear` offload не включает.

  | Уровень cake | DSCP | `ct mark` |
  |--------------|------|-----------|
  | Voice — высший, без очереди до 25% канала | EF | `0xb9000000` |
  | Video — нормальный, преимущество до 50% | AF21 | `0x49000000` |
  | Best Effort — низкий | CS0 | `0x01000000` |
  | Bulk — наименьший | LE | `0x05000000` |

  Правила из шаблона (`/etc/nftables.d/10-priority-mangle.nft`; адреса — сети автора: VLAN 10, 20, 30 роутера
  в варианте clear, на другой сети их нужно заменить; `comment` — последним, после `return`):
```
chain priority_mangle_prerouting_dscp {
	type filter hook prerouting priority mangle; policy accept;
	ip saddr 192.168.110.3 meta l4proto udp counter ip dscp set ef ct mark set 0xb9000000 return comment "Console UDP: Voice"
	ip saddr 192.168.110.0/24 counter ip dscp set af21 ct mark set 0x49000000 return comment "LAN: Video"
	ip saddr 192.168.130.0/24 counter ip dscp set cs0 ct mark set 0x01000000 return comment "Guest: Best Effort"
	ip saddr 192.168.150.0/24 counter ip dscp set lephb ct mark set 0x05000000 return comment "Outdoor: Bulk"
}
```
  Проверка: `fw4 check && service firewall restart`; `tc filter show dev <wan> ingress` — есть `ctinfo`;
  `tc -s qdisc show dev ifb4<wan>` — под нагрузкой пакеты во всех четырёх колонках.

  **Чтобы откатить:** `uci set sqm.<очередь>.script='piece_of_cake.qos'; uci commit sqm; service sqm restart`.
- **`/etc/config/attendedsysupgrade`**: `server.url` через `uci set` — на OpenWrt `https://sysupgrade.openwrt.org`, на ImmortalWrt `https://sysupgrade.kyarucloud.moe` (адрес из пакета ImmortalWrt; прежний `asu-2.kyarucloud.moe` не отвечает)

## 12. `/etc/sysctl.conf`
**Если модуль `tcp_bbr` найден в ядре** — свой прежний блок `# TCP BBR` (строки
`default_qdisc = fq_codel` или `fq`, `tcp_congestion_control = bbr`) и строки
`tcp_congestion_control = bbr` вне него удаляются, в конец файла добавляется:
```
# TCP BBR
net.core.default_qdisc = fq_codel
net.ipv4.tcp_congestion_control = bbr
```

**Своя строка `net.ipv4.tcp_congestion_control`** с другим значением (вне блока
или исправленная внутри него) не трогается, и блок тогда не добавляется
(в журнале — «TCP BBR не включается: … своя строка …»). `/etc/sysctl.conf`
сохраняется при перепрошивке, поэтому одной строки достаточно навсегда.

**Чтобы отказаться от BBR:** в блоке заменить `bbr` на `cubic` (или вписать
строку `net.ipv4.tcp_congestion_control = cubic`) и применить:
```sh
sysctl -w net.ipv4.tcp_congestion_control=cubic
```
В вариантах `tachyon` и `tachyon2` ещё выключить их настройку «TCP BBR»:
иначе tachyon включает BBR сам.

**Если в ядре есть MPTCP** (`/proc/sys/net/mptcp/enabled`) и в файле ещё нет
строки `net.mptcp.enabled`, в конец добавляется:
```
# MPTCP
net.mptcp.enabled = 0
```
Самому роутеру Multipath TCP не нужен, а транзитный трафик устройств эта
настройка не затрагивает. Зато sing-box и Xray (Go 1.24+) по умолчанию слушают
с MPTCP, и MPTCP-соединение устройства из LAN (так делают, например, iPhone
для сервисов Apple), попавшее на вход redirect, обрывается: ядро не отдаёт для
него исходный адрес, в журнале `get redirect destination: operation not
supported`. Без MPTCP устройство само переходит на обычный TCP. Опция
«MultiPath TCP» в узлах и серверах homeproxy при этом не работает.

**Чтобы оставить MPTCP включённым:** заменить строку на
`net.mptcp.enabled = 1` (zz1 при следующей прошивке её не тронет) и выполнить
`sysctl -w net.mptcp.enabled=1`, затем перезапустить прокси.

## 13. Пакетный менеджер
**APK:**
- `/etc/apk/arch` — дописывается архитектура из `/etc/os-release`, если её нет
- Ключи `/root/apps/*.pem` копируются в `/etc/apk/keys/` (положите ключ стороннего репозитория в `files/root/apps/`)

**`distfeeds.list` / `distfeeds.conf`:**
- Бэкап `*.bak` делается один раз (на повторных прогонах оригинал не затирается)
- Оставляются только строки с `targets` и `packages/<arch>/(base|luci|packages|routing|telephony|video)`
- APK: старые строки `/kmods/` удаляются, добавляется актуальная для установленного ядра
  (`kernel-<версия>~<хеш>-r<release>` → папка `<версия>-<release>-<хеш>`, как в `include/feeds.mk` OpenWrt):
```
https://downloads.openwrt.org/releases/25.12.6/targets/rockchip/armv8/kmods/6.12.112-1-5eacf764.../packages.adb
```
  Адрес — тот же сервер, что в строке `targets` (его ставит сборка OpenWrt, `CONFIG_VERSION_REPO`), даже если хеш
  при сборке взят с зеркала: на зеркалах те же папки. Если в `/etc/build_kernel_hash` (пишет шаг Kernel Hash
  при сборке) стоит `local` — прошивка собрана с локальным хешем ядра, официальной папки kmods для неё нет, и
  строка не добавляется (иначе `apk update` падал бы на ней).

**`customfeeds.list` / `customfeeds.conf` (firstboot):** перезаписывается пустым шаблоном.

**Чтобы откатить:**
```sh
cp /etc/apk/repositories.d/distfeeds.list.bak /etc/apk/repositories.d/distfeeds.list
```

## 14. Локальные бинарники из `/root/apps/`
**Ядро прошивки вместо ядра из резервной копии** (только firstboot). tachyon перечисляет свои ядра в
`/lib/upgrade/keep.d/tachyon`: собственное ядро tachyon и метки ядра в `/etc/tachyon` (прежние версии — ещё и `/usr/bin/sing-box`; tachyon 2 — весь каталог `/etc/tachyon`). sysupgrade
кладёт такие файлы в резервную копию, даже если они из прошивки, и после прошивки с сохранением настроек старое ядро
восстанавливалось в overlay поверх нового. Поэтому каждый из этих файлов (ядра и метки), который есть в образе (`/rom`) и
восстановлен в overlay, заменяется файлом из образа (ссылка — ссылкой); совпадающий не трогается. Чего в образе нет
(например ядро tachyon, поставленное на роутере), остаётся. В образе с ядром tachyon без sing-box (tachyon или tachyon2 с `sb=default`)
`/usr/bin/sing-box` из копии удаляется. Путь, указанный в `/etc/sysupgrade.conf`, не трогается. Копию делает ещё
прежняя прошивка, поэтому в ней может быть и `/usr/bin/sing-box` из прежнего списка tachyon. sing-box из `/root/apps`
(таблица ниже) ставится уже после этого шага.

| Файл | Куда |
|------|------|
| `sing-box.tar.gz`, `sing-box` | `/usr/bin/sing-box` (сервис sing-box останавливается). Если стоит пакет `sing-box-forkop` (ядро forkop 2.x), не ставится: forkop на другом sing-box не запускается, файл остаётся в `/root/apps` |
| `AdGuardHome` | `/usr/bin/AdGuardHome` (сервис останавливается) |
| `edge-panel.tar.gz` | страница состояния роутера `/edge/` и её служба: `/usr/sbin/edge-panel`, `/etc/init.d/edge-panel`, `/www/cgi-bin/edge-panel`, `/www/edge/`, пункт меню LuCI «Сеть → EdgePanel». Архив распаковывается в `/`, затем `edge-panel install`. Если WAN — PPPoE или вариант сборки clear, ставится и `/etc/hotplug.d/iface/05-wan-log` (журнал обрывов `/root/wan-outages.log`, пишется только при WAN PPPoE). В варианте switch не ставится, архив удаляется. Имя роутера, подписи портов и сетей, время планового переподключения — в `/root/edge-panel/my.conf`: файл есть только на роутере, служба создаёт его сама с пояснениями, строки необязательны. Без него страница берёт имя, сети, часовой пояс и предел SQM из настроек роутера. Прежний файл `ports` переносится в него сам. Трафик каждого устройства считает таблица nftables `inet edge_panel` (только счётчики, на пакеты не влияет; обмен с интернетом по IPv4), выключается строкой `traffic off` в `my.conf` |

Исходный файл удаляется только после успешной установки.

**Свои пункты меню LuCI.** Файлы `*.lua` из `/root/apps/luci-controllers/` (папка есть только на роутере) копируются в
`/usr/lib/lua/luci/controller/`, если там ещё нет файла с таким именем и есть Lua-рантайм LuCI. `adguardhome_net.lua`
пропускается без AdGuard Home, `yacd.lua` — без sing-box. Исходные файлы не удаляются.

**Закрепление пакетов с подменённым бинарником.** Скачанный при сборке sing-box (`sb` = версия, extended,
podkop-engine) и AdGuard Home (`agh` = latest или номер выпуска), как и бинарники из `/root/apps/`, лежат поверх пакета из
фида: пакет в базе своей версии, а `/usr/bin` — другой. `apk upgrade` поставил бы новый пакет и вернул бинарник
фида. Поэтому, если `sing-box version` / `AdGuardHome --version` не совпадает с версией пакета `sing-box` /
`adguardhome`, пакет закрепляется на установленной версии:
- APK: строка пакета в `/etc/apk/world` заменяется на `имя=версия` (так же OpenWrt закрепляет в образе `kernel`,
  `libc` и `base-files`), например `sing-box=1.13.21-r1`
- OPKG: `opkg flag hold <пакет>`

`apk upgrade` и кнопка «Обновить» в LuCI закреплённый пакет не трогают, остальные обновляются как обычно. Версии
совпадают — пакет не закрепляется. У forkop 2.x (`sb` = `forkop-*`) ядро — настоящий пакет `sing-box-forkop`, пакета
`sing-box` нет, закреплять нечего. Закрепление не действует на `apk upgrade --available` и `apk fix sing-box`: если в
репозитории есть та же версия пакета, они переставят его оттуда и вернут бинарник фида. Снять закрепление и обновить:
```sh
apk add sing-box && apk upgrade          # opkg: opkg flag user sing-box && opkg upgrade sing-box
```

**Закрепление пакетов, собранных с патчами.** Пакеты из `patches/packages` (`luci-app-commands`,
`luci-app-filemanager`, `luci-app-homeproxy`, `luci-base` …) есть и в официальных фидах LuCI OpenWrt / ImmortalWrt, но без наших
правок: `apk upgrade` поставил бы версию автора, и правки пропали бы до следующей прошивки. Сборка записывает в
`/etc/build_patched_pkgs` пакеты, к которым лёг хотя бы один патч; zz1 закрепляет их установленные версии (и
русский перевод приложения `luci-i18n-<имя>-ru`, если он стоит) так же, как выше. Перевод самой LuCI
(`luci-i18n-base-ru`) не закрепляется: патчи его не меняют. Закреплённый
`luci-base` получает исправления автора только со следующей прошивкой, хотя остальные страницы LuCI обновляет
`apk upgrade`. Снять: `apk add <пакет>`.

## 15. `/etc/banner`
- Бэкап `/etc/banner.bak` (один раз)
- `W I R E L E S S` заменяется на `N E T W O R K`
- Старые строки `Kernel Version:` и `Build Variant:` заменяются новыми:
```
 Kernel Version: 6.12.74
 Build Variant: homeproxy (2026-03-19, feeds: tag, commit: 1a2b3c4)
```
- `feeds:` — откуда фиды packages/luci/routing/telephony/video: `repo` — хотя бы один заменён на коммит репозитория пакетов (поле `feeds` / `feeds_latest`), иначе `tag` — коммиты релизного тега. Берётся из первой строки `/etc/build_feeds`. Дальше в файле — строки feeds.conf всех фидов сборки с реально скачанными коммитами (годятся как feeds.conf для повторной сборки); без файла (старые сборки) часть не выводится.
- `commit:` — начало номера коммита этого репозитория, из которого собрана прошивка. Полный номер — в `/etc/build_commit` (пишет workflow). По нему видно, какие исправления уже есть на роутере

**Чтобы откатить:**
```sh
cp /etc/banner.bak /etc/banner
```

## 16. Время
- `hwclock -s -u` — только если системные часы раньше времени сборки (mtime `/rom/etc/openwrt_release`) и есть `/dev/rtc0` или `/dev/rtc` (без аппаратных часов `hwclock` падал и давал ложную ошибку в логе). Верные часы по RTC не переставляются: он бывает неточным, а при загрузке его уже прочитал sysfixtime
- При доступном интернете — разовая синхронизация `ntpd` по IP-адресам, затем `hwclock -w -u` (тоже только при RTC)
- Файлы в `/etc` с mtime из будущего получают текущее время (иначе sysfixtime отбросит часы вперёд)
- Если в начале скрипта год после 2050 (роутер без RTC, sysfixtime взял время файла из будущего), это делается сразу, до остальных настроек: файлам `/etc` новее 2050 года и часам ставится время сборки (mtime `/rom/etc/openwrt_release`), дальше часы поправит NTP. Иначе файлы, записанные до NTP, снова получали бы это время, и часы уходили бы туда же при каждой загрузке, а фикс в конце скрипта при таких часах пропускался

## 17. `/usr/share/luci/menu.d/luci-app-filemanager.json`
**Если файл существует:** `File Manager` → `Файловый менеджер`

## 18. Файлы, создаваемые как побочный эффект
| Файл | Когда | Что |
|------|-------|-----|
| `/etc/zz1_setup_completed` | всегда | lock-файл, признак режима maintenance (в бэкап и при прошивке не сохраняется) |
| `/root/setup_log.txt` | firstboot | лог выполнения скрипта |
| `/root/setup_log_maintenance.txt` | maintenance | лог выполнения скрипта |
| `/root/setup.sh` | firstboot | копия скрипта из этой прошивки для режима maintenance; прежняя, если отличалась, — `/root/setup.sh.bak` |
| `/etc/banner.bak` | всегда | бэкап оригинального баннера |
| `/etc/luci-uploads/` | всегда | каталог для файлов, загруженных из LuCI (файлы скрипт не создаёт) |
| `/opt/AdGuardHome/` | если AGH есть | директория для данных |
| `/opt/yacd/` | если homeproxy есть | панель YACD (или заглушка) |
| `/etc/group`, `/etc/passwd` | если AGH есть и записи нет | пользователь и группа adguardhome |
| `/etc/nftables.d/10-priority-mangle.nft` | если SQM есть и файла нет | шаблон правил приоритета (закомментирован) |
| `/opt/sqm_custom.conf.migrated` | если был `/opt/sqm_custom.conf` | старый файл после переноса в UCI |

## 19. Блок «Процессор» на странице LuCI «Статус» → «Обзор»
zz1 в этом не участвует: блок — три файла из `files/`, они есть во всех сборках. В пакеты LuCI не входят,
поэтому `apk upgrade` их не затирает.

| Файл | Что |
|------|-----|
| `/www/luci-static/resources/view/status/include/15_cpu.js` | сам блок, между «Система» и «Память» |
| `/usr/share/rpcd/ucode/luci.cpu` | данные: `ubus call luci.cpu status` |
| `/usr/share/rpcd/acl.d/luci-mod-status-cpu.json` | право LuCI читать эти данные |

- **Загрузка** — средняя по всем ядрам за время между обновлениями страницы (5 секунд), по `/proc/stat`. На 8 ядрах одно
  полностью занятое ядро — это 13%. Первое значение появляется через секунду после открытия страницы.
- **Температура** — самый горячий датчик процессора из `/sys/class/thermal` (полоса — от 0 до 100 °C). Нет датчиков
  процессора — самый горячий из остальных, нет никаких — строки нет.
- Блок убирается кнопкой «Скрыть», как остальные на этой странице (запоминает браузер).
- На ImmortalWrt LuCI сама показывает загрузку в блоке «Система», там она будет дважды.

**Чтобы убрать совсем:** удалить три файла и выполнить `service rpcd restart`.

## Быстрая проверка после прошивки
### Лог выполнения
```
cat /root/setup_log.txt
```
### Что реально применилось в nftables
```
nft list ruleset | grep -A5 youtubeUnblock
```
### Порт dnsmasq (должен быть 54 если AGH установлен)
```
uci get dhcp.@dnsmasq[0].port
```
### Hostname
```
uci get system.@system[0].hostname
```
### PPPoE
```
uci show network | grep -E 'pppd_options|padi_timeout'
```
### SQM (вариант clear)
```
uci show sqm | grep script; tc filter show dev pppoe-wan ingress | grep ctinfo
```
### BBR
```
sysctl net.ipv4.tcp_congestion_control
```
### kmods в репозиториях
```
cat /etc/apk/repositories.d/distfeeds.list
```
### Закреплённые пакеты
```
grep = /etc/apk/world; sing-box version | head -n1          # opkg: opkg status sing-box | grep Status
```
