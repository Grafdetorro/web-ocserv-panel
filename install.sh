#!/usr/bin/env bash
# Copyright (C) 2026 Grafdetorro
#
# Эта программа — свободное программное обеспечение: вы можете распространять её и/или изменять
# на условиях GNU General Public License версии 3 или (по вашему выбору) более поздней версии,
# опубликованной Free Software Foundation.
# Программа распространяется в надежде, что она будет полезной, но БЕЗ КАКИХ-ЛИБО ГАРАНТИЙ.
# Подробности — в файле LICENSE или на https://www.gnu.org/licenses/
# SPDX-License-Identifier: GPL-3.0-or-later
#
# WEB-oc-Panel: веб-панель для ocserv. Панель работает от отдельного пользователя ocserv-web, а действия,
# которым нужен root (occtl, ocpasswd, перезапуск ocserv, просмотр файрвола), выполняет помощник
# /usr/local/sbin/ocserv-web-helper через sudo. Он принимает только проверенные команды.
#
# Установка или обновление:  sudo bash install.sh
# Сменить домен, порт или режим: sudo bash install.sh reconfigure
#
# Режимы панели (спрашивает установщик; можно задать переменной OCW_MODE=helper|standalone):
#   helper     - под управлением Helper: панель слушает только 127.0.0.1, вход и HTTPS даёт Helper;
#   standalone - самостоятельно: панель слушает наружу (0.0.0.0), вход по паролю.
# Сменить пароль панели:     sudo bash install.sh passwd   (только самостоятельный режим)
# Удаление:                  sudo bash install.sh uninstall
set -euo pipefail

VERSION="1.0.0-beta.2"
if [ "${1:-}" = "version" ] || [ "${1:-}" = "--version" ]; then echo "WEB-oc-Panel $VERSION"; exit 0; fi

R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; C=$'\e[36m'; B=$'\e[1m'; N=$'\e[0m'
die() { echo "${R}$*${N}" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "Запустите от root (sudo)"
echo "${B}WEB-oc-Panel $VERSION${N}"

PUSER=ocserv-web
HELPER=/usr/local/sbin/ocserv-web-helper
SUDOERS=/etc/sudoers.d/ocserv-web
HOOK=/etc/letsencrypt/renewal-hooks/deploy/ocserv-web-copy.sh
ENVF=/etc/ocserv-web/env
CONF=/etc/ocserv/ocserv.conf
GEO_DIR=/opt/ocserv-web/geo

if [ "${1:-}" = "uninstall" ]; then
  systemctl disable --now ocserv-web 2>/dev/null || true
  rm -rf /opt/ocserv-web /etc/systemd/system/ocserv-web.service "$HELPER" "$SUDOERS" "$HOOK" /etc/ocserv-web.allow-external
  systemctl daemon-reload
  echo "Удалено: панель, помощник и правило sudo. Настройки и статистика сохранены: /etc/ocserv-web, /var/lib/ocserv-web"
  exit 0
fi

RECONF=0
for a in "$@"; do
  case "$a" in
    reconfigure) RECONF=1 ;;
  esac
done
cur() { sed -n "s/^$1=//p" "$ENVF" 2>/dev/null | head -n1 || true; }
mkhash() { OCW_PW="$1" python3 -c 'import hashlib,os,secrets;s=secrets.token_hex(16);print("pbkdf2:%s:%s"%(s,hashlib.pbkdf2_hmac("sha256",os.environ["OCW_PW"].encode(),bytes.fromhex(s),200000).hex()))'; }
ask_password() {   # заполняет PW1 и GENPW; от 10 символов, Enter = сгенерировать
  PW1=""; GENPW=0
  while :; do
    read -rsp "$1 (от 10 символов, Enter = сгенерировать): " PW1; echo
    if [ -z "$PW1" ]; then PW1=$(openssl rand -base64 24 | tr -d '/+=\n' | head -c 20); GENPW=1; break; fi
    [ "${#PW1}" -ge 10 ] || { echo "${Y}Пароль короче 10 символов${N}"; continue; }
    read -rsp "Повторите пароль: " PW2; echo
    [ "$PW1" = "$PW2" ] && break
    echo "${Y}Пароли не совпадают${N}"
  done
}
if [ "${1:-}" = "passwd" ]; then
  [ -f "$ENVF" ] || die "Панель не установлена"
  [ "$(cur OCW_AUTH)" = 1 ] || die "Пароль есть только у самостоятельной панели (режим 2). Под Helper вход даёт Helper."
  if [ -n "${OCW_PASSWORD:-}" ]; then PW1="$OCW_PASSWORD"; GENPW=0; [ "${#PW1}" -ge 10 ] || die "Пароль панели: от 10 символов"
  else ask_password "Новый пароль панели"; fi
  HASH=$(mkhash "$PW1") || die "Не удалось посчитать хэш пароля"
  sed -i "s|^OCW_PASSWORD_HASH=.*|OCW_PASSWORD_HASH=$HASH|" "$ENVF"
  systemctl restart ocserv-web
  echo "${G}Пароль изменён, все прежние сеансы завершены.${N}"
  [ "$GENPW" = 1 ] && echo "Новый пароль: ${C}$PW1${N} (показан один раз, сохраните)"
  exit 0
fi

command -v occtl >/dev/null || die "Не найден ocserv (occtl). Сначала установите ocserv."
[ -f "$CONF" ] || die "Не найден $CONF"

if ! command -v openssl >/dev/null || ! command -v ss >/dev/null || ! command -v sudo >/dev/null || ! python3 -c 'import maxminddb' 2>/dev/null; then
  echo "Ставлю зависимости..."
  apt-get update -qq || true
  apt-get install -y -qq python3 openssl iproute2 sudo >/dev/null || die "Не удалось установить зависимости"
  apt-get install -y -qq python3-maxminddb >/dev/null || echo "${Y}GeoIP будет отключён: нет python3-maxminddb${N}"
fi

