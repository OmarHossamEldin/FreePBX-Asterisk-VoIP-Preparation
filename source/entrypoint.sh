#!/usr/bin/env bash
set -e

# Everything FreePBX needs is kept in volumes, so `docker compose down` followed by
# `docker compose up -d` brings back the same system. Only `down -v` deletes it.
STATE=/var/lib/freepbx-state
SRC=/usr/local/src/freepbx
DB_USER=freepbxuser
DB_PASS="$(cat /run/secrets/freepbxuser_password)"
MODULES="announcement asterisk-cli blacklist calendar cel configedit ivr miscapps miscdests timeconditions queues soundlang arimanager"

log() { echo "[setup] $*"; }

wait_for() {
  local what="$1" tries="$2"; shift 2
  log "Waiting for $what..."
  for _ in $(seq 1 "$tries"); do
    if "$@" &>/dev/null; then log "$what is ready"; return 0; fi
    sleep 2
  done
  log "ERROR: $what did not become ready"
  return 1
}

db_ready() { MYSQL_PWD="$DB_PASS" mariadb -h db -u "$DB_USER" -e 'USE asteriskcdrdb'; }
asterisk_ready() { asterisk -rx "core show version"; }
get_setting() { fwconsole setting "$1" | sed -E 's/.*\[(.*)\]$/\1/'; }
gen_pass() { head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n'; }

# Files the FreePBX installer writes outside the volumes.
STATE_FILES="amportal.conf odbc.ini freepbx.conf"
save_state() { for f in $STATE_FILES; do cp -a "/etc/$f" "$STATE/"; done; }
restore_state() {
  for f in $STATE_FILES; do cp -a "$STATE/$f" /etc/; done
  ln -sf /var/lib/asterisk/bin/fwconsole /usr/sbin/fwconsole
  ln -sf /var/lib/asterisk/bin/amportal /usr/sbin/amportal
}

# First start only.
install_modules() {
  for mod in $MODULES; do
    if fwconsole ma list | grep -qE "^\| $mod +\|.*Enabled"; then continue; fi
    log "Installing module $mod"
    fwconsole ma downloadinstall "$mod"
  done

  # Match the Asterisk manager login with FreePBX, or every reload fails.
  local user pass
  user=$(get_setting AMPMGRUSER)
  pass=$(get_setting AMPMGRPASS)
  if ! grep -q "^\[$user\]" /etc/asterisk/manager.conf; then
    sed -i -E "1,/^#include/{s/^\[[0-9a-f]{32}\]/[$user]/; s/^secret *=.*/secret = $pass/}" /etc/asterisk/manager.conf
    asterisk -rx "manager reload" >/dev/null
  fi

  if [ -n "$TZ" ]; then fwconsole setting PHPTIMEZONE "$TZ" >/dev/null; fi

  # HTTP server and ARI on ports 8088/8089.
  fwconsole setting HTTPENABLED 1 >/dev/null
  fwconsole setting HTTPBINDADDRESS 0.0.0.0 >/dev/null
  fwconsole setting HTTPTLSBINDADDRESS 0.0.0.0 >/dev/null
  fwconsole setting ENABLE_ARI 1 >/dev/null

  # ARI and AMI user "dev" with random passwords.
  if ! grep -qs '^\[dev\]' /etc/asterisk/ari_additional_custom.conf; then
    printf '\n[dev]\ntype = user\nread_only = no\npassword = %s\n' "$(gen_pass)" >> /etc/asterisk/ari_additional_custom.conf
    chown asterisk:asterisk /etc/asterisk/ari_additional_custom.conf
  fi
  if ! grep -qs '^\[dev\]' /etc/asterisk/manager_custom.conf; then
    printf '\n[dev]\nsecret = %s\ndeny = 0.0.0.0/0.0.0.0\npermit = 172.20.0.0/255.255.0.0\npermit = 127.0.0.1/255.255.255.255\nread = all\nwrite = all\n' "$(gen_pass)" >> /etc/asterisk/manager_custom.conf
    chown asterisk:asterisk /etc/asterisk/manager_custom.conf
  fi
}

# Applies the audio ports and EXTERNAL_IP from docker-compose.yaml / .env when they changed.
# localnets stays empty: Docker makes phones look local (172.20.0.1), and they must
# still be told to send audio to EXTERNAL_IP.
apply_network() {
  cat > /tmp/network.php <<'PHP'
<?php
include '/etc/freepbx.conf';
$s = FreePBX::Sipsettings();
$want = ['rtpstart' => getenv('RTP_START'), 'rtpend' => getenv('RTP_END')];
if (getenv('EXTERNAL_IP')) { $want['externip'] = getenv('EXTERNAL_IP'); }
$changed = false;
foreach ($want as $key => $value) {
    if ((string)$s->getConfig($key) !== $value) { $s->setConfig($key, $value); $changed = true; }
}
exit($changed ? 10 : 0);
PHP
  local rc=0
  php /tmp/network.php || rc=$?
  case $rc in
    0) return 1 ;;
    10) log "Network settings changed (EXTERNAL_IP=${EXTERNAL_IP:-not set}, RTP $RTP_START-$RTP_END)"; return 0 ;;
    *) log "ERROR: could not apply network settings"; exit 1 ;;
  esac
}

mkdir -p "$STATE"

# Start cron
/usr/sbin/cron &

# Start postfix email service
service postfix start

wait_for "database" 90 db_ready

if [ -f "$STATE/freepbx.conf" ]; then restore_state; fi

# Start Asterisk service. Not in the background: the launcher sees any other
# `asterisk` command, such as the readiness check below, as a running Asterisk.
"$SRC/start_asterisk" start
wait_for "Asterisk" 60 asterisk_ready

if [ ! -f "$STATE/freepbx.conf" ]; then
  log "First start: installing FreePBX (takes several minutes)"
  # The installer exits with 1 even when it succeeds, so check its final message.
  (cd "$SRC" && php install -n --dbuser="$DB_USER" --dbpass="$DB_PASS" --dbhost=db) 2>&1 | tee /tmp/install.log || true
  if ! grep -q "You have successfully installed FreePBX" /tmp/install.log; then
    log "ERROR: FreePBX install failed, see the messages above"
    exit 1
  fi
  save_state
fi

reload=no
if [ ! -f "$STATE/modules-installed" ]; then
  install_modules
  reload=yes
fi
if apply_network; then reload=yes; fi
if [ "$reload" = yes ]; then
  fwconsole reload
  # External address and audio ports are only read when Asterisk starts.
  asterisk -rx "core restart now" >/dev/null || true
  sleep 3
  wait_for "Asterisk" 60 asterisk_ready
  save_state
  touch "$STATE/modules-installed"
fi

# Use the certificate FreePBX generated for HTTPS
KEYS=/etc/asterisk/keys/integration
if [ -f "$KEYS/certificate.pem" ] && [ -f "$KEYS/webserver.key" ]; then
  sed -i "s|SSLCertificateFile.*ssl-cert-snakeoil.pem|SSLCertificateFile      $KEYS/certificate.pem|; s|SSLCertificateKeyFile.*ssl-cert-snakeoil.key|SSLCertificateKeyFile  $KEYS/webserver.key|" /etc/apache2/sites-enabled/default-ssl.conf
fi

# Start Fail2ban
rm -f /var/run/fail2ban/fail2ban.pid /var/run/fail2ban/fail2ban.sock
fail2ban-client start &

log "FreePBX is ready"
rm -f /var/run/apache2/apache2.pid
exec apache2ctl -D FOREGROUND