valid_port() { [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$1" -le 65535 ]; }

DEF_HOST=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n1)
DEF_VPN=$(sed -n 's/^[[:space:]]*tcp-port[[:space:]]*=[[:space:]]*\([0-9]*\).*/\1/p' "$CONF" | head -n1)
DEF_VPN="${DEF_VPN:-443}"
VPN_PORT="$DEF_VPN"

UPDATE=0
if [ "$RECONF" = 0 ] && [ -n "$(cur OCW_VPN_HOST)" ] && [ -n "$(cur OCW_PORT)" ]; then UPDATE=1; fi

systemctl stop ocserv-web 2>/dev/null || true
if [ "$UPDATE" = 1 ]; then
  HOST=$(cur OCW_VPN_HOST); PORT=$(cur OCW_PORT); GEO=$(cur OCW_GEOIP); GEO_SRC=""
  PW1=""; GENPW=0; MIGRATED=0
  if [ "$(cur OCW_AUTH)" = 1 ]; then MODE=standalone
  elif [ -n "$(cur OCW_PASSWORD)" ]; then   # версия 1.0.0-beta.1 и старше: самостоятельная панель с паролем; сохраняем пароль и режим
    MODE=standalone; PW1=$(cur OCW_PASSWORD); MIGRATED=1
  else MODE=helper; fi
  echo "${B}Обновление.${N} Сохранённые настройки: ${C}$HOST${N}, порт панели ${C}$PORT${N}, режим: ${C}$MODE${N}."
  [ "$MIGRATED" = 1 ] && echo "Обновление со старой версии: пароль сохранён, панель остаётся самостоятельной (в env теперь только его хэш)."
  echo "Чтобы изменить их: sudo bash install.sh reconfigure"
else
  GEO=""
  while :; do
    read -rp "Внешний домен или IP сервера [${DEF_HOST}]: " HOST
    HOST="${HOST:-$DEF_HOST}"
    [[ "$HOST" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] && break
    echo "${Y}Только домен или IPv4, без https:// и порта${N}"
  done
  echo "Порт ocserv из $CONF: $VPN_PORT"
  MODE="${OCW_MODE:-}"
  while [ "$MODE" != helper ] && [ "$MODE" != standalone ]; do
    echo "Как будет работать панель?"
    echo "  1) под управлением Helper: слушает только 127.0.0.1, вход и HTTPS даёт Helper"
    echo "  2) самостоятельно: слушает наружу, вход по паролю"
    read -rp "Выбор [1]: " M
    case "${M:-1}" in 1) MODE=helper ;; 2) MODE=standalone ;; *) echo "${Y}Введите 1 или 2${N}" ;; esac
  done
  if [ "$MODE" = standalone ]; then DEF_PORT=8443; PROMPT="Порт панели (откроется снаружи) [8443]: "
  else DEF_PORT=3000; PROMPT="Внутренний порт панели (127.0.0.1, снаружи не открывается; наружу её отдаёт Helper) [3000]: "; fi
  while :; do
    read -rp "$PROMPT" PORT
    PORT="${PORT:-$DEF_PORT}"
    valid_port "$PORT" || { echo "${Y}Порт: число 1-65535${N}"; continue; }
    [ "$PORT" != "$VPN_PORT" ] || { echo "${Y}Этот порт занят ocserv${N}"; continue; }
    [ -z "$(ss -Hltn "sport = :$PORT")" ] || { echo "${Y}Порт $PORT уже занят${N}"; continue; }
    break
  done
  while :; do
    read -rp "Путь к базе GeoIP на сервере (Enter = взять .mmdb рядом со скриптом, n = без GeoIP): " GEO_SRC
    [[ -z "$GEO_SRC" || "$GEO_SRC" =~ ^[nN]$ ]] && break
    if [[ -f "$GEO_SRC" && "$GEO_SRC" == *.mmdb ]]; then
      GEO_SRC=$(realpath -s "$GEO_SRC")
      [[ "$GEO_SRC" =~ ^(/tmp/|/var/tmp/) || "$GEO_SRC" =~ [\|\&\\\"\'] ]] || break
    fi
    echo "${Y}Нужен существующий файл .mmdb (не в /tmp, без кавычек, | и & в пути)${N}"
  done
  PW1="${OCW_PASSWORD:-}"; GENPW=0
  if [ "$MODE" = standalone ] && [ -z "$PW1" ]; then ask_password "Пароль панели"; fi
  if [ "$MODE" = standalone ] && [ "${#PW1}" -lt 10 ]; then die "Пароль панели: от 10 символов"; fi
fi

# Отдельный пользователь для панели; код панели принадлежит root, писать панель может только в свои папки
if ! id "$PUSER" >/dev/null 2>&1; then
  useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$PUSER"
fi
if getent group systemd-journal >/dev/null; then usermod -aG systemd-journal "$PUSER"; fi
install -d -m 755 -o root -g root /opt/ocserv-web
install -d -m 755 -o "$PUSER" -g "$PUSER" "$GEO_DIR"
install -d -m 700 -o "$PUSER" -g "$PUSER" /etc/ocserv-web /var/lib/ocserv-web

# GeoIP: уже подключённая база остаётся; иначе указанный путь или .mmdb рядом со скриптом
GEO_DEFAULT="$GEO_DIR/GeoIP-City.mmdb"
if [ "$UPDATE" = 1 ] && [ -n "$GEO" ] && [ -s "$GEO" ]; then
  echo "GeoIP: используется подключённая база $GEO"
else
  SRC=$(find "$(dirname "$(readlink -f "$0")")" -maxdepth 1 -name '*.mmdb' | head -n1)
  if [[ "$GEO_SRC" =~ ^[nN]$ ]]; then
    GEO=""
    echo "Панель будет без GeoIP"
  elif [ -n "$GEO_SRC" ]; then
    GEO="$GEO_SRC"
  elif [ -n "$SRC" ]; then
    GEO="$GEO_DEFAULT"
    [ "$SRC" -ef "$GEO" ] || install -m 644 -o "$PUSER" -g "$PUSER" "$SRC" "$GEO"
  else
    echo "${Y}Файл .mmdb не указан и рядом его нет: панель будет без городов${N}"
    GEO=""
  fi
fi
# пользователь панели должен читать базу, иначе кладём копию в папку панели
if [ -n "$GEO" ] && ! runuser -u "$PUSER" -- test -r "$GEO" 2>/dev/null; then
  [ "$GEO" -ef "$GEO_DEFAULT" ] || cp -f "$GEO" "$GEO_DEFAULT"
  chown "$PUSER:$PUSER" "$GEO_DEFAULT"; chmod 644 "$GEO_DEFAULT"
  echo "${Y}База скопирована в $GEO_DEFAULT: исходный путь не читается пользователем $PUSER${N}"
  GEO="$GEO_DEFAULT"
fi

cat > /opt/ocserv-web/app.py <<'PYEOF'
#!/usr/bin/env python3
"""WEB-oc-Panel: веб-панель для ocserv (только стандартная библиотека)."""
import ipaddress
import collections, hashlib, hmac, io, json, os, re, shutil, ssl, sys, tarfile, urllib.request, sqlite3, subprocess, threading, time
from datetime import date, datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlencode

MSK = timezone(timedelta(hours=3))  # день статистики: с 00:00 до 23:59 по UTC+3


def msk_today():
    return datetime.now(MSK).date()


def day_start():
    """Unix-время начала текущего дня (00:00 UTC+3)."""
    d = msk_today()
    return int(datetime(d.year, d.month, d.day, tzinfo=MSK).timestamp())


E = os.environ.get
SECRET = E("OCW_SECRET", "").encode()
BIND, PORT = E("OCW_BIND", "127.0.0.1"), int(E("OCW_PORT", "8443"))
# Панель без пароля: не-loopback адрес допускается только при root-владельце маркера, который пользователь панели создать не может
if BIND not in ("127.0.0.1", "::1", "localhost"):
    try:
        _allowed = os.stat("/etc/ocserv-web.allow-external").st_uid == 0
    except OSError:
        _allowed = False
    if not _allowed or E("OCW_AUTH") != "1" or not E("OCW_PASSWORD_HASH"):
        raise SystemExit("OCW_BIND=%s: наружу панель слушает только с паролем (OCW_AUTH=1, OCW_PASSWORD_HASH) и маркером /etc/ocserv-web.allow-external, созданным root" % BIND)
AUTH = E("OCW_AUTH") == "1"   # самостоятельный режим: вход по паролю; за Helper входа нет
PW_HASH = E("OCW_PASSWORD_HASH", "")
SESS_TTL = 12 * 3600
FAILS = {}   # ip -> (число неудач, время первой): после 5 неудач вход с этого IP закрыт на 10 минут


def pw_check(p):
    try:
        _, salt, h = PW_HASH.split(":")
        d = hashlib.pbkdf2_hmac("sha256", p.encode(), bytes.fromhex(salt), 200000)
        return hmac.compare_digest(d.hex(), h)
    except ValueError:
        return False


def _sig(ts):
    return hmac.new(SECRET + PW_HASH.encode(), ts.encode(), "sha256").hexdigest()   # смена пароля обрывает старые сеансы


def sess_make():
    ts = str(int(time.time()))
    return ts + "." + _sig(ts)


def sess_ok(c):
    try:
        ts, sig = c.split(".")
        return hmac.compare_digest(sig, _sig(ts)) and 0 <= time.time() - int(ts) < SESS_TTL
    except ValueError:
        return False


PASSWD_FILE = E("OCW_PASSWD_FILE", "/etc/ocserv/ocpasswd")
HELPER = E("OCW_HELPER", "")  # путь к привилегированному помощнику; пусто = панель работает от root напрямую
DB_PATH = E("OCW_DB", "/var/lib/ocserv-web/traffic.db")
INTERVAL = max(2, int(E("OCW_INTERVAL", "5")))
DISK_PATH = E("OCW_DISK_PATH", "/")
HIST = collections.deque(maxlen=720)  # час истории при шаге 5 с
LIVE = {}
UHIST = {}  # имя -> deque([время, вниз Б/с, вверх Б/с]) для графика скорости пользователя
PEAKS = {}  # scope ('*' = весь VPN, иначе имя) -> [макс. вниз, время, макс. вверх, время]
GEO_PATH = E("OCW_GEOIP", "/opt/ocserv-web/GeoIP-City.mmdb")
try:
    import maxminddb
    GEO = maxminddb.open_database(GEO_PATH)
except Exception as e:  # нет модуля или базы: просто без геолокации
    GEO = None
    print("GeoIP отключён:", e, flush=True)
SECURE = "; Secure" if E("OCW_TLS_CERT") else ""
NAME_RE = re.compile(r"\A(?!-)[A-Za-z0-9_.-]{1,32}\Z")
LOCK = threading.Lock()

db = sqlite3.connect(DB_PATH, check_same_thread=False)
db.execute("CREATE TABLE IF NOT EXISTS daily(user TEXT, day TEXT, rx INTEGER, tx INTEGER, PRIMARY KEY(user, day))")
db.execute("CREATE TABLE IF NOT EXISTS seen(user TEXT PRIMARY KEY, ip TEXT, place TEXT, cc TEXT, ts INTEGER)")
db.execute("CREATE TABLE IF NOT EXISTS fine(user TEXT, b INTEGER, rx INTEGER, tx INTEGER, PRIMARY KEY(user, b))")
db.execute("CREATE TABLE IF NOT EXISTS peaks(scope TEXT PRIMARY KEY, dn REAL, dn_ts INTEGER, up REAL, up_ts INTEGER)")
db.execute("CREATE TABLE IF NOT EXISTS notes(user TEXT PRIMARY KEY, text TEXT)")
db.execute("CREATE TABLE IF NOT EXISTS audit(id INTEGER PRIMARY KEY AUTOINCREMENT, ts INTEGER, ip TEXT, action TEXT, target TEXT, detail TEXT)")
db.execute("CREATE TABLE IF NOT EXISTS ips(user TEXT, ip TEXT, place TEXT, cc TEXT, first INTEGER, last INTEGER, n INTEGER, PRIMARY KEY(user, ip))")
try:  # то, что панель уже знала о последнем входе, становится первой записью истории
    db.execute("INSERT OR IGNORE INTO ips SELECT user, ip, place, cc, ts, ts, 1 FROM seen")
except sqlite3.Error:
    pass
db.execute("CREATE TABLE IF NOT EXISTS limits(user TEXT PRIMARY KEY, quota_gb REAL, expires TEXT, auto_locked INTEGER DEFAULT 0)")
db.commit()


def helper_args(args):
    """Перевод привилегированной команды в команду помощника (None = выполнять как есть)."""
    a = list(args)
    if a == ["occtl", "-n", "-j", "show", "users"]: return ["users-json"]
    if a[:3] == ["occtl", "disconnect", "id"] and len(a) == 4: return ["disconnect-id", a[3]]
    if a[:3] == ["occtl", "disconnect", "user"] and len(a) == 4: return ["disconnect-user", a[3]]
    if a == ["occtl", "reload"]: return ["reload"]
    if a == ["systemctl", "restart", "ocserv"]: return ["restart"]
    if a == ["ufw", "status", "verbose"]: return ["ufw-status"]
    if a == ["iptables", "-S", "INPUT"]: return ["ipt-input"]
    return None


def run(args, inp=None, timeout=15):
    if HELPER:
        h = helper_args(args)
        if h is not None:
            args = ["sudo", "-n", HELPER] + h
    r = subprocess.run(args, input=inp, capture_output=True, text=True, timeout=timeout)
    return r.returncode, r.stdout, r.stderr


def hrun(*a, inp=None, timeout=15):
    return run(["sudo", "-n", HELPER, *a], inp, timeout)


UNITS = {"B": 1, "KB": 1024, "MB": 1024 ** 2, "GB": 1024 ** 3, "TB": 1024 ** 4}


def num(v):
    """Байты из числа или строки вида '1.2 MB'."""
    if isinstance(v, (int, float)):
        return int(v)
    m = re.match(r"^\s*([\d.]+)\s*([KMGT]?B)?", str(v or ""), re.I)
    return int(float(m.group(1)) * UNITS.get((m.group(2) or "B").upper(), 1)) if m else 0


_geo_cache = {}


def geo(ip):
    if not ip or GEO is None:
        return None
    if ip not in _geo_cache:
        res = None
        try:
            r = GEO.get(ip) or {}
            pick = lambda o: ((o or {}).get("names") or {}).get("ru") or ((o or {}).get("names") or {}).get("en") or ""
            city, country = pick(r.get("city")), pick(r.get("country"))
            cc = (r.get("country") or {}).get("iso_code") or ""
            if city or country:
                res = dict(city=city, country=country, cc=cc)
        except Exception:
            pass
        _geo_cache[ip] = res
    return _geo_cache[ip]


def touch(s, new=False):
    g = s.get("geo") or {}
    place = ("%s|%s" % (g.get("city") or "", g.get("country") or "")) if (g.get("city") or g.get("country")) else ""
    now = int(time.time())
    with LOCK:
        db.execute("INSERT INTO seen VALUES(?,?,?,?,?) ON CONFLICT(user) DO UPDATE SET "
                   "ip=excluded.ip, place=excluded.place, cc=excluded.cc, ts=excluded.ts",
                   (s["user"], s["ip"], place, g.get("cc", ""), now))
        db.execute("INSERT INTO ips VALUES(?,?,?,?,?,?,1) ON CONFLICT(user, ip) DO UPDATE SET last=excluded.last, "
                   "n=n+?, place=CASE WHEN excluded.place<>'' THEN excluded.place ELSE place END, "
                   "cc=CASE WHEN excluded.cc<>'' THEN excluded.cc ELSE cc END",
                   (s["user"], s["ip"], place, g.get("cc", ""), now, now, 1 if new else 0))
        db.commit()


def online():
    rc, out, _ = run(["occtl", "-n", "-j", "show", "users"])
    try:
        if rc != 0:
            return None
        data = json.loads(out) if out.strip() else []
    except ValueError:
        return None
    res = []
    for s in data:
        # неавторизованные соединения (без логина) не показываем
        if (s.get("Username") or "").strip() in ("", "(none)", "-"):
            continue
        res.append(dict(
            id=s.get("ID"), user=s.get("Username") or "?", ip=s.get("Remote IP"),
            vpn=s.get("IPv4"), dev=s.get("Device"), geo=geo(s.get("Remote IP")), agent=s.get("User-Agent") or "", since=s.get("Connected at") or s.get("raw_connected_at"),
            rx=num(s.get("_RX", s.get("raw_rx", s.get("RX")))),
            tx=num(s.get("_TX", s.get("raw_tx", s.get("TX"))))))
    return res


def add_traffic(user, rx, tx):
    with LOCK:
        db.execute("INSERT INTO daily VALUES(?,?,?,?) ON CONFLICT(user, day) "
                   "DO UPDATE SET rx = rx + excluded.rx, tx = tx + excluded.tx",
                   (user, msk_today().isoformat(), rx, tx))
        db.execute("INSERT INTO fine VALUES(?,?,?,?) ON CONFLICT(user, b) "
                   "DO UPDATE SET rx = rx + excluded.rx, tx = tx + excluded.tx",
                   (user, int(time.time()) // 300 * 300, rx, tx))
        db.commit()


def read_dev():
    d = {}
    with open("/proc/net/dev") as f:
        for l in f.readlines()[2:]:
            n, v = l.split(":", 1)
            v = v.split()
            d[n.strip()] = (int(v[0]), int(v[8]))  # rx, tx в байтах
    return d


def cpu_times():
    v = [int(x) for x in open("/proc/stat").readline().split()[1:]]
    return sum(v), v[3] + (v[4] if len(v) > 4 else 0)


def meminfo():
    m = {l.split(":")[0]: int(l.split()[1]) * 1024 for l in open("/proc/meminfo")}
    t = m["MemTotal"]
    st = m.get("SwapTotal", 0)
    return t - m.get("MemAvailable", m["MemFree"]), t, st - m.get("SwapFree", 0), st


def ext_iface():
    try:
        for l in open("/proc/net/route").readlines()[1:]:
            f = l.split()
            if f[1] == "00000000":
                return f[0]
    except OSError:
        pass
    return None


def load_peaks():
    with LOCK:
        for r in db.execute("SELECT scope, dn, dn_ts, up, up_ts FROM peaks"):
            PEAKS[r[0]] = list(r[1:])


def note_peak(scope, dn, up, now):
    p = PEAKS.setdefault(scope, [0.0, 0, 0.0, 0])
    changed = False
    if dn > p[0]:
        p[0], p[1], changed = dn, now, True
    if up > p[2]:
        p[2], p[3], changed = up, now, True
    if changed:
        with LOCK:
            db.execute("INSERT INTO peaks VALUES(?,?,?,?,?) ON CONFLICT(scope) DO UPDATE SET "
                       "dn=excluded.dn, dn_ts=excluded.dn_ts, up=excluded.up, up_ts=excluded.up_ts",
                       (scope, p[0], p[1], p[2], p[3]))
            db.commit()


def sampler():
    """Каждые INTERVAL секунд: счётчики интерфейсов, нагрузка ВМ, учёт трафика, лимиты."""
    global LIVE
    prev, prev_t, prev_cpu, seen, first, tick, svc = {}, None, None, {}, True, 0, "?"
    prev_ok = True
    every = max(1, 30 // INTERVAL)
    while True:
        t0 = time.time()
        try:
            dev, on, cpu = read_dev(), online(), cpu_times()
            okc, on = on is not None, on or []
            dt = (t0 - prev_t) if prev_t else 0
            cpu_pct = None
            if prev_cpu and cpu[0] > prev_cpu[0]:
                cpu_pct = round(100 * (1 - (cpu[1] - prev_cpu[1]) / (cpu[0] - prev_cpu[0])), 1)
            cur, sess, users = {}, {}, {}
            for s in on:
                d = dev.get(s.get("dev"))
                # на tun-интерфейсе RX = от клиента, TX = клиенту; без интерфейса берём счётчики occtl
                rx, tx = (d[0], d[1]) if d else (s["rx"], s["tx"])
                k = (s["id"], s["user"], s["since"])
                cur[k] = (rx, tx)
                base = seen.get(k, (rx, tx) if first else (0, 0))
                drx, dtx = rx - base[0], tx - base[1]
                if drx < 0: drx = rx
                if dtx < 0: dtx = tx
                if drx or dtx:
                    add_traffic(s["user"], drx, dtx)
                if dt and prev_ok and k in seen and d:  # скорость считаем только по счётчикам интерфейса
                    sess[str(s["id"])] = (drx / dt, dtx / dt)
                    u = users.setdefault(s["user"], [0, 0])
                    u[0] += drx / dt
                    u[1] += dtx / dt
                fresh = k not in seen and not first
                if tick % every == 0 or fresh:
                    touch(s, fresh)
            if tick % every == 0:
                enforce()
                if tick % (every * 120) == 0:
                    prune()
                was = svc
                svc = run(["systemctl", "is-active", "ocserv"])[1].strip() or "unknown"
                if was == "active" and svc != "active":
                    notify("служба ocserv остановлена (%s)" % svc)
                if CTX and tick % (every * 120) == 0:
                    CTX.load_cert_chain(E("OCW_TLS_CERT"), E("OCW_TLS_KEY"))  # подхват продлённого сертификата
            ei = ext_iface()
            e, pe = dev.get(ei), prev.get(ei)
            erx, etx = ((e[0] - pe[0]) / dt, (e[1] - pe[1]) / dt) if (e and pe and dt) else (0, 0)
            mu, mt, su, st = meminfo()
            sv = os.statvfs(DISK_PATH)
            vup = sum(u[0] for u in users.values())
            vdn = sum(u[1] for u in users.values())
            if dt:
                for name, u in users.items():
                    note_peak(name, u[1], u[0], int(t0))
                note_peak("*", vdn, vup, int(t0))
                for name in set(UHIST) | set(users):
                    u = users.get(name, (0, 0))
                    UHIST.setdefault(name, collections.deque(maxlen=720)).append([int(t0), round(u[1]), round(u[0])])
            LIVE = dict(ts=int(t0), cpu=cpu_pct, mem=[mu, mt], swap=[su, st],
                        disk=[(sv.f_blocks - sv.f_bfree) * sv.f_frsize, sv.f_blocks * sv.f_frsize],
                        load=list(os.getloadavg()), cores=os.cpu_count(),
                        uptime=float(open("/proc/uptime").read().split()[0]), svc=svc, ext=ei,
                        vpn_up=vup, vpn_dn=vdn, ext_rx=erx, ext_tx=etx, sessions=sess, users=users, peak=PEAKS.get("*"))
            if dt and cpu_pct is not None:
                HIST.append([int(t0), cpu_pct, round(100 * mu / mt, 1), round(vdn), round(vup), round(erx), round(etx)])
            prev, prev_t, prev_cpu, seen, first = dev, t0, cpu, (cur if okc else seen), first and not okc
            prev_ok = okc
        except Exception as e:
            print("sampler error:", e, flush=True)
        tick += 1
        time.sleep(max(0.5, INTERVAL - (time.time() - t0)))


def read_users():
    if HELPER:  # хэшей панель не видит: только имя, группа и признак блокировки
        rc, out, _ = hrun("passwd-list")
        return [[p[0], p[1], "!x" if p[2] == "1" else "x"] for p in (l.split(":") for l in out.splitlines()) if len(p) == 3]
    try:
        with open(PASSWD_FILE) as f:
            return [l.split(":") for l in f.read().splitlines() if l.count(":") >= 2]
    except FileNotFoundError:
        return []


def write_users(rows):
    st = os.stat(PASSWD_FILE) if os.path.exists(PASSWD_FILE) else None
    tmp = PASSWD_FILE + ".tmp"
    with os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        f.write("".join(":".join(r) + "\n" for r in rows))
    if st:
        os.chmod(tmp, st.st_mode & 0o777)
        os.chown(tmp, st.st_uid, st.st_gid)
    else:
        os.chmod(tmp, 0o600)
    os.replace(tmp, PASSWD_FILE)


def set_user(name, pw):
    if HELPER:
        rc, _, err = hrun("passwd-set", name, inp=pw + "\n")
        return (True, "Сохранено") if rc == 0 else (False, "Ошибка: " + err.strip()[:200])
    rc, out, _ = run(["openssl", "passwd", "-6", "-stdin"], pw + "\n")
    if rc or not out.strip():
        return False, "openssl не вернул хэш"
    h = out.strip()
    with LOCK:
        rows = read_users()
        for r in rows:
            if r[0] == name:
                r[2] = ("!" if r[2].startswith("!") else "") + h
                break
        else:
            rows.append([name, "*", h])
        write_users(rows)
    return True, "Сохранено"


def del_user(name):
    with LOCK:
        rows = read_users()
        if HELPER:
            hrun("passwd-del", name)
        else:
            write_users([r for r in rows if r[0] != name])
        db.execute("DELETE FROM limits WHERE user=?", (name,))
        db.execute("DELETE FROM seen WHERE user=?", (name,))
        db.execute("DELETE FROM ips WHERE user=?", (name,))
        for t in ("notes", "daily", "fine"):
            db.execute("DELETE FROM %s WHERE user=?" % t, (name,))
        db.execute("DELETE FROM peaks WHERE scope=?", (name,))
        db.commit()
    PEAKS.pop(name, None)
    UHIST.pop(name, None)
    run(["occtl", "disconnect", "user", name])
    return True, "Удалён"


def _jr(args, timeout=60):
    """journalctl: (stdout, нет_доступа_к_журналу)."""
    try:
        r = subprocess.run(["journalctl", *args, "--no-pager", "-o", "short-unix"], capture_output=True, text=True,
                           errors="replace", timeout=timeout)
        return r.stdout, "insufficient permissions" in r.stderr
    except (OSError, subprocess.TimeoutExpired):
        return "", False


def ssh_port():
    import glob
    for f in ["/etc/ssh/sshd_config"] + sorted(glob.glob("/etc/ssh/sshd_config.d/*.conf")):
        try:
            with open(f) as fh:
                for l in fh:
                    m = re.match(r"\s*Port\s+(\d+)", l, re.I)
                    if m:
                        return int(m.group(1))
        except OSError:
            pass
    return 22


def listening():
    """Слушающие сокеты: {(порт, proto): {exposed, proc}}. Наружу = не loopback."""
    out = {}
    try:
        txt = subprocess.run(["ss", "-Hltnup"], capture_output=True, text=True, timeout=10,
                             env=dict(os.environ, LC_ALL="C")).stdout
    except (OSError, subprocess.TimeoutExpired):
        return out
    for l in txt.splitlines():
        p = l.split()
        if len(p) < 5 or p[0] not in ("tcp", "udp"):
            continue
        addr, _, port = p[4].rpartition(":")
        if not port.isdigit():
            continue
        addr = addr.strip("[]").split("%")[0]
        x = out.setdefault((int(port), p[0]), dict(exposed=False, proc=""))
        if not (addr.startswith("127.") or addr == "::1"):
            x["exposed"] = True
        m = re.search(r'users:\(\("([^"]+)"', l)
        if m:
            x["proc"] = m.group(1)
    return out


def scans(days):
    since = "-%d days" % days
    oc_out, e1 = _jr(["-u", "ocserv", "--since", since, "--grep", "accepted connection|auth init for user|sending IPv4"])
    ssh_out, e2 = _jr(["-u", "ssh", "-u", "sshd", "--since", since, "--grep", "Invalid user|Failed (password|none|publickey) for|Accepted (password|publickey|keyboard-interactive/pam|none|hostbased|gssapi-with-mic) for"])
    kn_out, e3 = _jr(["-k", "--since", since, "-n", "200000", "--grep", r"SRC=\S+ DST=\S+ .*DPT=[0-9]+"])
    with LOCK:
        known = {r[0] for r in db.execute("SELECT ip FROM ips")}
    known.update(re.findall(r"worker\[[^\]]*\]: +(\S+) sending IPv4", oc_out))
    vp, sp = vpn_port(), ssh_port()
    res = {}
    okn, okips = collections.Counter(), collections.defaultdict(set)   # успешные входы и обращения известных IP: не сканеры

    def ent(ip):
        return res.setdefault(ip, dict(ip=ip, n=0, auth=0, fails=0, drops=0, last=0, users=[], names=set(),
                                       ports=collections.Counter(), dports=set(), known=False))

    def ok_ip(ip):
        try:
            return ip not in known and not ipaddress.ip_address(ip).is_loopback
        except ValueError:
            return False

    def stamp(line):
        try:
            return int(float(line.split()[0]))
        except (ValueError, IndexError):
            return None

    def add_name(x, name):
        name = name[:32]
        if name:
            if len(x["names"]) < 50:
                x["names"].add(name)
            if name not in x["users"] and len(x["users"]) < 5:
                x["users"].append(name)

    for line in oc_out.splitlines():
        c = re.search(r"worker(?:\[[^\]]*\])?: +(\S+) accepted connection", line)
        a = re.search(r"auth init for user '([^']*)'.* from '([^']+)'", line)
        if not (c or a):
            continue
        ip, ts = (c.group(1) if c else a.group(2)), stamp(line)
        if ts is None:
            continue
        if ip in known:
            try:
                if c and not ipaddress.ip_address(ip).is_loopback:
                    okn[vp] += 1
                    okips[vp].add(ip)
            except ValueError:
                pass
            continue
        if not ok_ip(ip):
            continue
        x = ent(ip)
        x["last"] = max(x["last"], ts)
        x["ports"][vp] += 1
        if c:
            x["n"] += 1
        else:
            x["auth"] += 1
            add_name(x, a.group(1))
    for line in ssh_out.splitlines():
        okm = re.search(r"sshd(?:-session)?(?:\[\d+\])?: Accepted \S+ for \S+ from (\S+)", line)
        if okm:
            try:
                if not ipaddress.ip_address(okm.group(1)).is_loopback:
                    okn[sp] += 1
                    okips[sp].add(okm.group(1))
            except ValueError:
                pass
            continue
        m = re.search(r"sshd(?:-session)?(?:\[\d+\])?: (?:Invalid user (\S*) from (\S+)|Failed (?:password|none|publickey) for (?!invalid user)(\S+) from (\S+))", line)
        ts = stamp(line)
        if not m or ts is None:
            continue
        ip = m.group(2) or m.group(4)
        if not ok_ip(ip):
            continue
        x = ent(ip)
        x["last"] = max(x["last"], ts)
        x["fails"] += 1
        x["ports"][sp] += 1
        add_name(x, m.group(1) or m.group(3) or "")
    for line in kn_out.splitlines():
        s, d = re.search(r"\bSRC=(\S+)", line), re.search(r"\bDPT=(\d+)", line)
        ts = stamp(line)
        if not (s and d) or ts is None or not re.search(r"\bOUT= ", line) or not ok_ip(s.group(1)):
            continue
        x = ent(s.group(1))
        x["last"] = max(x["last"], ts)
        x["drops"] += 1
        x["ports"][int(d.group(1))] += 1
        x["dports"].add(int(d.group(1)))
    tcount = collections.Counter()
    for x in res.values():
        tries = x["auth"] + x["fails"]
        t = []
        if tries >= 5:
            t.append("brute")
        if len(x["dports"]) >= 4 or len(x["ports"]) >= 4:
            t.append("portscan")
        if len(x["names"]) >= 3:
            t.append("enum")
        if not t:
            t.append("probe")
        x["types"] = t
        x["ev"] = x["n"] + tries + x["drops"]
        tcount.update(t)
    rows = sorted(res.values(), key=lambda x: -x["ev"])
    places = {}
    for x in rows[:200]:
        g = geo(x["ip"]) or {}
        x["place"], x["cc"] = ", ".join(filter(None, [g.get("city"), g.get("country")])), g.get("cc", "")
        p = places.setdefault(x["place"] or "не определён", [0, 0])
        p[0] += 1
        p[1] += x["ev"]
    # порты: что слушает наружу и куда стучатся
    lst = listening()
    fw = _fw_read()
    hits, ips_by = collections.Counter(), collections.defaultdict(set)
    for x in rows:
        for pt, n in x["ports"].items():
            hits[pt] += n
            ips_by[pt].add(x["ip"])
    names = {sp: "ssh", vp: "ocserv", PORT: "W-oc-P"}
    names = {k: v for k, v in names.items() if k}
    ports = []

    def pname(pt, proto, proc):
        if proc:
            return proc
        if pt in names:
            return names[pt]
        try:
            import socket
            return socket.getservbyport(pt, proto)
        except (OSError, OverflowError):
            return ""

    for (pt, proto), v in sorted(lst.items()):
        if not v["exposed"]:
            continue
        mode = panel_access(pt, fw)["mode"] if proto == "tcp" else None
        dup = proto == "udp" and (pt, "tcp") in lst  # обращения считаем по номеру порта: не дублируем их на UDP-строку
        ports.append(dict(port=pt, proto=proto, name=pname(pt, proto, v["proc"]), listen=True, mode=mode,
                          n=0 if dup else hits.get(pt, 0), ips=0 if dup else len(ips_by.get(pt, ())),
                          ok=0 if dup else okn.get(pt, 0), okips=0 if dup else len(okips.get(pt, ()))))
    opened = {p["port"] for p in ports}
    for pt, n in hits.most_common():
        if pt not in opened and len(ports) < 60:
            ports.append(dict(port=pt, proto="tcp", name=pname(pt, "tcp", ""), listen=False, mode=None, n=n, ips=len(ips_by[pt]),
                              ok=okn.get(pt, 0), okips=len(okips.get(pt, ()))))
    seen, got = [], set()
    for p in ports:   # сначала слушающие наружу (даже без событий), затем порты, куда только стучались
        if p["port"] not in got:
            got.add(p["port"])
            seen.append(dict(port=p["port"], name=p["name"], n=p["n"]))
    for pt, n in hits.most_common(40):
        if pt not in got:
            got.add(pt)
            seen.append(dict(port=pt, name=pname(pt, "tcp", ""), n=n))
    alien = rows
    out_rows = []
    for x in rows[:200]:
        out_rows.append(dict(ip=x["ip"], n=x["n"], auth=x["auth"], fails=x["fails"], drops=x["drops"], ev=x["ev"], last=x["last"],
                             users=x["users"], place=x["place"], cc=x["cc"], types=x["types"],
                             ports=[[pt, n] for pt, n in x["ports"].most_common(30)]))
    return dict(ips=len(alien), ev=sum(x["ev"] for x in alien), n=sum(x["n"] for x in alien),
                auth=sum(1 for x in alien if x["auth"] or x["fails"]), types=dict(tcount),
                places=sorted(places.items(), key=lambda i: -i[1][1])[:10], rows=out_rows, ports=ports, seen=seen,
                src=dict(ocserv=bool(oc_out.strip()), ssh=bool(ssh_out.strip()), kernel=bool(kn_out.strip()),
                         noaccess=bool(e1 or e2 or e3)))


def quiet(text):
    noise = ("ctl:", "queue_length", "sec-mod: cmd", "received request from pid")
    return "\n".join([l for l in text.splitlines() if not any(n in l for n in noise)][-80:])


def geo_info():
    try:
        mt = int(os.path.getmtime(GEO_PATH))
    except OSError:
        mt = 0
    return dict(path=GEO_PATH, ok=GEO is not None, mtime=mt)

def set_geo(path):
    global GEO, GEO_PATH
    path = path.strip() or "/opt/ocserv-web/GeoIP-City.mmdb"
    if (not path.startswith("/") or not path.endswith(".mmdb") or path.startswith(("/tmp/", "/var/tmp/"))
            or any(c in "\"'\\" or ord(c) < 32 for c in path)):
        return False, "Нужен полный путь к файлу .mmdb (не в /tmp, без кавычек)"
    try:
        import maxminddb
        base = maxminddb.open_database(path)
    except PermissionError:
        return False, ("Нет доступа к файлу: пользователь панели не может его читать (например, из /root). "
                       "Скопируйте базу в /opt/ocserv-web/geo/GeoIP-City.mmdb, выдайте права "
                       "(chown ocserv-web:ocserv-web, chmod 644) и укажите этот путь")
    except Exception as e:
        return False, "Базу открыть не удалось: %s" % e
    save_env(OCW_GEOIP=path)
    with LOCK:
        GEO, GEO_PATH = base, path
        _geo_cache.clear()
    return True, "База подключена"


ENVF = E("OCW_ENVF", "/etc/ocserv-web/env")
CTX = None


def save_env(**kv):
    with LOCK:
        with open(ENVF) as f:
            lines = [l for l in f.read().splitlines() if l.split("=")[0] not in kv]
        with os.fdopen(os.open(ENVF + ".tmp", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
            f.write("\n".join(lines + ["%s=%s" % i for i in kv.items()]) + "\n")
        os.replace(ENVF + ".tmp", ENVF)
        os.environ.update(kv)


def tg_send(text):
    token, chat = E("OCW_TG_TOKEN"), E("OCW_TG_CHAT")
    if not (token and chat):
        return False
    try:
        data = urlencode(dict(chat_id=chat, text="WEB-oc-Panel %s: %s" % (E("OCW_VPN_HOST", ""), text))).encode()
        urllib.request.urlopen("https://api.telegram.org/bot%s/sendMessage" % token, data, timeout=10)
        return True
    except Exception as e:
        print("telegram:", type(e).__name__, flush=True)
        return False


def notify(text):
    threading.Thread(target=tg_send, args=(text,), daemon=True).start()


def cert_describe(path, runner):
    """Читает сертификат: тип, домены, срок. runner(args) -> (код, stdout)."""
    info = dict(path=path, kind="", cn="", domains=[], issuer="", end="", days=None, error="")
    rc, out = runner(["openssl", "x509", "-noout", "-subject", "-issuer", "-enddate", "-ext", "subjectAltName", "-in", path])
    if rc:
        rc, out = runner(["openssl", "x509", "-noout", "-subject", "-issuer", "-enddate", "-in", path])
    if rc or "notAfter" not in out:
        info["error"] = "не удалось прочитать файл (нет доступа или это не сертификат)"
        return info
    f = {}
    for line in out.splitlines():
        k, _, v = line.partition("=")
        f[k.strip()] = v.strip()
    sub, iss = f.get("subject", ""), f.get("issuer", "")
    cn = lambda s: (re.search(r"CN\s*=\s*([^,/]+)", s) or re.search(r"O\s*=\s*([^,/]+)", s) or [None, ""])[1].strip()
    info["cn"], info["issuer"] = cn(sub), cn(iss)
    info["domains"] = re.findall(r"DNS:([^\s,]+)", out)[:8]
    if iss and iss == sub:
        info["kind"] = "самоподписанный"
    elif "let's encrypt" in iss.lower():
        info["kind"] = "Let's Encrypt"
    else:
        info["kind"] = "от " + (info["issuer"] or "стороннего издателя")
    try:
        mon = "Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec".split()
        m, d, hms, y = f["notAfter"].split()[:4]
        dt = datetime(int(y), mon.index(m) + 1, int(d), tzinfo=timezone.utc)
        info["end"] = dt.strftime("%Y-%m-%d")
        info["days"] = (dt - datetime.now(timezone.utc)).days
    except (KeyError, ValueError):
        info["end"] = f.get("notAfter", "")
    return info


def ocserv_cert_paths():
    out = []
    try:
        with open(E("OCW_OCSERV_CONF", "/etc/ocserv/ocserv.conf")) as fh:
            for l in fh:
                m = re.match(r"\s*server-cert\s*=\s*(\S+)", l)
                if m and m.group(1) not in out:
                    out.append(m.group(1))
    except OSError:
        pass
    return out[:4]


def certs():
    """Какие сертификаты подключены: к ocserv (из ocserv.conf) и к самой панели."""
    oc = None
    if HELPER:
        rc, out, _ = hrun("cert-info")
        try:
            oc = json.loads(out) if rc == 0 else None
        except ValueError:
            oc = None
    else:
        oc = [cert_describe(p, lambda a: run(a)[:2]) for p in ocserv_cert_paths()]
    own = E("OCW_TLS_CERT", "")
    return dict(ocserv=oc, panel=cert_describe(own, lambda a: run(a)[:2]) if own else None)


def apply_setting(what, d, ip=None):
    v = {k: str(x).strip() for k, x in d.items()}
    if what == "geoip":
        return set_geo(v.get("path", ""))
    if what == "vpn":
        host, port = v.get("host", ""), v.get("port", "")
        if not re.fullmatch(r"[A-Za-z0-9.-]{1,253}", host) or not re.fullmatch(r"\d{1,5}", port) or not 0 < int(port) < 65536:
            return False, "Проверьте домен/IP и порт"
        save_env(OCW_VPN_HOST=host, OCW_VPN_PORT=port)
        return True, "Сохранено"
    if what == "telegram":
        token, chat = v.get("token") or E("OCW_TG_TOKEN", ""), v.get("chat", "")
        if chat and not (re.fullmatch(r"\d+:[\w-]{30,}", token) and re.fullmatch(r"-?\d{3,}", chat)):
            return False, "Проверьте токен бота и chat id"
        save_env(OCW_TG_TOKEN=token if chat else "", OCW_TG_CHAT=chat)
        if not chat:
            return True, "Уведомления выключены"
        ok = tg_send("уведомления подключены")
        return ok, "Тестовое сообщение отправлено" if ok else "Сохранено, но Telegram не отвечает или данные неверны"
    if what == "cert":
        return False, ("Сертификат панели: замените /etc/ocserv-web/tls.crt и tls.key и перезапустите службу ocserv-web" if AUTH
                       else "Сертификаты настраиваются в Helper: Настройки, блок «Сертификат»")
    if what == "cert_old":
        dom, mail = v.get("domain", ""), v.get("email", "")
        if not re.fullmatch(r"[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}", dom) or not re.fullmatch(r"[^@\s-][^@\s]*@[^@\s]+", mail):
            return False, "Нужны домен и email"
        if HELPER:
            rc, out, err = hrun("cert-issue", dom, mail, timeout=220)
            last = out.strip().splitlines()[-1].split() if out.strip() else []
            if rc or len(last) != 2:
                return False, "certbot: " + (err or out).strip()[-300:]
            crt, key = last
        else:
            if not shutil.which("certbot"):
                return False, "Установите certbot: apt install certbot"
            r = subprocess.run(["certbot", "certonly", "--standalone", "-n", "--agree-tos", "--keep-until-expiring",
                                "-m", mail, "-d", dom], capture_output=True, text=True, timeout=180)
            if r.returncode:
                return False, "certbot: " + (r.stderr or r.stdout).strip()[-300:]
            crt, key = ["/etc/letsencrypt/live/%s/%s.pem" % (dom, n) for n in ("fullchain", "privkey")]
        try:
            (CTX or ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)).load_cert_chain(crt, key)  # CTX пуст, если панель стартовала без TLS
        except (OSError, ssl.SSLError) as e:
            return False, "Не удалось загрузить сертификат (%s, %s): %s" % (crt, key, e)
        save_env(OCW_TLS_CERT=crt, OCW_TLS_KEY=key)
        if CTX is None:
            return True, "Сертификат сохранён. Перезапустите панель, чтобы включить HTTPS"
        return True, "Сертификат подключён, откройте панель по домену"
    return False, "Неизвестная настройка"


def backup():
    buf, tmp = io.BytesIO(), DB_PATH + ".bak"
    copy = sqlite3.connect(tmp)
    with LOCK:
        db.backup(copy)
    copy.close()
    with tarfile.open(fileobj=buf, mode="w:gz") as t:
        t.add(tmp, "traffic.db")
        txt = passwd_dump()
        if txt is not None:
            raw = txt.encode()
            info = tarfile.TarInfo("ocpasswd")
            info.size, info.mtime, info.mode = len(raw), int(time.time()), 0o600
            t.addfile(info, io.BytesIO(raw))
    os.remove(tmp)
    return buf.getvalue()


def passwd_dump():
    if HELPER:
        rc, out, _ = hrun("passwd-dump")
        return out if rc == 0 else None
    try:
        with open(PASSWD_FILE) as f:
            return f.read()
    except OSError:
        return None


PASSWD_LINE = re.compile(r"\A(?!-)[A-Za-z0-9_.-]{1,32}:[A-Za-z0-9_.,*-]{0,64}:[^:\s]{1,300}\Z")


def restore(raw, want_db, want_users):
    """Восстановление из копии (tar.gz с traffic.db и ocpasswd). Перед заменой делается страховочная копия."""
    try:
        t = tarfile.open(fileobj=io.BytesIO(raw), mode="r:gz")
        got = {}
        for m in t.getmembers():
            if m.name in ("traffic.db", "ocpasswd") and m.isfile() and m.size <= 300 * 1024 * 1024:
                got[m.name] = t.extractfile(m).read()
    except (tarfile.TarError, OSError, EOFError):
        return False, "Это не архив резервной копии"
    if not (want_db or want_users):
        return False, "Выберите, что восстановить"
    if want_db and "traffic.db" not in got:
        return False, "В копии нет статистики (traffic.db)"
    if want_users and "ocpasswd" not in got:
        return False, "В копии нет списка пользователей (ocpasswd)"
    users = None
    if want_users:
        users = got["ocpasswd"].decode("utf-8", "replace")
        lines = [l for l in users.splitlines() if l.strip()]
        names = [l.split(":")[0] for l in lines]
        if len(lines) > 5000 or len(set(names)) != len(names) or not all(PASSWD_LINE.match(l) for l in lines):
            return False, "Список пользователей в копии повреждён"
        users = "".join(l + "\n" for l in lines)
    tmp = DB_PATH + ".restore"
    if want_db:
        with open(tmp, "wb") as f:
            f.write(got["traffic.db"])
        try:
            chk = sqlite3.connect(tmp)
            good = chk.execute("PRAGMA integrity_check").fetchone()[0] == "ok" and \
                "daily" in {r[0] for r in chk.execute("SELECT name FROM sqlite_master WHERE type='table'")}
            chk.close()
        except sqlite3.Error:
            good = False
        if not good:
            os.remove(tmp)
            return False, "База статистики в копии повреждена"
    safe = os.path.join(os.path.dirname(DB_PATH), "pre-restore-%d.tar.gz" % time.time())
    with os.fdopen(os.open(safe, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "wb") as f:
        f.write(backup())
    if want_users:
        if HELPER:
            rc, _, err = hrun("passwd-restore", inp=users)
            if rc:
                return False, "Не удалось записать пользователей: " + err.strip()[:150]
        else:
            with LOCK:
                write_users([l.split(":") for l in users.splitlines()])
    if want_db:
        src = sqlite3.connect(tmp)
        with LOCK:
            src.backup(db)
        src.close()
        os.remove(tmp)
    # схема и кэши (рекорды, заметки) перечитываются при старте: перезапускаем сами себя
    threading.Timer(1.5, lambda: os._exit(0)).start()
    return True, "Восстановлено. Панель перезапускается, обновите страницу через несколько секунд. Прежние данные сохранены в " + safe


def fw_run(args):
    if HELPER and helper_args(args):
        args = ["sudo", "-n", HELPER] + helper_args(args)
    r = subprocess.run(args, capture_output=True, text=True, timeout=15, env=dict(os.environ, LC_ALL="C"))
    return r.returncode, r.stdout, r.stderr


def _ports_match(spec, port):
    """'3000', '3000:3010', '80,3000' -> входит ли port."""
    for p in spec.split(","):
        a, _, b = p.partition(":")
        if a.isdigit() and int(a) <= port <= int(b if b.isdigit() else a):
            return True
    return False


def _src(x):
    """Источник правила: '' = откуда угодно, иначе IP или подсеть."""
    x = re.sub(r"\s+on\s+\S+$", "", re.sub(r"\s*\(v6\)$", "", x.strip()))
    if x.lower() in ("", "anywhere", "any", "0.0.0.0/0", "::/0"):
        return ""
    return re.sub(r"/(32|128)$", "", x)


def _ufw_rules(text, port):
    allow, deny = [], []
    m = re.search(r"Default:\s*(\w+)\s*\(incoming\)", text)
    closed = bool(m) and m.group(1) in ("deny", "reject")
    for l in text.splitlines():
        p = re.split(r"\s{2,}", l.split("#")[0].strip())
        if len(p) != 3:
            continue
        to, act, frm = p
        a = act.split()
        if a[0] not in ("ALLOW", "DENY", "REJECT", "LIMIT") or (len(a) > 1 and a[1] != "IN"):
            continue
        spec = re.sub(r"\s+on\s+\S+$", "", re.sub(r"\s*\(v6\)$", "", to)).split()[-1]
        proto = None
        if "/" in spec:
            spec, proto = spec.split("/", 1)
        if proto == "udp" or (spec.lower() != "anywhere" and not _ports_match(spec, port)):
            continue
        (allow if a[0] in ("ALLOW", "LIMIT") else deny).append(_src(frm))
    return allow, deny, closed


def _ipt_rules(text, port):
    allow, deny, closed = [], [], False
    for l in text.splitlines():
        t = l.split()
        if t[:2] == ["-P", "INPUT"] and len(t) > 2:
            closed = t[2] in ("DROP", "REJECT")
            continue
        if t[:2] != ["-A", "INPUT"] or "!" in t:
            continue
        opt = lambda k: t[t.index(k) + 1] if k in t and t.index(k) + 1 < len(t) else None
        tgt, proto = opt("-j"), opt("-p")
        if tgt not in ("ACCEPT", "DROP", "REJECT") or proto not in (None, "tcp", "6"):
            continue
        src = _src(opt("-s") or "")
        if opt("--match-set"):
            src = "ipset:" + opt("--match-set")
        ports = opt("--dport") or opt("--dports")
        mods = {t[i + 1] for i, x in enumerate(t) if x == "-m" and i + 1 < len(t)}
        if ports is None:
            if proto is not None or "-i" in t or "-o" in t or mods - {"comment"}:
                continue  # established, loopback и прочие служебные правила
            if tgt != "ACCEPT" and not src:
                closed = True  # финальный DROP/REJECT для всех
                continue
        elif not _ports_match(ports, port):
            continue
        (allow if tgt == "ACCEPT" else deny).append(src)
    return allow, deny, closed


def _fw_read():
    """Правила файрвола читаем один раз: ('ufw'|'iptables', текст), (None, '') без файрвола, ('iptables', None) если не прочитали."""
    try:
        if shutil.which("ufw"):
            text = fw_run(["ufw", "status", "verbose"])[1]
            if "Status: active" in text:
                return "ufw", text
        if shutil.which("iptables"):
            rc, text, _ = fw_run(["iptables", "-S", "INPUT"])
            return ("iptables", text) if not rc else ("iptables", None)
    except Exception:
        return "error", None
    return None, ""


def panel_access(port=None, fw=None):
    """Только чтение: кому файрвол разрешает вход на порт (по умолчанию порт панели)."""
    port = port if port is not None else int(E("OCW_PORT", "0") or 0)
    res = dict(mode="all", ips=[], blocked=[], src="none", port=port)
    src_, text = fw if fw is not None else _fw_read()
    if src_ == "error":
        return dict(res, mode="unknown")
    if src_ == "iptables" and text is None:
        return dict(res, mode="unknown", src="iptables")
    if src_ is None:
        return res
    res["src"] = src_
    try:
        allow, deny, closed = _ufw_rules(text, port) if src_ == "ufw" else _ipt_rules(text, port)
    except Exception:
        return dict(res, mode="unknown")
    ips = sorted({x for x in allow if x})
    res["blocked"] = sorted({x for x in deny if x})
    if "" in allow:
        res["mode"] = "all"
    elif ips:
        res["mode"], res["ips"] = ("limited" if ("" in deny or closed) else "all"), ips
        if res["mode"] == "all":
            res["ips"] = []
    else:
        res["mode"] = "closed" if ("" in deny or closed) else "all"
    return res


def firewall():
    out = []
    if shutil.which("ufw"):
        text = run(["ufw", "status", "verbose"])[1].strip()
        out.append("UFW:\n" + text)
        if "Status: active" in text:
            return out[0]
    if shutil.which("iptables"):
        rules = run(["iptables", "-S", "INPUT"])[1].strip().splitlines()
        out.append("iptables, цепочка INPUT:\n" + "\n".join(rules[:60]) + ("\n..." if len(rules) > 60 else ""))
    return "\n\n".join(out) or "ufw и iptables не найдены"


def vpn_port():
    if E("OCW_VPN_PORT"):
        return int(E("OCW_VPN_PORT"))
    try:
        with open(E("OCW_OCSERV_CONF", "/etc/ocserv/ocserv.conf")) as f:
            for l in f:
                m = re.match(r"\s*tcp-port\s*=\s*(\d+)", l)
                if m:
                    return int(m.group(1))
    except OSError:
        pass
    return 443


def rename_user(old, new):
    if not NAME_RE.match(new):
        return False, "Имя: латиница, цифры, _ . - (до 32 символов)"
    with LOCK:
        rows = read_users()
        if any(r[0] == new for r in rows):
            return False, "Такое имя уже есть"
        hit = False
        for r in rows:
            if r[0] == old:
                r[0], hit = new, True
        if not hit:
            return False, "Пользователь не найден"
        if HELPER:
            rc, _, err = hrun("passwd-rename", old, new)
            if rc:
                raise RuntimeError(err.strip()[:200] or "не удалось переименовать")
        else:
            write_users(rows)
        for t in ("daily", "fine", "limits", "seen", "ips", "notes"):
            db.execute("DELETE FROM %s WHERE user=?" % t, (new,))  # остатки старого аккаунта с таким именем
            db.execute("UPDATE %s SET user=? WHERE user=?" % t, (new, old))
        db.execute("DELETE FROM peaks WHERE scope=?", (new,))
        db.execute("UPDATE peaks SET scope=? WHERE scope=?", (new, old))
        db.commit()
    if old in PEAKS:
        PEAKS[new] = PEAKS.pop(old)
    if old in UHIST:
        UHIST[new] = UHIST.pop(old)
    d = E("OCW_PERUSER_DIR", "/etc/ocserv/config-per-user")
    try:
        if os.path.exists(os.path.join(d, old)) and not os.path.exists(os.path.join(d, new)):
            os.rename(os.path.join(d, old), os.path.join(d, new))
    except OSError:
        pass
    run(["occtl", "disconnect", "user", old])
    return True, "Переименован"


def block_user(name, block):
    if not any(r[0] == name for r in read_users()):
        return False, "Пользователь не найден"
    set_lock(name, block)
    with LOCK:  # ручное решение: автоматика лимитов эту блокировку не снимает
        db.execute("UPDATE limits SET auto_locked=0 WHERE user=?", (name,))
        db.commit()
    if block:
        run(["occtl", "disconnect", "user", name])
        return True, "Доступ остановлен, сессии отключены"
    enforce()
    if any(r[0] == name and r[2].startswith("!") for r in read_users()):
        return True, "Лимит исчерпан или срок истёк: блокировка вернулась. Измените лимиты."
    return True, "Доступ возобновлён"


def set_note(name, text):
    text = text.strip()[:300]
    with LOCK:
        if text:
            db.execute("INSERT INTO notes VALUES(?,?) ON CONFLICT(user) DO UPDATE SET text=excluded.text", (name, text))
        else:
            db.execute("DELETE FROM notes WHERE user=?", (name,))
        db.commit()
    return True, "Заметка сохранена"


def state():
    on = online() or []
    for s in on:
        s["spd"] = LIVE.get("sessions", {}).get(str(s["id"]))
    names_on = {s["user"] for s in on}
    today = msk_today().isoformat()
    with LOCK:
        rows = db.execute(
            "SELECT user, SUM(rx), SUM(tx), SUM(CASE WHEN day=? THEN rx ELSE 0 END), "
            "SUM(CASE WHEN day=? THEN tx ELSE 0 END) FROM daily GROUP BY user",
            (today, today)).fetchall()
    tot = {r[0]: r[1:] for r in rows}
    with LOCK:
        month = {u: (a or 0) + (b or 0) for u, a, b in db.execute(
            "SELECT user, SUM(rx), SUM(tx) FROM daily WHERE day >= ? GROUP BY user", (month_start(),))}
        lim = {r[0]: r[1:3] for r in db.execute("SELECT user, quota_gb, expires FROM limits")}
        seen = {r[0]: dict(ip=r[1], place=r[2], cc=r[3], ts=r[4])
                for r in db.execute("SELECT user, ip, place, cc, ts FROM seen")}
        notes = {r[0]: r[1] for r in db.execute("SELECT user, text FROM notes")}
    now = int(time.time())
    per = {}
    with LOCK:
        for key, since in (("h", now - 3600), ("d", day_start())):
            for u, v in db.execute("SELECT user, SUM(rx + tx) FROM fine WHERE b >= ? GROUP BY user", (since,)):
                per.setdefault(u, {})[key] = v or 0
        for key, days in (("w", 7), ("m", 30), ("y", 365)):
            since = (msk_today() - timedelta(days=days - 1)).isoformat()
            for u, v in db.execute("SELECT user, SUM(rx + tx) FROM daily WHERE day >= ? GROUP BY user", (since,)):
                per.setdefault(u, {})[key] = v or 0
    users = []
    for r in read_users():
        t = tot.get(r[0], (0, 0, 0, 0))
        q, ex = lim.get(r[0], (None, None))
        users.append(dict(name=r[0], online=r[0] in names_on, rx=t[0], tx=t[1], trx=t[2], ttx=t[3],
                          month=month.get(r[0], 0), per=per.get(r[0], {}), quota=q, exp=ex, locked=r[2].startswith("!"), last=seen.get(r[0]), peak=PEAKS.get(r[0]), note=notes.get(r[0])))
    return dict(online=on, users=users, vpn_port=vpn_port(), vpn_host=E("OCW_VPN_HOST", ""))


def month_start():
    return msk_today().replace(day=1).isoformat()


def set_lock(name, lock):
    """Блокировка = '!' перед хэшем в ocpasswd (как делает ocpasswd -l)."""
    changed = False
    with LOCK:
        rows = read_users()
        for r in rows:
            if r[0] == name:
                locked = r[2].startswith("!")
                if lock and not locked:
                    r[2], changed = "!" + r[2], True
                elif not lock and locked:
                    r[2], changed = r[2][1:], True
        if changed:
            if HELPER:
                hrun("passwd-lock", name, "1" if lock else "0")
            else:
                write_users(rows)
    return changed


def enforce():
    """Блокирует пользователей с превышенной месячной квотой или истёкшим сроком."""
    today = msk_today().isoformat()
    with LOCK:
        lim = db.execute("SELECT user, quota_gb, expires, auto_locked FROM limits").fetchall()
        used = {u: (a or 0) + (b or 0) for u, a, b in db.execute(
            "SELECT user, SUM(rx), SUM(tx) FROM daily WHERE day >= ? GROUP BY user", (month_start(),))}
    for user, quota, exp, auto in lim:
        over = bool(quota) and used.get(user, 0) >= quota * 1024 ** 3
        expired = bool(exp) and today > exp
        if over or expired:
            if set_lock(user, True):
                notify("%s заблокирован: %s" % (user, "превышена квота" if over else "истёк срок"))
                with LOCK:
                    db.execute("UPDATE limits SET auto_locked=1 WHERE user=?", (user,))
                    db.commit()
            run(["occtl", "disconnect", "user", user])
        elif auto:
            set_lock(user, False)
            with LOCK:
                db.execute("UPDATE limits SET auto_locked=0 WHERE user=?", (user,))
                db.commit()


def set_limits(name, quota, exp):
    quota = float(quota) if quota not in (None, "") else None
    if quota is not None and not 0 <= quota < 1e9:
        return False, "Лимит: число от 0"
    try:
        exp = date.fromisoformat(exp).isoformat() if exp else ""
    except ValueError:
        return False, "Дата: ГГГГ-ММ-ДД"
    with LOCK:
        db.execute("INSERT INTO limits(user, quota_gb, expires) VALUES(?,?,?) ON CONFLICT(user) "
                   "DO UPDATE SET quota_gb = excluded.quota_gb, expires = excluded.expires",
                   (name, quota or None, exp or None))
        db.commit()
    enforce()
    return True, "Лимиты сохранены"


def audit(ip, action, target="", detail=""):
    try:
        with LOCK:
            db.execute("INSERT INTO audit(ts, ip, action, target, detail) VALUES(?,?,?,?,?)",
                       (int(time.time()), ip or "", action, target or "", (detail or "")[:300]))
            db.commit()
    except Exception as e:
        print("audit:", e, flush=True)


def audit_action(path, d):
    n = str(d.get("name", ""))
    if path == "/api/disconnect": return "disconnect", n or "id:%s" % d.get("id"), ""
    if path == "/api/user": return "user_save", n, ""
    if path == "/api/user/delete": return "user_delete", n, ""
    if path == "/api/user/rename": return "user_rename", n, "-> " + str(d.get("new", ""))
    if path == "/api/user/block": return ("user_block" if d.get("block") else "user_unblock"), n, ""
    if path == "/api/limits": return "limits", n, "квота=%s до=%s" % (d.get("quota") or "-", d.get("exp") or "-")
    if path == "/api/ocserv": return "ocserv_" + str(d.get("action")), "", ""
    if path == "/api/peaks/reset": return "peaks_reset", "", ""
    if path.startswith("/api/settings/"):
        w = path.rsplit("/", 1)[1]
        return "setting_" + w, "", (str(d.get("host", "")) if w == "vpn" else "")
    return None


def prune():
    with LOCK:
        db.execute("DELETE FROM audit WHERE ts < ?", (int(time.time()) - 180 * 86400,))
        db.execute("DELETE FROM fine WHERE b < ?", (int(time.time()) - 3 * 86400,))
        db.commit()


def history(user, rng="month"):
    """Трафик по периодам: hour (5 мин), day (часы с 00:00 по UTC+3), week/month (дни), year (месяцы)."""
    uw, up = (" AND user = ?", (user,)) if user else ("", ())
    pack = lambda t, v: dict(t=t, b=v[0] + v[1], rx=v[0], tx=v[1])
    with LOCK:
        if rng == "day":
            start = day_start()
            got = {r[0]: r[1:] for r in db.execute(
                "SELECT (b / 3600) * 3600, SUM(rx), SUM(tx) FROM fine WHERE b >= ? AND b < ?" + uw + " GROUP BY 1",
                (start, start + 86400) + up)}
            return [pack("%02d:00" % hr, got.get(start + hr * 3600, (0, 0))) for hr in range(24)]
        if rng == "hour":
            step, n = 300, 12
            end = int(time.time()) // step * step
            got = {r[0]: r[1:] for r in db.execute(
                "SELECT (b / ?) * ?, SUM(rx), SUM(tx) FROM fine WHERE b >= ?" + uw + " GROUP BY 1",
                (step, step, end - (n - 1) * step) + up)}
            return [pack(time.strftime("%H:%M", time.localtime(t)), got.get(t, (0, 0)))
                    for t in range(end - (n - 1) * step, end + 1, step)]
        if rng == "year":
            y, m = msk_today().year, msk_today().month
            months = []
            for i in range(11, -1, -1):
                yy, mm = y, m - i
                while mm < 1:
                    mm, yy = mm + 12, yy - 1
                months.append("%04d-%02d" % (yy, mm))
            got = {r[0]: r[1:] for r in db.execute(
                "SELECT substr(day, 1, 7), SUM(rx), SUM(tx) FROM daily WHERE day >= ?" + uw + " GROUP BY 1",
                (months[0] + "-01",) + up)}
            return [pack(mo, got.get(mo, (0, 0))) for mo in months]
        days = 7 if rng == "week" else 30
        since = (msk_today() - timedelta(days=days - 1)).isoformat()
        got = {r[0]: r[1:] for r in db.execute(
            "SELECT day, SUM(rx), SUM(tx) FROM daily WHERE day >= ?" + uw + " GROUP BY day", (since,) + up)}
    return [pack(d[5:], got.get(d, (0, 0))) for d in
            ((msk_today() - timedelta(days=i)).isoformat() for i in range(days - 1, -1, -1))]


def make_cookie():
    exp = str(int(time.time()) + 7 * 86400)
    return exp + "." + hmac.new(SECRET, exp.encode(), hashlib.sha256).hexdigest()


def valid(c):
    try:
        exp, sig = c.split(".")
        good = hmac.new(SECRET, exp.encode(), hashlib.sha256).hexdigest()
        return hmac.compare_digest(sig, good) and int(exp) > time.time()
    except Exception:
        return False


STYLE = """<meta charset=utf-8><meta name=viewport content="width=device-width,initial-scale=1"><meta name=color-scheme content=dark><meta name=theme-color content=#0d1117>
<link rel=icon type=image/svg+xml href="data:image/svg+xml,%3Csvg%20xmlns='http://www.w3.org/2000/svg'%20viewBox='0%200%2064%2064'%3E%3Crect%20width='64'%20height='64'%20rx='14'%20fill='%230d1117'/%3E%3Cpath%20d='M32%208%2052%2016v14c0%2013-8.5%2022-20%2026C20.5%2052%2012%2043%2012%2030V16z'%20fill='%231f6feb'/%3E%3Cpath%20d='M32%208%2052%2016v14c0%2013-8.5%2022-20%2026z'%20fill='%2358a6ff'%20opacity='.55'/%3E%3Cpath%20d='M23%2031l6%206%2012-13'%20fill='none'%20stroke='%23fff'%20stroke-width='5'%20stroke-linecap='round'%20stroke-linejoin='round'/%3E%3C/svg%3E">
<style>
:root{--bg:#0d1117;--panel:#161b22;--bd:#30363d;--tx:#e6edf3;--mu:#8b949e;--bl:#58a6ff;--gr:#3fb950;--rd:#f85149;--yl:#d29922}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--tx);font:14px/1.5 -apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif}
header{background:var(--panel);border-bottom:1px solid var(--bd);padding:12px 24px;display:flex;align-items:center;justify-content:space-between}
header b{font-size:16px}header span{color:var(--mu);margin-left:8px}
main{max-width:1150px;margin:24px auto;padding:0 16px}
.cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(210px,1fr));gap:12px;margin-bottom:16px}
.card,.panel{background:var(--panel);border:1px solid var(--bd);border-radius:8px}
.card{padding:14px 16px}.card small{color:var(--mu);display:block}.card b{font-size:26px;font-weight:600}
.panel{margin-bottom:16px;overflow:hidden}
.panel h2{margin:0;padding:12px 16px;font-size:14px;border-bottom:1px solid var(--bd);display:flex;gap:8px;align-items:center;justify-content:space-between}
.w{overflow-x:auto}table{border-collapse:collapse;width:100%}
th{color:var(--mu);font-weight:500;text-align:left;font-size:12px}
th,td{padding:8px 16px;border-bottom:1px solid var(--bd);white-space:nowrap}
tr:last-child td{border-bottom:0}tbody tr:hover{background:#1c2128}
button,select,input{font:inherit;color:var(--tx);background:#21262d;border:1px solid var(--bd);border-radius:6px;padding:4px 12px}
button{cursor:pointer}button:hover{background:#30363d;border-color:var(--mu)}
button.pr{background:#238636;border-color:#2ea043}button.pr:hover{background:#2ea043}
button.dn:hover{background:#da3633;border-color:var(--rd)}
.b{display:inline-block;padding:0 8px;border-radius:12px;font-size:12px;border:1px solid}
.b.on{color:var(--gr);border-color:#238636}.b.off{color:var(--mu);border-color:var(--bd)}.b.lk{color:var(--rd);border-color:var(--rd)}
.cc{display:inline-block;min-width:26px;text-align:center;font-size:11px;font-weight:600;background:#0d1117;border:1px solid var(--bd);border-radius:4px;margin-right:6px;color:var(--bl)}
.bar{height:6px;background:#21262d;border-radius:3px;min-width:110px;margin-top:4px;overflow:hidden}
.bar i{display:block;height:100%;background:var(--bl)}.bar.w1 i{background:var(--yl)}.bar.w2 i{background:var(--rd)}
.chips{display:flex;flex-wrap:wrap;gap:6px;margin:6px 0 10px}.chip{border:1px solid var(--bd);border-radius:6px;padding:3px 10px;font-family:monospace}.mu{color:var(--mu)}.pad{padding:12px 16px}.form{padding:12px 16px;display:flex;gap:8px;flex-wrap:wrap;align-items:center}
pre{margin:0;padding:12px 16px;max-height:18rem;overflow:auto;font-size:12px;color:var(--mu)}
.lg{max-width:340px;margin:12vh auto}.lg .panel{padding:20px}.lg input{width:100%;margin:12px 0}.lg button{width:100%}
.seg{display:inline-flex}.seg button{border-radius:0;margin-left:-1px;padding:4px 10px}.seg button:first-child{border-radius:6px 0 0 6px;margin:0}
.seg button:last-child{border-radius:0 6px 6px 0}.seg button.act{background:#1f6feb;border-color:#1f6feb;color:#fff}
[hidden]{display:none!important}tbody tr.clk{cursor:pointer}
.ulink{color:var(--bl);font-weight:600;text-decoration:none}.ulink::after{content:' ›';color:var(--mu)}
tbody tr.clk:hover .ulink{text-decoration:underline}
tbody tr.clk td:first-child{box-shadow:inset 3px 0 0 transparent}tbody tr.clk:hover td:first-child{box-shadow:inset 3px 0 0 var(--bl)}
.top{display:flex;align-items:center;gap:12px;margin-bottom:12px;flex-wrap:wrap}
.kv{display:grid;grid-template-columns:170px 1fr;gap:8px 16px;padding:14px 16px}
.row2{display:flex;gap:8px;flex-wrap:wrap;align-items:center;padding:10px 16px;border-bottom:1px solid var(--bd)}.row2:last-child{border:0}
.row2 .lb{width:130px;color:var(--mu)}
.conn{display:flex;gap:20px;padding:16px;flex-wrap:wrap}.qrw{width:210px;max-width:100%}
.cf{flex:1;min-width:240px;display:flex;flex-direction:column;gap:8px}.cf input,.cf select{width:100%}
#p{font-family:ui-monospace,Consolas,monospace;min-width:230px}
@media(max-width:720px){
.qrw{margin:0 auto}.kv{grid-template-columns:110px 1fr}.row2 .lb{width:100%}.row2 input,.row2 button{flex:1 1 100%}
header{padding:10px 14px}header span{display:none}
main{margin:14px auto;padding:0 10px}
.cards{grid-template-columns:1fr 1fr;gap:8px}.card{padding:10px 12px}.card b{font-size:20px}
button,select,input{font-size:16px;min-height:40px}
.form input,.form button{flex:1 1 100%}.panel h2{flex-wrap:wrap}
table,tbody,tr,td{display:block;width:100%}thead{display:none}
tbody tr{padding:8px 14px;border-bottom:1px solid var(--bd)}tbody tr:last-child{border-bottom:0}
td{border:0;padding:4px 0;display:flex;justify-content:space-between;align-items:center;gap:12px;white-space:normal;text-align:right}
td::before{content:attr(data-label);color:var(--mu);text-align:left;flex:none}
td:first-child{font-weight:600;font-size:15px}td[colspan]{justify-content:center}
td>div{text-align:right}.bar{width:150px;margin-left:auto}
.lg{margin:6vh auto}
#p{min-width:0}.seg{flex-wrap:wrap}.chip{word-break:break-all}.top{gap:8px}.form{padding:10px 12px}.kv{padding:12px}.conn{padding:12px}
.hero{padding:16px 14px}.brand-xl{font-size:26px}.row2{padding:10px 12px}
}
html.light{--bg:#f6f8fa;--panel:#fff;--bd:#d0d7de;--tx:#1f2328;--mu:#59636e;--bl:#0969da;--gr:#1a7f37;--rd:#cf222e;--yl:#9a6700}
html.light button,html.light select,html.light input{background:#f6f8fa}
html.light button:hover,html.light tbody tr:hover{background:#eaeef2}
html.light button.pr{background:#1f883d;color:#fff}html.light button.dn:hover{background:#cf222e;color:#fff}
html.light .seg button.act{background:#0969da;color:#fff}
html.light .cc,html.light .bar{background:#eaeef2}html.light svg line{stroke:#d0d7de}
.bw{background:linear-gradient(90deg,#a5d6ff,#58a6ff);-webkit-background-clip:text;background-clip:text;color:transparent}
html.light .bw{background:linear-gradient(90deg,#0969da,#1f6feb);-webkit-background-clip:text;background-clip:text}
.bm{color:var(--mu);font-weight:300;padding:0 1px}
.bp{background:linear-gradient(90deg,#7ee787,#3fb950);-webkit-background-clip:text;background-clip:text;color:transparent}
html.light .bp{background:linear-gradient(90deg,#2da44e,#1a7f37);-webkit-background-clip:text;background-clip:text}
.bt{white-space:nowrap}.brand{display:flex;align-items:center;gap:9px;font-size:18px;font-weight:800;letter-spacing:-.3px}.brand b{font-size:inherit;font-weight:inherit}
.hero{position:relative;overflow:hidden;border:1px solid var(--bd);border-radius:12px;margin-bottom:16px;padding:28px 30px;min-height:168px;background:radial-gradient(900px 260px at 88% -30%,#1f6feb55,transparent 62%),radial-gradient(600px 240px at 8% 130%,#3fb95030,transparent 60%),var(--panel)}
.hero-t{position:relative;z-index:1;max-width:58%}.brand-xl{font-size:40px;font-weight:800;letter-spacing:-.8px;line-height:1.1}.brand-xl b{font-size:inherit;font-weight:inherit}
.hero-s{color:var(--mu);margin:8px 0 14px;font-size:15px}
.chips span[role=button]{cursor:pointer;transition:.15s}.chips span[role=button]:hover,.chips span[role=button]:focus-visible{border-color:var(--ac,#58a6ff);color:var(--tx,#fff);outline:0}.panel{scroll-margin-top:70px}.chips span{display:inline-block;border:1px solid var(--bd);border-radius:12px;padding:0 10px;margin:0 6px 6px 0;font-size:12px;color:var(--mu);background:var(--bg)}
.hero-art{position:absolute;right:0;top:0;height:100%;width:50%}
.hero-art .ring circle{stroke:var(--bd)}.hero-art .nodes circle{fill:var(--bg)}
.flow line,html.light .flow line{stroke:#1f6feb;stroke-dasharray:4 6;animation:wfl 1.6s linear infinite}@keyframes wfl{to{stroke-dashoffset:-20}}
.nd{animation:wpl 3s ease-in-out infinite}@keyframes wpl{50%{opacity:.35}}
.spin{transform-box:fill-box;transform-origin:center;animation:wsp 60s linear infinite}@keyframes wsp{to{transform:rotate(360deg)}}
@media(prefers-reduced-motion:reduce){.flow line,.nd,.spin{animation:none}}
@media(max-width:720px){header .brand{font-size:16px}header button{font-size:14px;min-height:36px;padding:4px 10px}.hero{padding:20px 18px;min-height:130px}.hero-t{max-width:100%}.brand-xl{font-size:30px}.hero-art{opacity:.28;width:100%}}
html[data-th="dark"]{--bg:#0d1117;--panel:#161b22;--p2:#21262d;--bd:#30363d;--tx:#e6edf3;--mu:#8b949e;--bl:#58a6ff;--gr:#3fb950;--rd:#f85149;--yl:#d29922;--ac:#1f6feb}
html[data-th="light"]{--bg:#f6f8fa;--panel:#ffffff;--p2:#eaeef2;--bd:#d0d7de;--tx:#1f2328;--mu:#59636e;--bl:#0969da;--gr:#1a7f37;--rd:#cf222e;--yl:#9a6700;--ac:#0969da}
html[data-th="midnight"]{--bg:#05070d;--panel:#0c111b;--p2:#151c2b;--bd:#1f2a3d;--tx:#dbe4f5;--mu:#7d8aa5;--bl:#6ea8ff;--gr:#3ddc97;--rd:#ff6b7a;--yl:#e0b04a;--ac:#3b6cff}
html[data-th="nord"]{--bg:#2e3440;--panel:#3b4252;--p2:#434c5e;--bd:#4c566a;--tx:#eceff4;--mu:#a3adc2;--bl:#88c0d0;--gr:#a3be8c;--rd:#bf616a;--yl:#ebcb8b;--ac:#5e81ac}
html[data-th="solar"]{--bg:#002b36;--panel:#073642;--p2:#0b4452;--bd:#17566a;--tx:#eee8d5;--mu:#93a1a1;--bl:#4aa8e0;--gr:#859900;--rd:#dc322f;--yl:#b58900;--ac:#268bd2}
html[data-th]:not([data-th=dark]):not([data-th=light]) button,html[data-th]:not([data-th=dark]):not([data-th=light]) select,html[data-th]:not([data-th=dark]):not([data-th=light]) input{background:var(--p2)}
html[data-th]:not([data-th=dark]):not([data-th=light]) button:hover,html[data-th]:not([data-th=dark]):not([data-th=light]) tbody tr:hover{background:var(--bd)}
html[data-th]:not([data-th=dark]):not([data-th=light]) button.pr{background:var(--ac);color:#fff}
html[data-th]:not([data-th=dark]):not([data-th=light]) .seg button.act{background:var(--ac);color:#fff}
html[data-th]:not([data-th=dark]):not([data-th=light]) .cc,html[data-th]:not([data-th=dark]):not([data-th=light]) .bar{background:var(--p2)}
html[data-th]:not([data-th=dark]):not([data-th=light]) svg line{stroke:var(--bd)}
</style><script>try{var t=localStorage.getItem('helper_th')||localStorage.getItem('ocw_th')||'dark';if(t=='system')t=matchMedia('(prefers-color-scheme: light)').matches?'light':'dark';document.documentElement.setAttribute('data-th',t);if(t=='light')document.documentElement.className='light'}catch(e){}</script>"""

LOGIN = STYLE + """<title>WEB-oc-Panel</title><svg width=0 height=0 style='position:absolute' aria-hidden=true><defs><linearGradient id=wg1 x1=0 y1=0 x2=1 y2=1><stop offset=0 stop-color='#79c0ff'/><stop offset=1 stop-color='#1f6feb'/></linearGradient><symbol id=wl viewBox='0 0 64 64'><path d='M32 5 55 14.5v15.5c0 14.5-9.8 24.2-23 29C18.8 54.2 9 44.5 9 30V14.5z' fill='url(#wg1)'/><path d='M32 5 55 14.5v15.5c0 14.5-9.8 24.2-23 29z' fill='#fff' opacity='.13'/><path d='M21.5 31.5l7.5 7.5 14.5-15.5' fill='none' stroke='#fff' stroke-width='5' stroke-linecap='round' stroke-linejoin='round'/></symbol></defs></svg><div class=lg><div class=panel><div style='text-align:center;margin-bottom:4px'><svg width=60 height=60><use href='#wl'/></svg><div class=brand-xl style=font-size:28px><b class=bw>WEB</b><b class=bm>-oc-</b><b class=bp>Panel</b></div><div class=mu style='margin-top:4px;font-size:13px'>Панель управления OpenConnect VPN</div></div>
<form method=post action=/login><input type=password name=p placeholder=Пароль autofocus><button class=pr>Войти</button>
<p id=e style=color:var(--rd);margin:8px 0 0></p></form></div></div>
<script>if(location.search.includes('e=1'))e.textContent='Неверный пароль'</script>"""

APP = STYLE + """<title>WEB-oc-Panel</title><svg width=0 height=0 style='position:absolute' aria-hidden=true><defs><linearGradient id=wg1 x1=0 y1=0 x2=1 y2=1><stop offset=0 stop-color='#79c0ff'/><stop offset=1 stop-color='#1f6feb'/></linearGradient><symbol id=wl viewBox='0 0 64 64'><path d='M32 5 55 14.5v15.5c0 14.5-9.8 24.2-23 29C18.8 54.2 9 44.5 9 30V14.5z' fill='url(#wg1)'/><path d='M32 5 55 14.5v15.5c0 14.5-9.8 24.2-23 29z' fill='#fff' opacity='.13'/><path d='M21.5 31.5l7.5 7.5 14.5-15.5' fill='none' stroke='#fff' stroke-width='5' stroke-linecap='round' stroke-linejoin='round'/></symbol></defs></svg>
<header><div class=brand><svg width=28 height=28><use href='#wl'/></svg><div class=bt><b class=bw>WEB</b><b class=bm>-oc-</b><b class=bp>Panel</b></div></div><div style=display:flex;gap:8px><button onclick="location.hash=location.hash=='#security'?'':'security'">Безопасность</button><button onclick="location.hash=location.hash=='#settings'?'':'settings'">Настройки</button>@@LOGOUT@@</div></header>
<main><div id=vm><section class=hero><div class=hero-t><div class=brand-xl><b class=bw>WEB</b><b class=bm>-oc-</b><b class=bp>Panel</b></div><div class=hero-s>Панель управления OpenConnect VPN</div><div class=chips><span role=button tabindex=0 onclick="go('','Пользователи')">Пользователи</span><span role=button tabindex=0 onclick="go('','Скорость VPN')">Трафик и скорость</span><span role=button tabindex=0 onclick="go('#settings','База GeoIP')">GeoIP</span><span role=button tabindex=0 onclick="go('#security','Сканеры')">Безопасность</span></div></div><svg class=hero-art viewBox='0 0 460 200' preserveAspectRatio='xMaxYMid meet' aria-hidden=true><defs><radialGradient id=wg2 cx=.5 cy=.5 r=.5><stop offset=0 stop-color='#58a6ff' stop-opacity=.5 /><stop offset=1 stop-color='#58a6ff' stop-opacity=0 /></radialGradient></defs><circle cx=330 cy=100 r=98 fill='url(#wg2)'/><g fill=none class=ring><circle class=spin cx=330 cy=100 r=64 stroke-dasharray='3 7'/><circle cx=330 cy=100 r=90 stroke-dasharray='2 9'/></g><g class=flow stroke-width=1.4 fill=none><line x1=330 y1=100 x2=240 y2=44 /><line x1=330 y1=100 x2=222 y2=114 /><line x1=330 y1=100 x2=264 y2=170 /><line x1=330 y1=100 x2=330 y2=22 /><line x1=330 y1=100 x2=420 y2=36 /><line x1=330 y1=100 x2=438 y2=112 /><line x1=330 y1=100 x2=398 y2=172 /></g><g class=nodes stroke-width=2><circle class=nd style='animation-delay:0s' cx=240 cy=44 r=7 stroke='#58a6ff'/><circle class=nd style='animation-delay:0.4s' cx=222 cy=114 r=7 stroke='#3fb950'/><circle class=nd style='animation-delay:0.8s' cx=264 cy=170 r=7 stroke='#58a6ff'/><circle class=nd style='animation-delay:1.2s' cx=330 cy=22 r=7 stroke='#3fb950'/><circle class=nd style='animation-delay:1.6s' cx=420 cy=36 r=7 stroke='#58a6ff'/><circle class=nd style='animation-delay:2s' cx=438 cy=112 r=7 stroke='#3fb950'/><circle class=nd style='animation-delay:2.4s' cx=398 cy=172 r=7 stroke='#58a6ff'/></g><use href='#wl' x=296 y=66 width=68 height=68 /></svg></section>
<div class=cards>
<div class=card><small>Онлайн сейчас</small><b id=c1>0</b></div>
<div class=card><small>Пользователей</small><b id=c2>0</b></div>
<div class=card><small>Трафик сегодня</small><b id=c3>0</b></div>
<div class=card><small>Трафик за месяц</small><b id=c4>0</b></div>
<div class=card><small>Скорость VPN</small><b id=k4 style=font-size:19px>–</b><small id=ks4></small><small id=ks5 style='white-space:pre-line;margin-top:4px'></small></div>
</div>
<div class=panel><h2>Сервис ocserv <span id=svb class='b off'>…</span></h2><div class=form><button onclick="ocs('reload')">Перечитать конфиг</button><button class=dn onclick="ocs('restart')">Перезапустить ocserv</button><button onclick="rst()">Сбросить рекорды скорости</button><span id=upt class=mu></span></div></div>
<div class=panel><h2>Скорость VPN, 1 час <span class=mu style=font-weight:400><b style=color:#58a6ff>●</b> клиентам <b style=color:#3fb950>●</b> от клиентов</span></h2><div class=pad><svg id=ch2 viewBox='0 0 900 170' width=100%></svg></div></div>
<div class=panel><h2>Подключены сейчас</h2><div class=w><table><thead><tr><th>Пользователь<th>Откуда<th>VPN IP<th>Скорость<th>↑ от клиента<th>↓ клиенту<th>Подключён<th></thead><tbody id=on></tbody></table></div></div>
<div class=panel><h2><span>Трафик <span id=tsum class=mu style=font-weight:400></span></span><span class=seg id=rg><button data-r=hour>Час</button><button data-r=day>День</button><button data-r=week>Неделя</button><button data-r=month>Месяц</button><button data-r=year>Год</button></span><select id=cu><option value=''>Все пользователи</select></h2><div class=pad><svg id=ch viewBox='0 0 900 180' width=100%></svg></div></div>
<div class=panel><h2><span>Пользователи <span class=mu style='font-weight:400;font-size:12px'>нажмите на пользователя, чтобы открыть его страницу</span></span><label class=mu style='font-weight:400'>Трафик за <select id=pp title='За какой период показывать трафик'><option value=h>1 час<option value=d>День<option value=w>7 дней<option value=m>30 дней<option value=y>Год</select></label></h2><div class=w><table><thead><tr><th>Имя<th>Статус<th>Откуда<th>Всего<th id=pth>Трафик<th>Действует до<th></thead><tbody id=us></tbody></table></div></div>
<div class=panel><h2>Добавить или сменить пароль</h2><div class=form><input id=n placeholder=Имя><input id=p type=text autocomplete=off spellcheck=false placeholder='Пароль: введите или нажмите «Сгенерировать»'><button onclick=gen()>Сгенерировать</button><button onclick="copy($('#p').value,this)">Копировать</button><button class=pr onclick=add()>Сохранить</button><span id=m class=mu></span></div>
<div class='pad mu' style='padding-top:0;font-size:12px'>Кнопка «Сгенерировать» создаёт пароль из 18 символов: заглавные и строчные буквы, цифры и символы. Можно ввести свой (от 8 символов).</div></div>
<div class=panel><h2>Подключение с телефона</h2><div class=conn>
<div class=qrw><svg id=qr width=100% viewBox='0 0 29 29' shape-rendering=crispEdges></svg></div>
<div class=cf><span class=mu>Адрес сервера</span><input id=sv spellcheck=false autocapitalize=off>
<span class=mu>Пользователь</span><select id=qu></select>
<div class=form style=padding:0><button onclick="copy($('#sv').value,this)">Копировать адрес</button><button onclick="copy($('#qu').value,this)">Копировать логин</button></div>
<span class=mu style=font-size:12px>Отсканируйте QR камерой или сканером и вставьте адрес в поле сервера в приложении. Пароль в QR не передаётся.</span></div></div></div>
</div>
<div id=vu hidden>
<div class=top><button onclick="location.hash=''">← Все пользователи</button><b id=un style=font-size:20px></b><span id=ub></span></div>
<div class=cards>
<div class=card><small>Сегодня</small><b id=u1>0</b></div>
<div class=card><small>За месяц</small><b id=u2>0</b><div class=bar><i id=ub2></i></div><small id=us2></small></div>
<div class=card><small>Всего</small><b id=u3>0</b></div>
<div class=card><small>Макс. скорость</small><div id=u4 style=font-size:14px;margin-top:6px></div></div>
</div>
<div class=panel><h2>Информация</h2><div class=kv id=ui></div></div>
<div class=panel><h2>Сеансы сейчас</h2><div class=w><table><thead><tr><th>Откуда<th>VPN IP<th>Скорость<th>Клиент<th>Подключён<th></thead><tbody id=usess></tbody></table></div></div>
<div class=panel><h2>Откуда подключался <span id=ipn class=mu style=font-weight:400></span></h2><div class=w><table><thead><tr><th>IP<th>Город<th>Последнее подключение<th>Первое подключение<th>Сессий</thead><tbody id=uips></tbody></table></div></div>
<div class=panel><h2><span>Трафик <span id=tsumu class=mu style=font-weight:400></span></span><span class=seg><button data-r=hour>Час</button><button data-r=day>День</button><button data-r=week>Неделя</button><button data-r=month>Месяц</button><button data-r=year>Год</button></span></h2><div class=pad><svg id=chu viewBox='0 0 900 180' width=100%></svg></div></div>
<div class=panel><h2>Скорость, 1 час <span class=mu style=font-weight:400><b style=color:#58a6ff>●</b> клиенту <b style=color:#3fb950>●</b> от клиента</span></h2><div class=pad><svg id=chs viewBox='0 0 900 170' width=100%></svg></div></div>
<div class=panel><h2>Управление <span id=umsg class=mu style=font-weight:400></span></h2>
<div class=row2><span class=lb>Пароль</span><input id=upw type=text autocomplete=off spellcheck=false placeholder='Новый пароль'><button onclick=genU()>Сгенерировать</button><button onclick="copy($('#upw').value,this)">Копировать</button><button class=pr onclick=setPw()>Сменить пароль</button></div>
<div class=row2><span class=lb>Имя</span><input id=urn placeholder='Новое имя'><button onclick=renameU()>Переименовать</button></div>
<div class=row2><span class=lb>Лимиты</span><input id=uq type=number min=0 step=1 placeholder='ГБ в месяц'><input id=ue type=date><button class=pr onclick=saveLim()>Сохранить</button></div>
<div class=row2><span class=lb>Доступ</span><button id=ubk onclick=toggleBlock()>Остановить доступ</button><button id=ukick onclick=kick()>Отключить сейчас</button></div>
<div class=row2><span class=lb>Заметка</span><input id=unote maxlength=300 style=flex:1;min-width:200px><button onclick=saveNote()>Сохранить</button></div>
<div class=row2><span class=lb>Удаление</span><button class=dn onclick=delUser()>Удалить пользователя</button></div>
</div>
</div>
<div id=vsec hidden>
<div class=top><button onclick="location.hash=''">← Назад</button><b style=font-size:20px>Безопасность</b></div>
<div class=panel><h2>Открытые порты <button onclick=loadScans()>Обновить</button></h2><div class=pad><div id=pnote class=mu></div></div><div class=w><table><thead><tr><th>Порт<th>Сервис<th>Файрвол<th>Обращений чужих<th>IP<th>Успешных входов</thead><tbody id=prt></tbody></table></div></div>
<div class=panel><h2>Сканеры и попытки подключения <select id=sd onchange=loadScans()><option value=1>за сутки<option value=7 selected>за 7 дней<option value=30>за 30 дней</select></h2><div class=pad><div id=ssum></div><div id=scity class=chips></div><div class=form><select id=sfp onchange=scView()><option value=''>Все порты</select><select id=sft onchange=scView()><option value=''>Все типы<option value=brute>Брутфорс<option value=portscan>Сканер портов<option value=enum>Перебор имён<option value=probe>Зондирование</select></div><div id=snote class=mu></div></div><div class=w><table><thead><tr><th>IP<th>Город<th>Тип<th>Порты<th>Событий<th>Попыток входа<th>Последнее<th>Имена</thead><tbody id=sct></tbody></table></div></div>
</div>
<div id=vs hidden>
<div class=top><button onclick="location.hash=''">← Назад</button><b style=font-size:20px>Настройки панели</b></div>
<div class=panel><h2>База GeoIP <span id=gst class='b off'>…</span></h2><div class=form><input id=gp spellcheck=false style=flex:1;min-width:240px placeholder='/путь/к/базе.mmdb'><button class=pr onclick=saveGeo()>Применить</button><span id=gm class=mu></span></div>
<div class=mu id=gi style='padding:0 16px 12px;font-size:12px'></div></div>
<div class=panel><h2>Сертификаты <button onclick=settings()>Обновить</button></h2><div class=pad id=cl></div><div class=pad style='padding-top:0'><a class=ulink href=/settings target=_top>Настроить сертификат в Helper</a> <span class=mu>выпуск, свой путь к файлам или самоподписанный: теперь только там</span></div></div>
<div class=panel><h2>Уведомления Telegram</h2><div class=form><input id=tt type=password placeholder='Токен бота (пусто = прежний)'><input id=tc placeholder='Chat id (пусто = выключить)'><button class=pr onclick="save('telegram',{token:tt.value,chat:tc.value})">Сохранить и проверить</button></div></div>
<div class=panel><h2>Резервная копия</h2><div class=form><button onclick="location.href='/api/backup'">Скачать пользователей и статистику</button></div>
<div class=form style='padding-top:0'><input type=file id=rf accept='.gz,.tgz,.tar.gz' style='flex:1;min-width:200px'><label style='display:inline-flex;gap:6px;align-items:center'><input type=checkbox id=rdb checked style=width:auto> статистика</label><label style='display:inline-flex;gap:6px;align-items:center'><input type=checkbox id=rus checked style=width:auto> пользователи</label><button class=dn onclick=restoreB()>Восстановить из копии</button><span id=rm class=mu></span></div>
<div class=mu style='padding:0 16px 12px;font-size:12px'>Перед восстановлением панель сама сохраняет текущие данные на сервере (файл pre-restore-*.tar.gz рядом с базой), затем перезапускается.</div></div>
<div class=panel><h2>Логи <span><button onclick=logs()>ocserv</button> <button onclick="logs('panel')">панель</button></span></h2><pre id=lg></pre></div>
</div>
</main>
<script>
const $=s=>document.querySelector(s);
const fmt=b=>{const u=['Б','КБ','МБ','ГБ','ТБ'];let i=0;while(b>=1024&&i<4){b/=1024;i++}return b.toFixed(i?(b<10?2:1):0)+' '+u[i]};
async function api(p,d){const r=await fetch(p,{method:'POST',body:JSON.stringify(d||{})});if(r.status==401)location.reload();return r.json()}
function el(t,c,x){const e=document.createElement(t);if(c)e.className=c;if(x!=null)e.textContent=x;return e}
function row(cells){const tr=el('tr');cells.forEach(c=>{const td=el('td');if(c instanceof Node)td.append(c);else td.textContent=c==null?'':c;tr.append(td)});return tr}
function empty(n,t){const tr=el('tr'),td=el('td','mu',t);td.colSpan=n;tr.append(td);return tr}
function btn(t,f,c){const b=el('button',c||'',t);b.onclick=f;return b}
function acts(...b){const s=el('span');b.forEach(x=>{s.append(x,' ')});return s}
function place(p,cc,ip){const s=el('span');if(cc)s.append(el('span','cc',cc));s.append(p||(ip?'':'—'));if(ip)s.append(el('span','mu',(p?' ':'')+ip));return s}
function ago(t){const d=Math.floor(Date.now()/1000)-t;if(d<60)return 'только что';if(d<3600)return Math.floor(d/60)+' мин назад';if(d<86400)return Math.floor(d/3600)+' ч назад';return Math.floor(d/86400)+' дн назад'}
function badge(u){return el('span','b '+(u.locked?'lk':u.online?'on':'off'),u.locked?'заблокирован':u.online?'онлайн':'офлайн')}
function usage(u){const w=el('div');w.append(fmt(u.month)+(u.quota?' / '+u.quota+' ГБ':''));if(u.quota){const p=Math.min(100,u.month/(u.quota*1073741824)*100),b=el('div','bar'+(p>=100?' w2':p>=80?' w1':'')),i=el('i');i.style.width=p+'%';b.append(i);w.append(b)}return w}
function lastSeen(u){if(!u.last)return '—';const s=el('span');s.append(place(u.last.place,u.last.cc,u.last.place?'':u.last.ip),el('span','mu',' · '+ago(u.last.ts)));return s}
function qr(text){
 const data=[...new TextEncoder().encode(text)];
 const EC=[-1,10,16,26,18,24,16,18,22,22,26],NB=[-1,1,1,1,2,2,4,4,4,5,5];
 const raw=v=>{let r=(16*v+128)*v+64;if(v>=2){const a=Math.floor(v/7)+2;r-=(25*a-10)*a-55;if(v>=7)r-=36}return r};
 let ver=1;
 for(;;ver++){if(ver>10)throw new Error('long');const cap=Math.floor(raw(ver)/8)-EC[ver]*NB[ver];if(4+(ver<=9?8:16)+8*data.length<=cap*8)break}
 const cap=Math.floor(raw(ver)/8)-EC[ver]*NB[ver],bits=[],put=(v,n)=>{for(let i=n-1;i>=0;i--)bits.push((v>>>i)&1)};
 put(4,4);put(data.length,ver<=9?8:16);data.forEach(b=>put(b,8));
 put(0,Math.min(4,cap*8-bits.length));put(0,(8-bits.length%8)%8);
 for(let p=0xEC;bits.length<cap*8;p^=0xEC^0x11)put(p,8);
 const cw=[];for(let i=0;i<bits.length;i+=8)cw.push(parseInt(bits.slice(i,i+8).join(''),2));
 const mul=(x,y)=>{let z=0;for(let i=7;i>=0;i--){z=(z<<1)^((z>>>7)*0x11D);z^=((y>>>i)&1)*x}return z};
 const nb=NB[ver],ecl=EC[ver],rawc=Math.floor(raw(ver)/8),nShort=nb-rawc%nb,shortLen=Math.floor(rawc/nb);
 const g=new Array(ecl).fill(0);g[ecl-1]=1;
 for(let i=0,root=1;i<ecl;i++){for(let j=0;j<ecl;j++){g[j]=mul(g[j],root);if(j+1<ecl)g[j]^=g[j+1]}root=mul(root,2)}
 const blocks=[];
 for(let i=0,k=0;i<nb;i++){const d=cw.slice(k,k+shortLen-ecl+(i<nShort?0:1));k+=d.length;
  const r=new Array(ecl).fill(0);for(const b of d){const f=b^r.shift();r.push(0);g.forEach((c,j)=>{r[j]^=mul(c,f)})}
  if(i<nShort)d.push(0);blocks.push(d.concat(r))}
 const out=[];for(let i=0;i<blocks[0].length;i++)blocks.forEach((b,j)=>{if(i!=shortLen-ecl||j>=nShort)out.push(b[i])});
 const N=ver*4+17,M=[...Array(N)].map(()=>Array(N).fill(false)),F=[...Array(N)].map(()=>Array(N).fill(false));
 const set=(x,y,v)=>{if(x>=0&&x<N&&y>=0&&y<N){M[y][x]=v;F[y][x]=true}};
 for(let i=0;i<N;i++){set(6,i,i%2==0);set(i,6,i%2==0)}
 [[3,3],[N-4,3],[3,N-4]].forEach(([cx,cy])=>{for(let dy=-4;dy<=4;dy++)for(let dx=-4;dx<=4;dx++){const d=Math.max(Math.abs(dx),Math.abs(dy));set(cx+dx,cy+dy,d!=2&&d!=4)}});
 if(ver>1){const na=Math.floor(ver/7)+2,st=Math.ceil((ver*4+4)/(na*2-2))*2,ps=[6];for(let p=N-7;ps.length<na;p-=st)ps.splice(1,0,p);
  ps.forEach((x,i)=>ps.forEach((y,j)=>{if(!((i==0&&j==0)||(i==0&&j==na-1)||(i==na-1&&j==0)))for(let dy=-2;dy<=2;dy++)for(let dx=-2;dx<=2;dx++)set(x+dx,y+dy,Math.max(Math.abs(dx),Math.abs(dy))!=1)}))}
 const fmt=m=>{let r=m;for(let i=0;i<10;i++)r=(r<<1)^((r>>>9)*0x537);const b=((m<<10)|r)^0x5412,bt=i=>((b>>>i)&1)!=0;
  for(let i=0;i<=5;i++)set(8,i,bt(i));set(8,7,bt(6));set(8,8,bt(7));set(7,8,bt(8));for(let i=9;i<15;i++)set(14-i,8,bt(i));
  for(let i=0;i<8;i++)set(N-1-i,8,bt(i));for(let i=8;i<15;i++)set(8,N-15+i,bt(i));set(8,N-8,true)};
 fmt(0);
 if(ver>=7){let r=ver;for(let i=0;i<12;i++)r=(r<<1)^((r>>>11)*0x1F25);const b=(ver<<12)|r;for(let i=0;i<18;i++){const v=((b>>>i)&1)!=0,a=N-11+i%3,c=Math.floor(i/3);set(a,c,v);set(c,a,v)}}
 for(let i=0,right=N-1;right>=1;right-=2){if(right==6)right=5;
  for(let v=0;v<N;v++)for(let j=0;j<2;j++){const x=right-j,y=((right+1)&2)==0?N-1-v:v;if(!F[y][x]&&i<out.length*8){M[y][x]=((out[i>>>3]>>>(7-(i&7)))&1)!=0;i++}}}
 const mask=m=>{for(let y=0;y<N;y++)for(let x=0;x<N;x++){let inv;switch(m){case 0:inv=(x+y)%2==0;break;case 1:inv=y%2==0;break;case 2:inv=x%3==0;break;case 3:inv=(x+y)%3==0;break;
  case 4:inv=(Math.floor(x/3)+Math.floor(y/2))%2==0;break;case 5:inv=x*y%2+x*y%3==0;break;case 6:inv=(x*y%2+x*y%3)%2==0;break;default:inv=((x+y)%2+x*y%3)%2==0}
  if(!F[y][x]&&inv)M[y][x]=!M[y][x]}};
 const pen=()=>{let p=0;for(let a=0;a<2;a++)for(let i=0;i<N;i++){let run=1;for(let j=1;j<N;j++){const c=a?M[j][i]:M[i][j],d=a?M[j-1][i]:M[i][j-1];if(c==d){run++;if(run==5)p+=3;else if(run>5)p++}else run=1}}
  for(let y=0;y<N-1;y++)for(let x=0;x<N-1;x++){const c=M[y][x];if(c==M[y][x+1]&&c==M[y+1][x]&&c==M[y+1][x+1])p+=3}
  const dk=M.flat().filter(Boolean).length;return p+Math.floor(Math.abs(dk*20-N*N*10)/(N*N))*10};
 let best=0,bp=1e9;for(let m=0;m<8;m++){mask(m);fmt(m);const p=pen();if(p<bp){bp=p;best=m}mask(m)}
 mask(best);fmt(best);return M}
const store={get:k=>{try{return localStorage.getItem(k)}catch(e){return null}},set:(k,v)=>{try{localStorage.setItem(k,v)}catch(e){}}};
function drawQR(text){const svg=$('#qr');svg.replaceChildren();let m;try{m=qr(text)}catch(e){svg.append(sv('text',{x:2,y:10,fill:'#f85149','font-size':3},'Адрес слишком длинный'));return}
 const n=m.length,q=4,t=n+2*q;svg.setAttribute('viewBox','0 0 '+t+' '+t);svg.append(sv('rect',{width:t,height:t,fill:'#fff'}));
 let d='';m.forEach((r,y)=>r.forEach((v,x)=>{if(v)d+='M'+(x+q)+' '+(y+q)+'h1v1h-1z'}));svg.append(sv('path',{d:d,fill:'#000'}))}
function copy(t,b){const done=()=>{if(b){const o=b.textContent;b.textContent='Скопировано';setTimeout(()=>{b.textContent=o},1200)}};
 function fb(){const a=el('textarea');a.value=t;a.style.cssText='position:fixed;opacity:0';document.body.append(a);a.select();try{document.execCommand('copy');done()}catch(e){}a.remove()}
 if(navigator.clipboard&&window.isSecureContext)navigator.clipboard.writeText(t).then(done,fb);else fb()}
function genpw(){const S=['abcdefghijklmnopqrstuvwxyz','ABCDEFGHIJKLMNOPQRSTUVWXYZ','0123456789','!@#$%^&*-_=+?'],all=S.join('');
 const r=n=>{const a=new Uint32Array(1),lim=Math.floor(4294967296/n)*n;do{crypto.getRandomValues(a)}while(a[0]>=lim);return a[0]%n};
 const o=S.map(x=>x[r(x.length)]);while(o.length<18)o.push(all[r(all.length)]);
 for(let i=o.length-1;i>0;i--){const j=r(i+1);[o[i],o[j]]=[o[j],o[i]]}return o.join('')}
function gen(){$('#p').value=genpw();$('#m').textContent=''}
const fmtS=b=>{b*=8;const u=['бит/с','Кбит/с','Мбит/с','Гбит/с'];let i=0;while(b>=1000&&i<3){b/=1000;i++}return b.toFixed(i?(b<10?2:1):0)+' '+u[i]};
function dtm(t){const d=new Date(t*1000),z=n=>String(n).padStart(2,'0');return z(d.getDate())+'.'+z(d.getMonth()+1)+' '+z(d.getHours())+':'+z(d.getMinutes())}
function pk(p,i,ic){return p&&p[i]?ic+' '+fmtS(p[i])+' · '+dtm(p[i+1]):ic+' —'}
function peakCell(p){const w=el('div');w.append(pk(p,0,'↓'),el('br'),pk(p,2,'↑'));return w}
async function rst(){if(!confirm('Сбросить рекорды скорости (общий и по пользователям)?'))return;const r=await api('/api/peaks/reset',{});alert(r.msg);live();load()}
function spd(o){return o.spd?'↓ '+fmtS(o.spd[1])+'  ↑ '+fmtS(o.spd[0]):'—'}
function line(id,pts,series,fy,ymax){const svg=$(id);svg.replaceChildren();const W=900,H=170,L=62,B=22,T=10,n=pts.length,mx=ymax||Math.max(1,...series.flatMap(s=>s.v));
 [0,.5,1].forEach(f=>{const y=H-B-f*(H-B-T);svg.append(sv('line',{x1:L,x2:W,y1:y,y2:y,stroke:'#30363d','stroke-dasharray':'3'}));svg.append(sv('text',{x:L-6,y:y+4,'text-anchor':'end','font-size':11,fill:'#8b949e'},fy(mx*f)))});
 if(n<2)return;
 series.forEach(s=>{const d=s.v.map((v,i)=>(i?'L':'M')+(L+i/(n-1)*(W-L)).toFixed(1)+' '+(H-B-Math.min(v,mx)/mx*(H-B-T)).toFixed(1)).join('');svg.append(sv('path',{d:d,fill:'none',stroke:s.c,'stroke-width':1.6}))});
 const tm=t=>new Date(t*1000).toTimeString().slice(0,5);svg.append(sv('text',{x:L,y:H-6,'font-size':11,fill:'#8b949e'},tm(pts[0][0])));svg.append(sv('text',{x:W,y:H-6,'text-anchor':'end','font-size':11,fill:'#8b949e'},tm(pts[n-1][0])))}
let HP=[];
async function live(){const r=await fetch('/api/live?since='+(HP.length?HP[HP.length-1][0]:0));if(r.status==401)return location.reload();const d=await r.json(),L=d.live;
 HP=HP.concat(d.pts).slice(-720);if(!L.ts)return;
 $('#k4').textContent='↓ '+fmtS(L.vpn_dn)+'  ↑ '+fmtS(L.vpn_up);$('#ks4').textContent=L.ext?'сервер ('+L.ext+'): ↓ '+fmtS(L.ext_rx)+'  ↑ '+fmtS(L.ext_tx):'';
 $('#ks5').textContent='макс. '+pk(L.peak,0,'↓')+'\\nмакс. '+pk(L.peak,2,'↑');
 const sb=$('#svb');sb.textContent=L.svc=='active'?'работает':L.svc;sb.className='b '+(L.svc=='active'?'on':'lk');
 const dd=Math.floor(L.uptime/86400),hh=Math.floor(L.uptime%86400/3600);$('#upt').textContent='Сервер работает: '+(dd?dd+' дн ':'')+hh+' ч';
 line('#ch2',HP,[{v:HP.map(p=>p[3]),c:'#58a6ff'},{v:HP.map(p=>p[4]),c:'#3fb950'}],fmtS)}
async function ocs(a){if(a=='restart'&&!confirm('Перезапустить ocserv? Все клиенты отключатся на несколько секунд.'))return;const r=await api('/api/ocserv',{action:a});alert(r.msg);live();load()}
function lab(tb){const h=[...tb.closest('table').tHead.rows[0].cells].map(c=>c.textContent);tb.querySelectorAll('tr').forEach(tr=>[...tr.cells].forEach((td,i)=>{td.dataset.label=h[i]||''}))}
async function lim(u){const q=prompt('Лимит на месяц, ГБ (пусто или 0 = без лимита):',u.quota||'');if(q===null)return;const d=prompt('Действует до, ГГГГ-ММ-ДД (пусто = бессрочно):',u.exp||'');if(d===null)return;const r=await api('/api/limits',{name:u.name,quota:q,exp:d});alert(r.msg);load()}
function sv(t,a,x){const e=document.createElementNS('http://www.w3.org/2000/svg',t);for(const k in a)e.setAttribute(k,a[k]);if(x)e.textContent=x;return e}
let RG=store.get('ocw_rg')||'month';
async function bars(sel,sum,user){const h=await (await fetch('/api/history?range='+RG+'&user='+encodeURIComponent(user))).json();
 const real=Math.max(...h.map(x=>x.b)),mx=Math.max(1,real),W=900,H=180,L=62,B=22,T=14,n=h.length,bw=(W-L)/n,g=Math.min(2,bw/6),svg=$(sel);svg.replaceChildren();
 $(sum).textContent='Итого: '+fmt(h.reduce((a,x)=>a+x.b,0));
 [0,.5,1].forEach(f=>{const y=H-B-f*(H-B-T);svg.append(sv('line',{x1:L,x2:W,y1:y,y2:y,stroke:'#30363d','stroke-dasharray':'3'}));if(real>0)svg.append(sv('text',{x:L-6,y:y+4,'text-anchor':'end','font-size':11,fill:'#8b949e'},fmt(mx*f)))});
 h.forEach((x,i)=>{const hh=x.b/mx*(H-B-T),r=sv('rect',{x:L+i*bw+g,y:H-B-hh,width:Math.max(1,bw-2*g),height:hh,rx:2,fill:i==n-1?'#58a6ff':'#1f6feb'});r.append(sv('title',{},x.t+': '+fmt(x.b)+' (↑ '+fmt(x.rx)+', ↓ '+fmt(x.tx)+')'));svg.append(r)});
 const MN=['янв','фев','мар','апр','май','июн','июл','авг','сен','окт','ноя','дек'];
 h.forEach((x,i)=>{let t=null;const q=x.t;
  if(RG=='day'){if(i%3==0)t=q}
  else if(RG=='hour'){t=q}
  else if(RG=='week'){t=q.slice(3)+'.'+q.slice(0,2)}
  else if(RG=='month'){if((n-1-i)%3==0)t=q.slice(3)+'.'+q.slice(0,2)}
  else{const m=+q.slice(5,7);t=MN[m-1]+(m==1||i==0?" '"+q.slice(2,4):'')}
  if(t==null)return;const cx=L+i*bw+bw/2;
  svg.append(sv('line',{x1:cx,x2:cx,y1:H-B,y2:H-B+4,stroke:'#8b949e'}));
  svg.append(sv('text',{x:cx,y:H-6,'text-anchor':'middle','font-size':RG=='hour'?9:11,fill:'#8b949e'},t))})}
function chart(){return bars('#ch','#tsum',$('#cu').value)}
function setRG(r){RG=r;store.set('ocw_rg',r);document.querySelectorAll('.seg button').forEach(x=>x.classList.toggle('act',x.dataset.r==r));chart();if(UN)bars('#chu','#tsumu',UN)}
function pl(p){const a=!p?[]:p.includes('|')?p.split('|'):p.split(', ');return {city:a[0]||'',country:a[1]||''}}
function cityOf(u){if(!u.last)return '—';const c=pl(u.last.place),s=el('span');if(u.last.cc)s.append(el('span','cc',u.last.cc));s.append(c.city||(u.last.cc?'':u.last.ip||'—'));return s}
let UN=null,UP=[],UFIRST=true,ULOCK=false;
async function settings(){const r=await fetch('/api/settings');if(r.status==401)return location.reload();const d=await r.json();
 $('#gp').value=d.geo.path;$('#gi').textContent=d.geo.mtime?'Файл базы от '+dtf(d.geo.mtime)+'.':'';const b=$('#gst');b.textContent=d.geo.ok?'подключена':'не подключена';b.className='b '+(d.geo.ok?'on':'lk');$('#tc').value=d.chat;certView(d.certs)}
function chips(a,red){const w=el('div','chips');w.append(...a.map(x=>{const c=el('span','chip',x);if(red)c.style.color='var(--rd)';return c}));return w}
let SC=null;
const TL={brute:'Брутфорс',portscan:'Сканер портов',enum:'Перебор имён',probe:'Зондирование'};
const FM={limited:['on','ограничен'],all:['off','открыт всем'],closed:['on','закрыт файрволом']};
async function loadScans(){$('#ssum').textContent='Считаю…';const r=await fetch('/api/scans?days='+$('#sd').value);if(!r.ok){$('#ssum').textContent='Ошибка загрузки';return}const d=await r.json();SC=d;
 const fp=$('#sfp'),cur=fp.value;fp.replaceChildren(new Option('Все порты',''),...d.seen.map(p=>new Option(p.port+(p.name?' · '+p.name:'')+' ('+p.n+')',p.port)));fp.value=[...fp.options].some(o=>o.value==cur)?cur:'';
 $('#ssum').textContent='Чужих IP: '+d.ips+' · событий: '+d.ev+' · брутфорс: '+(d.types.brute||0)+' · сканирование портов: '+(d.types.portscan||0)+' · перебор имён: '+(d.types.enum||0);
 $('#scity').replaceChildren(...d.places.map(p=>el('span','chip',p[0]+': IP '+p[1][0]+', событий '+p[1][1])));
 const N=[];if(d.src.noaccess)N.push('Нет доступа к журналу systemd: добавьте пользователя панели в группу systemd-journal.');
 if(!d.src.ssh)N.push('В журнале нет попыток входа по SSH (или sshd пишет не в journald).');
 if(!d.src.kernel)N.push('Журнал отброшенных пакетов пуст, поэтому сканирование закрытых портов не видно. Чтобы оно появилось, добавьте в конец цепочки INPUT правило: iptables -A INPUT -m limit --limit 10/min -j LOG --log-prefix FW-DROP:');
 $('#pnote').textContent=N.join(' ');
 $('#prt').replaceChildren(...(d.ports.length?d.ports.map(p=>{const m=p.listen?FM[p.mode]:null,s=el('span','b '+(m?m[0]:'off'),p.listen?(m?m[1]:(p.proto=='udp'?'UDP: не проверяется':'неизвестно')):'не слушает');if(p.listen&&p.mode=='all')s.style.color='var(--yl)';
  const tr=row([p.port+'/'+p.proto,p.name||'—',s,p.n,p.ips,p.ok?p.ok+' ('+p.okips+' IP)':'—']);tr.style.cursor='pointer';tr.title='Показать, кто стучится на этот порт';tr.onclick=()=>{$('#sfp').value=p.port;scView()};return tr}):[empty(6,'Слушающих наружу портов не найдено')]));
 scView()}
function scView(){if(!SC)return;const pf=$('#sfp').value,tf=$('#sft').value;
 const R=SC.rows.filter(x=>(!pf||x.ports.some(p=>p[0]==pf))&&(!tf||x.types.includes(tf)));
 $('#snote').textContent=(pf||tf)?'Показано '+R.length+' из '+SC.rows.length+' IP':'';
 $('#sct').replaceChildren(...(R.length?R.map(x=>row([el('span','chip',x.ip),place(x.place,x.cc,null),x.types.map(t=>TL[t]).join(', '),x.ports.slice(0,6).map(p=>p[0]+(p[1]>1?'×'+p[1]:'')).join(', ')+(x.ports.length>6?'…':''),x.ev,x.auth+x.fails,dtf(x.last),x.users.join(', ')||'—'])):[empty(8,'Событий не найдено')]));lab($('#sct'))}
function certView(c){const w=$('#cl');w.replaceChildren();
 const one=(role,x)=>{const d=el('div');d.style.margin='6px 0';d.append(el('b',null,role+': '));
  if(x.error){d.append(el('span','mu',x.path+' — '+x.error));return d}
  const st=x.days==null?['lk','срок неизвестен']:x.days<0?['off','истёк']:x.days<14?['lk','скоро истекает']:['on','действует'];
  d.append(el('span','b '+st[0],st[1]),' ',x.kind+(x.domains.length?' · '+x.domains.join(', '):(x.cn?' · '+x.cn:''))+' · до '+x.end+(x.days!=null?' ('+x.days+' дн.)':''),el('div','mu',x.path));return d};
 if(c.ocserv==null)w.append(el('div','mu','ocserv: не удалось прочитать сертификат (обновите установку: нужна команда cert-info у помощника)'));
 else if(!c.ocserv.length)w.append(el('div','mu','ocserv: в ocserv.conf нет строки server-cert или файл конфига недоступен'));
 else c.ocserv.forEach(x=>w.append(one('VPN (ocserv)',x)));
 if(c.panel)w.append(one('Панель',c.panel));else w.append(el('div','mu','Панель: работает за Helper на 127.0.0.1, HTTPS и сертификат для неё отдаёт Helper'))}
function accessView(a,ip){const m={limited:['on','ограничен'],all:['off','доступен всем'],closed:['off','закрыт файрволом']}[a.mode]||['off','неизвестно'],b=$('#accb');
 b.className='b '+m[0];b.textContent=m[1];b.style.color=a.mode=='all'?'var(--yl)':'';b.style.borderColor=a.mode=='all'?'var(--yl)':'';
 const L=[];
 if(a.mode=='limited')L.push('Разрешены только:',chips(a.ips));
 if(a.mode=='all')L.push('В файрволе нет правил, ограничивающих доступ к порту '+a.port+'.');
 if(a.mode=='closed')L.push('Для порта '+a.port+' нет разрешающего правила: входящие соединения блокируются.');
 if(a.mode=='unknown')L.push('Не удалось прочитать правила файрвола.');
 if(a.blocked&&a.blocked.length)L.push('Запрещены:',chips(a.blocked,true));
 L.push('Ваш IP: '+ip);
 L.push('Источник: '+({ufw:'ufw',iptables:'iptables'}[a.src]||'ufw и iptables не найдены')+'. Только просмотр, правила меняются на сервере.');
 $('#acc').replaceChildren(...L.map((x,i)=>{const d=el('div',i?'mu':'');d.append(x);if(i)d.style.marginTop='4px';return d}))}
const AL={login:'Вход в панель',login_fail:'Неудачный вход',user_save:'Пользователь создан или пароль изменён',user_delete:'Пользователь удалён',user_rename:'Переименование',user_block:'Доступ остановлен',user_unblock:'Доступ возобновлён',limits:'Лимиты изменены',disconnect:'Отключение',ocserv_restart:'Перезапуск ocserv',ocserv_reload:'Конфиг ocserv перечитан',peaks_reset:'Сброс рекордов скорости',restore:'Восстановление из копии',setting_password:'Смена пароля панели',setting_logout:'Завершены все сеансы панели',setting_geoip:'Путь к базе GeoIP',setting_vpn:'Адрес VPN для QR',setting_telegram:'Настройки Telegram',setting_cert:'Выпуск сертификата'};
async function restoreB(){const f=$('#rf').files[0];if(!f){$('#rm').textContent='Выберите файл копии';return}
 if(!$('#rdb').checked&&!$('#rus').checked){$('#rm').textContent='Отметьте, что восстановить';return}
 if(!confirm('Восстановить из файла '+f.name+'? Текущие данные будут заменены (их копия сохранится на сервере). Панель перезапустится.'))return;
 $('#rm').textContent='Загружаю…';const r=await fetch('/api/restore?db='+($('#rdb').checked?1:0)+'&users='+($('#rus').checked?1:0),{method:'POST',body:f});
 if(r.status==401)return location.reload();const d=await r.json();$('#rm').textContent=d.msg}
async function saveGeo(){const r=await api('/api/settings/geoip',{path:$('#gp').value});if(r.ok)await settings();$('#gm').textContent=r.msg}
function go(h,t){if((location.hash||'')!==h)location.hash=h;setTimeout(()=>{const e=[...document.querySelectorAll('h2')].find(x=>!x.closest('[hidden]')&&x.textContent.trim().startsWith(t));const p=e&&e.closest('.panel');if(p)p.scrollIntoView({behavior:'smooth',block:'start'});else window.scrollTo({top:0,behavior:'smooth'})},80)}
function route(){const st=location.hash=='#settings',sc=location.hash=='#security';$('#vs').hidden=!st;$('#vsec').hidden=!sc;if(st||sc){UN=null;$('#vm').hidden=true;$('#vu').hidden=true;if(st){$('#gm').textContent='';settings()}else loadScans();return}
 const n=decodeURIComponent(location.hash.slice(3)),u=location.hash.startsWith('#u/')&&/^[A-Za-z0-9_.-]{1,32}$/.test(n)?n:null;
 $('#vm').hidden=!!u;$('#vu').hidden=!u;if(u!==UN){UN=u;UP=[];UIPS=[];UFIRST=true}
 if(u){window.scrollTo(0,0);uload();loadIps()}else load()}
let UONL=new Set();
function dtf(t){const d=new Date(t*1000),z=n=>String(n).padStart(2,'0');return z(d.getDate())+'.'+z(d.getMonth()+1)+'.'+d.getFullYear()+' '+z(d.getHours())+':'+z(d.getMinutes())}
let UIPS=[];
function renderIps(){const a=UIPS;$('#ipn').textContent=a.length?'всего '+a.length:'';
 $('#uips').replaceChildren(...(a.length?a.map(x=>{const c=pl(x.place),w=el('span');w.append(place([c.city,c.country].filter(Boolean).join(', '),x.cc,null));return row([x.ip+(UONL.has(x.ip)?'  ● сейчас':''),w,dtf(x.last),dtf(x.first),x.n])}):[empty(5,'Данных пока нет: история копится с момента обновления панели')]));lab($('#uips'))}
async function loadIps(){if(!UN)return;const name=UN,r=await fetch('/api/ips?name='+encodeURIComponent(name));if(!r.ok||UN!==name)return;UIPS=await r.json();renderIps()}
async function kickU(u){if(!confirm('Отключить все сеансы пользователя '+u.name+'?'))return;const r=await api('/api/disconnect',{name:u.name});alert(r.msg);load()}
async function delRow(u){if(!confirm('Удалить пользователя '+u.name+'? Он потеряет доступ.'))return;const r=await api('/api/user/delete',{name:u.name});if(!r.ok)alert(r.msg);load()}
function kvrow(k,v){const a=el('span','mu',k),b=el('span');if(v instanceof Node)b.append(v);else b.textContent=v;return [a,b]}
async function uload(){if(!UN)return;const name=UN,r=await fetch('/api/user?name='+encodeURIComponent(name)+'&since='+(UP.length?UP[UP.length-1][0]:0));
 if(r.status==401)return location.reload();if(r.status==404){location.hash='';return}
 const d=await r.json();if(UN!==name)return;UP=UP.concat(d.pts).slice(-720);const u=d.user;ULOCK=u.locked;
 $('#un').textContent=u.name;$('#ub').replaceChildren(badge(u));
 $('#u1').textContent=fmt(u.trx+u.ttx);$('#u3').textContent=fmt(u.rx+u.tx);$('#u4').replaceChildren(peakCell(u.peak));
 $('#u2').textContent=fmt(u.month);$('#us2').textContent=u.quota?'из '+u.quota+' ГБ':'без лимита';
 const b=$('#ub2').parentNode,pc=u.quota?Math.min(100,u.month/(u.quota*1073741824)*100):0;$('#ub2').style.width=pc+'%';b.className='bar'+(pc>=100?' w2':pc>=80?' w1':'');b.hidden=!u.quota;
 let last='—';if(u.last){const c=pl(u.last.place),w=el('span');w.append(place([c.city,c.country].filter(Boolean).join(', '),u.last.cc,u.last.ip),el('span','mu',' · '+ago(u.last.ts)));last=w}
 $('#ui').replaceChildren(...[kvrow('Статус',badge(u)),kvrow('Последний вход',last),kvrow('Действует до',u.exp||'бессрочно'),kvrow('Лимит на месяц',u.quota?u.quota+' ГБ':'нет'),kvrow('Заметка',u.note||'—')].flat());
 UONL=new Set(d.sessions.map(o=>o.ip));renderIps();$('#usess').replaceChildren(...(d.sessions.length?d.sessions.map(o=>{const g=o.geo||{};return row([place([g.city,g.country].filter(Boolean).join(', '),g.cc,o.ip),o.vpn||'',spd(o),o.agent||'—',o.since||'',btn('Отключить',async()=>{if(confirm('Отключить сеанс?')){await api('/api/disconnect',{id:o.id});uload()}},'dn')])}):[empty(6,'Сейчас не подключён')]));
 lab($('#usess'));
 line('#chs',UP,[{v:UP.map(p=>p[1]),c:'#58a6ff'},{v:UP.map(p=>p[2]),c:'#3fb950'}],fmtS);
 $('#ubk').textContent=u.locked?'Возобновить доступ':'Остановить доступ';$('#ubk').className=u.locked?'pr':'dn';$('#ukick').disabled=!u.online;
 if(UFIRST){UFIRST=false;$('#uq').value=u.quota||'';$('#ue').value=u.exp||'';$('#unote').value=u.note||'';$('#urn').value='';$('#upw').value='';$('#umsg').textContent='';bars('#chu','#tsumu',name)}}
const umsg=t=>{$('#umsg').textContent=t};
function genU(){$('#upw').value=genpw();umsg('')}
async function setPw(){const pw=$('#upw').value;if(!pw){umsg('Введите пароль или нажмите «Сгенерировать»');return}const r=await api('/api/user',{name:UN,password:pw});umsg(r.ok?'Пароль изменён. Скопируйте его для пользователя.':r.msg)}
async function renameU(){const nn=$('#urn').value.trim();if(!nn){umsg('Введите новое имя');return}if(!confirm('Переименовать '+UN+' в '+nn+'? Активные сеансы будут отключены.'))return;const r=await api('/api/user/rename',{name:UN,new:nn});if(r.ok)location.hash='#u/'+nn;else umsg(r.msg)}
async function saveLim(){const r=await api('/api/limits',{name:UN,quota:$('#uq').value,exp:$('#ue').value});umsg(r.msg);uload()}
async function toggleBlock(){if(!ULOCK&&!confirm('Остановить доступ? Все сеансы пользователя будут отключены.'))return;const r=await api('/api/user/block',{name:UN,block:!ULOCK});umsg(r.msg);uload()}
async function kick(){if(!confirm('Отключить все сеансы пользователя?'))return;const r=await api('/api/disconnect',{name:UN});umsg(r.msg);uload()}
async function saveNote(){const r=await api('/api/note',{name:UN,text:$('#unote').value});umsg(r.msg);uload()}
async function delUser(){if(!confirm('Удалить пользователя '+UN+'? Он потеряет доступ.'))return;const r=await api('/api/user/delete',{name:UN});if(r.ok)location.hash='';else umsg(r.msg)}
(()=>{const pp=$('#pp');if(!pp)return;const v=store.get('ocw_per');if(v&&pp.querySelector('option[value="'+v+'"]'))pp.value=v;else pp.value='d';const sp=()=>{$('#pth').textContent='Трафик: '+pp.selectedOptions[0].text};sp();pp.onchange=()=>{store.set('ocw_per',pp.value);sp();load()}})();
async function load(){
 const r=await fetch('/api/state');if(r.status==401)return location.reload();const s=await r.json();
 $('#c1').textContent=s.online.length;$('#c2').textContent=s.users.length;
 $('#c3').textContent=fmt(s.users.reduce((a,u)=>a+u.trx+u.ttx,0));$('#c4').textContent=fmt(s.users.reduce((a,u)=>a+u.month,0));
 $('#on').replaceChildren(...(s.online.length?s.online.map(o=>{const g=o.geo||{};return row([o.user,place([g.city,g.country].filter(Boolean).join(', '),g.cc,o.ip),o.vpn||'',spd(o),fmt(o.rx),fmt(o.tx),o.since||'',
  btn('Отключить',async()=>{if(confirm('Отключить '+o.user+'?')){await api('/api/disconnect',{id:o.id});load()}},'dn')])}):[empty(8,'Нет активных подключений')]));
 $('#us').replaceChildren(...(s.users.length?s.users.map(u=>{const nm=el('a','ulink',u.name);nm.href='#u/'+u.name;
  const kb=btn('Отключить',e=>{e.stopPropagation();kickU(u)},'dn');kb.disabled=!u.online;
  const tr=row([nm,badge(u),cityOf(u),fmt(u.rx+u.tx),fmt((u.per||{})[$('#pp').value]||0),u.exp||'бессрочно',acts(kb,btn('Лимиты',e=>{e.stopPropagation();lim(u)}),btn('Удалить',e=>{e.stopPropagation();delRow(u)},'dn'))]);
  tr.className='clk';tr.title='Открыть страницу пользователя';tr.onclick=()=>{location.hash='#u/'+u.name};return tr}):[empty(7,'Пользователей нет')]));
 const sel=$('#cu'),k=s.users.map(u=>u.name).join();if(sel.dataset.k!==k){const c=sel.value;sel.replaceChildren(new Option('Все пользователи',''),...s.users.map(u=>new Option(u.name,u.name)));sel.value=c;sel.dataset.k=k;const q=$('#qu'),qc=q.value;q.replaceChildren(...s.users.map(u=>new Option(u.name,u.name)));if(qc)q.value=qc}
 lab($('#on'));lab($('#us'))
 if(!$('#sv').value){$('#sv').value=store.get('ocw_srv')||('https://'+(s.vpn_host||location.hostname)+(s.vpn_port&&s.vpn_port!=443?':'+s.vpn_port:''));drawQR($('#sv').value)}
}
async function add(){const r=await api('/api/user',{name:$('#n').value,password:$('#p').value});$('#m').textContent=r.msg;if(r.ok){$('#n').value='';$('#p').value='';load()}}
async function logs(u){$('#lg').textContent=await (await fetch('/api/logs'+(u?'?u='+u:''))).text()}
async function save(w,d){const r=await api('/api/settings/'+w,d);alert(r.msg);if(r.ok){settings()}}
$('#sv').oninput=e=>{store.set('ocw_srv',e.target.value);drawQR(e.target.value)};live();setInterval(live,5000);document.querySelectorAll('.seg button').forEach(b=>{b.classList.toggle('act',b.dataset.r==RG);b.onclick=()=>setRG(b.dataset.r)});$('#cu').onchange=chart;load().then(chart);setInterval(()=>{if(UN)loadIps()},30000);window.onhashchange=route;if(location.hash)route();setInterval(uload,5000);setInterval(()=>{if(UN)bars('#chu','#tsumu',UN)},30000);setInterval(load,5000);setInterval(chart,30000);
</script>"""
APP = APP.replace("@@LOGOUT@@", '<form method=post action=/logout style=margin:0><button>Выйти</button></form>' if AUTH else "")  # выход есть только у самостоятельной панели


class H(BaseHTTPRequestHandler):
    timeout = 15

    def log_message(self, *a):
        pass

    def send(self, code, body, ctype="application/json", headers=()):
        b = body.encode() if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", ctype + "; charset=utf-8")
        self.send_header("Content-Length", str(len(b)))
        self.send_header("Cache-Control", "no-store")
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(b)

    def cip(self):
        ip = self.client_address[0]
        return (self.headers.get("X-Real-IP") or ip).strip()[:45] if ip in ("127.0.0.1", "::1") else ip

    def authed(self):
        if not AUTH:
            return True  # за Helper входа нет: панель слушает только 127.0.0.1
        for c in self.headers.get("Cookie", "").split(";"):
            k, _, v = c.strip().partition("=")
            if k == "ocw" and sess_ok(v):
                return True
        return False

    def body(self):
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            n = 0
        return self.rfile.read(max(0, min(n, 65536)))

    def do_GET(self):
        path, _, qs = self.path.partition("?")
        if path == "/":
            return self.send(200, APP if self.authed() else LOGIN, "text/html")
        if self.authed():
            if path == "/api/state":
                return self.send(200, json.dumps(state()))
            if path == "/api/live":
                try:
                    since = int((parse_qs(qs).get("since") or ["0"])[0])
                except ValueError:
                    since = 0
                return self.send(200, json.dumps(dict(live=LIVE, pts=[p for p in list(HIST) if p[0] > since])))
            if path == "/api/user":
                q = parse_qs(qs)
                name = (q.get("name") or [""])[0]
                try:
                    since = int((q.get("since") or ["0"])[0])
                except ValueError:
                    since = 0
                st = state()
                u = next((x for x in st["users"] if x["name"] == name), None)
                if not u:
                    return self.send(404, "{}")
                return self.send(200, json.dumps(dict(
                    user=u, sessions=[s for s in st["online"] if s["user"] == name],
                    pts=[p for p in list(UHIST.get(name, ())) if p[0] > since])))
            if path == "/api/ips":
                nm = (parse_qs(qs).get("name") or [""])[0]
                if not NAME_RE.match(nm):
                    return self.send(200, "[]")
                with LOCK:
                    rows = db.execute("SELECT ip, place, cc, first, last, n FROM ips WHERE user=? "
                                      "ORDER BY last DESC LIMIT 300", (nm,)).fetchall()
                out = []
                for ip, place, cc, f, l, n in rows:
                    if not place:  # старая запись без города: пробуем определить сейчас
                        g = geo(ip) or {}
                        place = ("%s|%s" % (g.get("city") or "", g.get("country") or "")) if g else ""
                        cc = cc or g.get("cc", "")
                    out.append(dict(ip=ip, place=place, cc=cc, first=f, last=l, n=n))
                return self.send(200, json.dumps(out))
            if path == "/api/history":
                q = parse_qs(qs)
                u, rg = (q.get("user") or [""])[0], (q.get("range") or ["month"])[0]
                return self.send(200, json.dumps(history(u if NAME_RE.match(u) else "",
                                                         rg if rg in ("hour", "day", "week", "month", "year") else "month")))
            if path == "/api/settings":
                return self.send(200, json.dumps(dict(geo=geo_info(), fw=firewall(), host=E("OCW_VPN_HOST", ""), port=vpn_port(),
                    access=panel_access(), ip=self.cip(), chat=E("OCW_TG_CHAT", ""), certs=certs())))
            if path == "/api/audit":
                with LOCK:
                    rows = db.execute("SELECT ts, ip, action, target, detail FROM audit ORDER BY id DESC LIMIT 300").fetchall()
                return self.send(200, json.dumps([dict(ts=r[0], ip=r[1], action=r[2], target=r[3], detail=r[4]) for r in rows]))
            if path == "/api/scans":
                d = (parse_qs(qs).get("days") or ["7"])[0]
                return self.send(200, json.dumps(scans(int(d) if d in ("1", "7", "30") else 7)))
            if path == "/api/backup":
                return self.send(200, backup(), "application/gzip",
                                 [("Content-Disposition", "attachment; filename=web-oc-panel-backup.tar.gz")])
            if path == "/api/logs":
                return self.send(200, quiet(run(["journalctl", "-u", "ocserv-web" if qs == "u=panel" else "ocserv", "-n", "800", "--no-pager", "-o", "cat"])[1]),
                                 "text/plain")
        self.send(401 if path.startswith("/api") else 404, "{}")

    def do_POST(self):
        if self.path == "/login":
            ip, now = self.client_address[0], time.time()
            n, t0 = FAILS.get(ip, (0, now))
            if now - t0 > 600:
                n, t0 = 0, now
            if n >= 5:
                return self.send(429, "Слишком много попыток, подождите 10 минут", "text/plain")
            p = (parse_qs(self.body().decode("utf-8", "replace")).get("p") or [""])[0]
            if AUTH and pw_check(p):
                FAILS.pop(ip, None)
                audit(ip, "login")
                return self.send(303, "", "text/plain", [("Location", "/"), (
                    "Set-Cookie", "ocw=%s; Path=/; Max-Age=%d; HttpOnly; Secure; SameSite=Strict" % (sess_make(), SESS_TTL))])
            if AUTH:
                if len(FAILS) > 1000:
                    FAILS.clear()
                FAILS[ip] = (n + 1, t0)
                audit(ip, "login_fail")
            return self.send(303, "", "text/plain", [("Location", "/")])
        if self.path == "/logout":
            return self.send(303, "", "text/plain", [
                ("Set-Cookie", "ocw=; Path=/; Max-Age=0"), ("Location", "/")])
        if not self.authed():
            return self.send(401, "{}")
        if self.path.partition("?")[0] == "/api/restore":
            q = parse_qs(self.path.partition("?")[2])
            try:
                n = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                n = 0
            if not 0 < n <= 100 * 1024 * 1024:
                return self.send(200, json.dumps(dict(ok=False, msg="Файл не выбран или больше 100 МБ")))
            try:
                ok, msg = restore(self.rfile.read(n), q.get("db") == ["1"], q.get("users") == ["1"])
            except Exception as e:
                ok, msg = False, "Ошибка: %s" % e
            if ok:
                audit(self.cip(), "restore", "", "статистика=%s пользователи=%s" % (q.get("db") == ["1"], q.get("users") == ["1"]))
            return self.send(200, json.dumps(dict(ok=ok, msg=msg)))
        try:
            d = json.loads(self.body() or b"{}")
        except ValueError:
            return self.send(400, "{}")
        ok, msg = False, "Неизвестная команда"
        try:
            if self.path == "/api/disconnect":
                nm = str(d.get("name") or "")
                if nm:
                    if NAME_RE.match(nm) is None:
                        msg = "Некорректное имя"
                    else:
                        ok = run(["occtl", "disconnect", "user", nm])[0] == 0
                        msg = "Сессии отключены" if ok else "Не удалось отключить: occtl вернул ошибку"
                else:
                    ok = run(["occtl", "disconnect", "id", str(int(d.get("id")))])[0] == 0
                    msg = "Отключён" if ok else "Не удалось отключить: occtl вернул ошибку"
            elif self.path == "/api/user":
                name, pw = str(d.get("name", "")), str(d.get("password", ""))
                if not NAME_RE.match(name):
                    msg = "Имя: латиница, цифры, _ . - (до 32 символов)"
                elif len(pw) < 8 or "\n" in pw:
                    msg = "Пароль: минимум 8 символов"
                else:
                    ok, msg = set_user(name, pw)
            elif self.path == "/api/user/delete":
                name = str(d.get("name", ""))
                ok, msg = del_user(name) if NAME_RE.match(name) else (False, "Некорректное имя")
            elif self.path == "/api/ocserv":
                act = d.get("action")
                if act == "restart":
                    rc, _, err = run(["systemctl", "restart", "ocserv"])
                    ok, msg = rc == 0, "ocserv перезапущен" if rc == 0 else "Ошибка: " + err.strip()[:200]
                elif act == "reload":
                    rc, _, err = run(["occtl", "reload"])
                    ok, msg = rc == 0, "Конфиг перечитан" if rc == 0 else "Ошибка: " + err.strip()[:200]
            elif self.path == "/api/peaks/reset":
                with LOCK:
                    PEAKS.clear()
                    LIVE["peak"] = None
                    db.execute("DELETE FROM peaks")
                    db.commit()
                ok, msg = True, "Рекорды скорости сброшены"
            elif self.path == "/api/user/rename":
                ok, msg = rename_user(str(d.get("name", "")), str(d.get("new", "")).strip()) if NAME_RE.match(str(d.get("name", ""))) else (False, "Некорректное имя")
            elif self.path == "/api/user/block":
                ok, msg = block_user(str(d.get("name", "")), bool(d.get("block"))) if NAME_RE.match(str(d.get("name", ""))) else (False, "Некорректное имя")
            elif self.path.startswith("/api/settings/"):
                ok, msg = apply_setting(self.path.rsplit("/", 1)[1], d, self.cip())
            elif self.path == "/api/note":
                ok, msg = set_note(str(d.get("name", "")), str(d.get("text", ""))) if NAME_RE.match(str(d.get("name", ""))) else (False, "Некорректное имя")
            elif self.path == "/api/limits":
                name = str(d.get("name", ""))
                ok, msg = (set_limits(name, d.get("quota"), str(d.get("exp") or "")) if NAME_RE.match(name)
                           else (False, "Некорректное имя"))
        except Exception as e:
            ok, msg = False, "Ошибка: %s" % e
        try:
            act = audit_action(self.path, d) if ok else None
            if act:
                audit(self.cip(), *act)
        except Exception:
            pass
        self.send(200, json.dumps(dict(ok=ok, msg=msg)))


if __name__ == "__main__":
    load_peaks()
    threading.Thread(target=sampler, daemon=True).start()
    print("listening on %s:%d" % (BIND, PORT), flush=True)
    class Srv(ThreadingHTTPServer):
        def handle_error(self, request, client_address):   # без traceback на обычный HTTP к TLS-порту и обрывы соединения
            if isinstance(sys.exc_info()[1], (ssl.SSLError, ConnectionError, TimeoutError)):
                return
            super().handle_error(request, client_address)

    srv = Srv((BIND, PORT), H)
    if E("OCW_TLS_CERT"):
        import ssl
        ctx = CTX = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(E("OCW_TLS_CERT"), E("OCW_TLS_KEY"))
        srv.socket = ctx.wrap_socket(srv.socket, server_side=True, do_handshake_on_connect=False)
    srv.serve_forever()
PYEOF
chown root:root /opt/ocserv-web/app.py
chmod 644 /opt/ocserv-web/app.py

# Помощник: единственное, что панель может делать от root
PF=$(sed -n 's/^auth *= *"plain\[.*passwd=\([^],"]*\).*/\1/p' "$CONF" | head -n1)
PF="${PF:-/etc/ocserv/ocpasswd}"
OCCTL=$(command -v occtl)
[[ "$PF" =~ ^/[A-Za-z0-9_./-]+$ ]] || die "Странный путь к ocpasswd в $CONF: $PF"
[[ "$OCCTL" =~ ^/[A-Za-z0-9_./-]+$ ]] || die "Странный путь к occtl: $OCCTL"
cat > "$HELPER" <<'HELPEREOF'
#!/usr/bin/python3
# ocserv-web-helper: привилегированные операции веб-панели.
# Запускается через sudo от пользователя панели. Файл принадлежит root, пути заданы здесь,
# а не берутся из окружения. Любой аргумент проверяется по белому списку.
import fcntl, os, re, shutil, subprocess, sys
from datetime import datetime, timezone

PASSWD = "@@PASSWD@@"        # файл ocpasswd (подставляет установщик)
OCCTL = "@@OCCTL@@"          # путь к occtl
PANEL_USER = "@@USER@@"      # пользователь, от которого работает панель
CFG_DIR = "/etc/ocserv-web"
LOCKF = "/run/ocserv-web-helper.lock"
HOOK = "/etc/letsencrypt/renewal-hooks/deploy/ocserv-web-copy.sh"
NAME_RE = re.compile(r"\A(?!-)[A-Za-z0-9_.-]{1,32}\Z")
LINE_RE = re.compile(r"\A(?!-)[A-Za-z0-9_.-]{1,32}:[A-Za-z0-9_.,*-]{0,64}:[^:\s]{1,300}\Z")
HASH_RE = re.compile(r"\A\$6\$[./A-Za-z0-9]{1,16}\$[./A-Za-z0-9]{40,100}\Z")
DOM_RE = re.compile(r"\A[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}\Z")
MAIL_RE = re.compile(r"\A[^@\s-][^@\s]*@[^@\s]+\Z")
ENV = {"PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL": "C"}


def die(msg, code=2):
    sys.stderr.write(msg + "\n")
    sys.exit(code)


def sh(args, inp=None, timeout=60):
    r = subprocess.run(args, input=inp, capture_output=True, text=True, timeout=timeout, env=ENV)
    sys.stdout.write(r.stdout)
    sys.stderr.write(r.stderr)
    return r.returncode


def read_lines():
    try:
        with open(PASSWD) as f:
            return f.read().splitlines()
    except FileNotFoundError:
        return []


def write_lines(lines):
    st = os.stat(PASSWD) if os.path.exists(PASSWD) else None
    tmp = PASSWD + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write("".join(l + "\n" for l in lines))
    if st:
        os.chmod(tmp, st.st_mode & 0o777)
        os.chown(tmp, st.st_uid, st.st_gid)
    os.replace(tmp, PASSWD)


def parse(lines):
    rows = []
    for l in lines:
        p = l.split(":", 2)
        rows.append(p if len(p) == 3 else None)
    return rows


def name_arg(v):
    if not NAME_RE.match(v):
        die("недопустимое имя")
    return v


def hash_pw(pw):
    r = subprocess.run(["openssl", "passwd", "-6", "-stdin"], input=pw + "\n", capture_output=True, text=True, env=ENV, timeout=15)
    h = r.stdout.strip()
    if r.returncode or not HASH_RE.match(h):
        die("не удалось получить хэш")
    return h


def passwd_cmd(cmd, args):
    fd = os.open(LOCKF, os.O_WRONLY | os.O_CREAT, 0o600)
    fcntl.flock(fd, fcntl.LOCK_EX)
    lines = read_lines()
    rows = parse(lines)
    if cmd == "passwd-list" and not args:
        for r in rows:
            if r:
                print("%s:%s:%d" % (r[0], r[1], 1 if r[2].startswith("!") else 0))
    elif cmd == "passwd-dump" and not args:
        sys.stdout.write("".join(l + "\n" for l in lines))
    elif cmd == "passwd-set" and len(args) == 1:
        name = name_arg(args[0])
        pw = sys.stdin.readline().rstrip("\n")
        if not pw or len(pw) > 128:
            die("пустой или слишком длинный пароль")
        h = hash_pw(pw)
        for i, r in enumerate(rows):
            if r and r[0] == name:
                lines[i] = "%s:%s:%s" % (name, r[1], ("!" if r[2].startswith("!") else "") + h)
                break
        else:
            lines.append("%s:*:%s" % (name, h))
        write_lines(lines)
    elif cmd == "passwd-del" and len(args) == 1:
        name = name_arg(args[0])
        write_lines([l for l, r in zip(lines, rows) if not (r and r[0] == name)])
    elif cmd == "passwd-lock" and len(args) == 2 and args[1] in ("0", "1"):
        name = name_arg(args[0])
        for i, r in enumerate(rows):
            if r and r[0] == name:
                h = r[2].lstrip("!")
                lines[i] = "%s:%s:%s" % (name, r[1], ("!" if args[1] == "1" else "") + h)
                write_lines(lines)
                return 0
        die("пользователь не найден", 1)
    elif cmd == "passwd-rename" and len(args) == 2:
        old, new = name_arg(args[0]), name_arg(args[1])
        if any(r and r[0] == new for r in rows):
            die("имя уже занято", 1)
        for i, r in enumerate(rows):
            if r and r[0] == old:
                lines[i] = "%s:%s:%s" % (new, r[1], r[2])
                write_lines(lines)
                return 0
        die("пользователь не найден", 1)
    elif cmd == "passwd-restore" and not args:
        new = [l for l in sys.stdin.read().splitlines() if l.strip()]
        names = [l.split(":")[0] for l in new]
        if len(new) > 5000 or len(set(names)) != len(names) or not all(LINE_RE.match(l) for l in new):
            die("список пользователей повреждён", 1)
        write_lines(new)
    else:
        die("неизвестная команда")
    return 0


def cert_sync(dom):
    """Копирует сертификат Let's Encrypt в папку панели и ставит хук для обновлений."""
    src = "/etc/letsencrypt/live/%s" % dom
    dst = "%s/le/%s" % (CFG_DIR, dom)
    if not os.path.isfile(src + "/fullchain.pem"):
        die("сертификат %s не найден" % dom, 1)
    os.makedirs(dst, mode=0o700, exist_ok=True)
    for n in ("fullchain.pem", "privkey.pem"):
        shutil.copyfile("%s/%s" % (src, n), "%s/%s" % (dst, n))
    shutil.chown(dst, PANEL_USER, PANEL_USER)
    shutil.chown(CFG_DIR + "/le", PANEL_USER, PANEL_USER)
    for n in ("fullchain.pem", "privkey.pem"):
        shutil.chown("%s/%s" % (dst, n), PANEL_USER, PANEL_USER)
        os.chmod("%s/%s" % (dst, n), 0o600)
    os.makedirs(os.path.dirname(HOOK), exist_ok=True)
    with open(HOOK, "w") as f:
        f.write('#!/bin/sh\n# ocserv-web: копирует обновлённый сертификат для панели\n'
                'for d in $RENEWED_DOMAINS; do\n  dst="%s/le/$d"\n  [ -d "$dst" ] || continue\n'
                '  cp "$RENEWED_LINEAGE/fullchain.pem" "$RENEWED_LINEAGE/privkey.pem" "$dst/"\n'
                '  chown %s:%s "$dst"/*.pem; chmod 600 "$dst"/*.pem\ndone\n' % (CFG_DIR, PANEL_USER, PANEL_USER))
    os.chmod(HOOK, 0o755)
    print("%s/fullchain.pem %s/privkey.pem" % (dst, dst))


def _ossl(extra, path):
    r = subprocess.run(["openssl", "x509", "-noout", "-subject", "-issuer", "-enddate", *extra, "-in", path],
                       capture_output=True, text=True, timeout=20, env=ENV)
    return r.returncode, r.stdout

def cert_describe(path):
    """Читает сертификат: тип, домены, срок. runner(args) -> (код, stdout)."""
    info = dict(path=path, kind="", cn="", domains=[], issuer="", end="", days=None, error="")
    rc, out = _ossl(["-ext", "subjectAltName"], path)
    if rc:
        rc, out = _ossl([], path)
    if rc or "notAfter" not in out:
        info["error"] = "не удалось прочитать файл (нет доступа или это не сертификат)"
        return info
    f = {}
    for line in out.splitlines():
        k, _, v = line.partition("=")
        f[k.strip()] = v.strip()
    sub, iss = f.get("subject", ""), f.get("issuer", "")
    cn = lambda s: (re.search(r"CN\s*=\s*([^,/]+)", s) or re.search(r"O\s*=\s*([^,/]+)", s) or [None, ""])[1].strip()
    info["cn"], info["issuer"] = cn(sub), cn(iss)
    info["domains"] = re.findall(r"DNS:([^\s,]+)", out)[:8]
    if iss and iss == sub:
        info["kind"] = "самоподписанный"
    elif "let's encrypt" in iss.lower():
        info["kind"] = "Let's Encrypt"
    else:
        info["kind"] = "от " + (info["issuer"] or "стороннего издателя")
    try:
        mon = "Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec".split()
        m, d, hms, y = f["notAfter"].split()[:4]
        dt = datetime(int(y), mon.index(m) + 1, int(d), tzinfo=timezone.utc)
        info["end"] = dt.strftime("%Y-%m-%d")
        info["days"] = (dt - datetime.now(timezone.utc)).days
    except (KeyError, ValueError):
        info["end"] = f.get("notAfter", "")
    return info


def cert_info():
    """Только чтение: сертификаты, указанные в ocserv.conf (server-cert)."""
    import json
    paths = []
    try:
        with open("/etc/ocserv/ocserv.conf") as fh:
            for l in fh:
                m = re.match(r"\s*server-cert\s*=\s*(\S+)", l)
                if m and m.group(1) not in paths:
                    paths.append(m.group(1))
    except OSError:
        pass
    sys.stdout.write(json.dumps([cert_describe(x) for x in paths[:4]]))
    return 0


def main():
    if len(sys.argv) < 2:
        die("нужна команда")
    cmd, args = sys.argv[1], sys.argv[2:]
    if cmd == "users-json" and not args:
        return sh([OCCTL, "-n", "-j", "show", "users"])
    if cmd == "disconnect-id" and len(args) == 1 and re.fullmatch(r"\d{1,9}", args[0]):
        return sh([OCCTL, "disconnect", "id", args[0]])
    if cmd == "disconnect-user" and len(args) == 1:
        return sh([OCCTL, "disconnect", "user", name_arg(args[0])])
    if cmd == "reload" and not args:
        return sh([OCCTL, "reload"])
    if cmd == "restart" and not args:
        return sh(["systemctl", "restart", "ocserv"])
    if cmd == "ufw-status" and not args:
        return sh(["ufw", "status", "verbose"]) if shutil.which("ufw", path=ENV["PATH"]) else 1
    if cmd == "ipt-input" and not args:
        return sh(["iptables", "-S", "INPUT"]) if shutil.which("iptables", path=ENV["PATH"]) else 1
    if cmd == "cert-info" and not args:
        return cert_info()
    if cmd.startswith("passwd-"):
        return passwd_cmd(cmd, args)
    if cmd == "cert-issue" and len(args) == 2:
        dom, mail = args
        if not DOM_RE.match(dom) or not MAIL_RE.match(mail):
            die("нужны домен и email")
        cb = shutil.which("certbot", path=ENV["PATH"])
        if not cb:
            die("certbot не установлен: apt install certbot", 1)
        r = subprocess.run([cb, "certonly", "--standalone", "-n", "--agree-tos", "--keep-until-expiring", "-m", mail, "-d", dom],
                           capture_output=True, text=True, timeout=200, env=ENV)
        sys.stderr.write(r.stdout + r.stderr)   # stdout помощника — только пути к сертификату
        if r.returncode:
            return r.returncode
        cert_sync(dom)
        return 0
    if cmd == "cert-sync" and len(args) == 1 and DOM_RE.match(args[0]):
        cert_sync(args[0])
        return 0
    die("неизвестная команда")


if __name__ == "__main__":
    sys.exit(main() or 0)
HELPEREOF
sed -i -e "s|@@PASSWD@@|$PF|" -e "s|@@OCCTL@@|$OCCTL|" -e "s|@@USER@@|$PUSER|" "$HELPER"
chown root:root "$HELPER"
chmod 755 "$HELPER"
python3 -m py_compile "$HELPER" 2>/dev/null || die "Помощник не прошёл проверку"
rm -rf /usr/local/sbin/__pycache__

command -v visudo >/dev/null || die "Не найден visudo (пакет sudo)"
SUDO_TMP=$(mktemp)
printf 'Defaults:%s !requiretty, !lecture\n%s ALL=(root) NOPASSWD: %s\n' "$PUSER" "$PUSER" "$HELPER" > "$SUDO_TMP"
visudo -cf "$SUDO_TMP" >/dev/null || { rm -f "$SUDO_TMP"; die "Ошибка в правиле sudoers"; }
install -m 440 -o root -g root "$SUDO_TMP" "$SUDOERS"
rm -f "$SUDO_TMP"

# Конфиг: пароль и секрет сохраняются при повторной установке
setenv() {
  if grep -q "^$1=" "$ENVF"; then sed -i "s|^$1=.*|$1=$2|" "$ENVF"; else echo "$1=$2" >> "$ENVF"; fi
}
if [ ! -f "$ENVF" ]; then
  ( umask 077; { echo "OCW_SECRET=$(openssl rand -hex 32)"; } > "$ENVF" )
fi
sed -i '/^OCW_PASSWORD=/d' "$ENVF"  # входа в панель больше нет
sed -i '/^OCW_ALLOW=/d' "$ENVF"  # ограничение по IP теперь только в файрволе
setenv OCW_PASSWD_FILE "$PF"
if [ "$MODE" = standalone ]; then
  if [ -n "${PW1:-}" ]; then
    HASH=$(mkhash "$PW1") || die "Не удалось посчитать хэш пароля"
    setenv OCW_PASSWORD_HASH "$HASH"
  fi
  grep -q '^OCW_PASSWORD_HASH=.' "$ENVF" || die "Не задан пароль панели: запустите install.sh reconfigure"
  setenv OCW_BIND 0.0.0.0; setenv OCW_AUTH 1
  install -m 644 -o root -g root /dev/null /etc/ocserv-web.allow-external
else
  setenv OCW_BIND 127.0.0.1; setenv OCW_AUTH 0
  sed -i '/^OCW_PASSWORD_HASH=/d' "$ENVF"
  rm -f /etc/ocserv-web.allow-external
fi
setenv OCW_PORT "$PORT"
setenv OCW_VPN_HOST "$HOST"
sed -i '/^OCW_VPN_PORT=/d' "$ENVF"   # порт панель читает из ocserv.conf
setenv OCW_OCSERV_CONF "$CONF"
setenv OCW_GEOIP "$GEO"
setenv OCW_HELPER "$HELPER"
sed -i '/^OCW_GEO_LINK=/d;/^OCW_GEO_AUTO=/d' "$ENVF"   # старая ссылка и автообновление больше не используются

# Сертификат Let's Encrypt раньше лежал в /etc/letsencrypt (читал только root): копия для панели + хук обновления
TC=$(cur OCW_TLS_CERT)
if [[ "$TC" =~ ^/etc/letsencrypt/live/([^/]+)/ ]]; then
  if OUT=$("$HELPER" cert-sync "${BASH_REMATCH[1]}" 2>/dev/null); then
    read -r C1 K1 <<< "$OUT"; setenv OCW_TLS_CERT "$C1"; setenv OCW_TLS_KEY "$K1"
  else
    echo "${Y}Не удалось скопировать сертификат Let's Encrypt для панели: будет самоподписанный (выпустите заново в настройках)${N}"
    TC=""
  fi
fi
case "$(cur OCW_TLS_CERT)" in
  /etc/ocserv-web/le/*) ;;
  *) setenv OCW_TLS_CERT /etc/ocserv-web/tls.crt; setenv OCW_TLS_KEY /etc/ocserv-web/tls.key ;;
esac

if [ "$UPDATE" = 0 ] || [ ! -s /etc/ocserv-web/tls.crt ]; then
  if [[ "$HOST" =~ ^[0-9.]+$ ]]; then SAN="IP:$HOST"; else SAN="DNS:$HOST"; fi
  openssl req -x509 -newkey rsa:2048 -nodes -days 825 -subj "/CN=ocserv-web" -addext "subjectAltName=$SAN" \
    -keyout /etc/ocserv-web/tls.key -out /etc/ocserv-web/tls.crt 2>/dev/null || die "Не удалось создать сертификат"
fi
chown -R "$PUSER:$PUSER" /etc/ocserv-web /var/lib/ocserv-web "$GEO_DIR"
chmod 700 /etc/ocserv-web /var/lib/ocserv-web
chmod 600 /etc/ocserv-web/env /etc/ocserv-web/tls.key

SUPP=""
if getent group systemd-journal >/dev/null; then SUPP="SupplementaryGroups=systemd-journal"; fi
cat > /etc/systemd/system/ocserv-web.service <<EOF
[Unit]
Description=ocserv web console
After=network.target ocserv.service

[Service]
User=$PUSER
Group=$PUSER
$SUPP
AmbientCapabilities=CAP_NET_BIND_SERVICE
EnvironmentFile=/etc/ocserv-web/env
ExecStart=/usr/bin/python3 /opt/ocserv-web/app.py
Restart=always
RestartSec=3
PrivateTmp=true
ProtectHome=true
ProtectControlGroups=true

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable ocserv-web >/dev/null 2>&1
systemctl restart ocserv-web
sleep 2
systemctl is-active --quiet ocserv-web || { journalctl -u ocserv-web -n 20 --no-pager; die "Панель не запустилась"; }
runuser -u "$PUSER" -- sudo -n "$HELPER" passwd-list >/dev/null 2>&1 \
  || echo "${Y}Предупреждение: пользователь $PUSER не может вызвать помощника через sudo (проверьте $SUDOERS)${N}"
runuser -u "$PUSER" -- test -r "$CONF" 2>/dev/null \
  || echo "${Y}Предупреждение: $CONF не читается пользователем $PUSER, порт ocserv в панели может определяться неверно${N}"

echo
echo "${G}${B}Готово. WEB-oc-Panel установлена.${N}"
if [ "$MODE" = standalone ]; then
  echo "  Режим:        самостоятельный (слушает 0.0.0.0:$PORT, HTTPS, вход по паролю)"
  echo "  Адрес:        ${C}https://$HOST:$PORT${N}"
  [ "${GENPW:-0}" = 1 ] && echo "  Пароль:       ${C}$PW1${N}  (показан один раз, сохраните)"
  echo "  Домен/IP:     ${C}$HOST${N}"
  echo "  Работает от:  $PUSER (не root); действия с правами root выполняет $HELPER"
  echo
  echo "Откройте порт $PORT/tcp в файрволе. Сертификат самоподписанный: браузер предупредит (замените его в настройках панели)."
  echo "Сменить пароль: sudo bash install.sh passwd. Перевести панель под Helper: install.sh reconfigure (или unify.sh)."
else
  echo "  Режим:        под управлением Helper"
  echo "  WEB-oc-Panel: открывается во вкладке W-oc-P в Helper (внутренний порт 127.0.0.1:$PORT)"
  echo "  Домен/IP:     ${C}$HOST${N}"
  echo "  Внутр. порт:  ${C}$PORT${N} (127.0.0.1)"
  echo "  Вход:         без пароля, только через Helper (панель слушает 127.0.0.1)"
  echo "  Работает от:  $PUSER (не root); действия с правами root выполняет $HELPER"
  echo
  echo "Снаружи порт $PORT открывать не нужно: панель слушает только 127.0.0.1."
fi
