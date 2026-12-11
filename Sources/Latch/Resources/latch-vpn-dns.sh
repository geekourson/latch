#!/bin/sh
#
# latch-vpn-dns.sh — le DNS du tunnel (SPEC §16).
#
# openvpn ne règle pas le DNS de macOS. Ce script est appelé en `--up` et en
# `--down`, en root, depuis une copie qui appartient à root et dont le hash
# vient d'être vérifié. Il lit les `dhcp-option` poussées par le serveur VPN
# et les écrit dans la configuration dynamique de macOS, via `scutil`.
#
# Rien ici ne dépend de l'environnement au-delà des variables d'openvpn : le
# PATH est fixé, les programmes appelés par leur chemin, et chaque valeur
# poussée est vérifiée avant d'arriver à `scutil`.
#
# Un serveur qui pousse des domaines (`DOMAIN`, `DOMAIN-SEARCH`) n'obtient que
# ces domaines : la résolution est partagée. Sans domaine, ses serveurs DNS
# répondent pour tout le reste, le temps du tunnel.

PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
set -f

SCUTIL=/usr/sbin/scutil
# Surveille openvpn et retire le DNS à sa disparition : un profil avec
# `user nobody` exécute `--down` sans les droits, et un `kill -9` ne
# l'exécute pas du tout.
WATCH=1
RUN=/var/run/app.latch.Latch

# Seul un nom d'interface de tunnel est accepté : il entre dans une clé.
case "$dev" in
  utun[0-9]|utun[0-9][0-9]|utun[0-9][0-9][0-9]|tun[0-9]|tun[0-9][0-9]) ;;
  *) exit 0 ;;
esac
KEY="State:/Network/Service/app.latch.Latch.$dev/DNS"

remove() {
  printf 'remove %s\nquit\n' "$KEY" | "$SCUTIL" >/dev/null 2>&1
}

is_address() {
  case "$1" in
    ''|*[!0-9A-Fa-f:.]*) return 1 ;;
  esac
  return 0
}

is_domain() {
  case "$1" in
    ''|.*|*[!0-9A-Za-z.-]*) return 1 ;;
  esac
  return 0
}

up() {
  servers=""
  domains=""
  i=1
  while :; do
    eval "option=\${foreign_option_$i}"
    [ -n "$option" ] || break
    # `dhcp-option DNS 10.0.0.53`
    set -- $option
    if [ "$1" = "dhcp-option" ] && [ $# -eq 3 ]; then
      case "$2" in
        DNS|DNS6) is_address "$3" && servers="$servers $3" ;;
        DOMAIN|DOMAIN-SEARCH|ADAPTER_DOMAIN_SUFFIX) is_domain "$3" && domains="$domains $3" ;;
      esac
    fi
    i=$((i + 1))
  done

  [ -n "$servers" ] || exit 0

  {
    echo "d.init"
    echo "d.add ServerAddresses *$servers"
    if [ -n "$domains" ]; then
      echo "d.add SupplementalMatchDomains *$domains"
      echo "d.add SearchDomains *$domains"
    else
      # Un domaine de correspondance vide : ce résolveur répond pour tout.
      echo 'd.add SupplementalMatchDomains * ""'
    fi
    echo "set $KEY"
    echo "quit"
  } | "$SCUTIL" >/dev/null 2>&1

  [ "$WATCH" = 1 ] || exit 0
  watcher="$RUN/dns-$dev.pid"
  if [ -f "$watcher" ] && kill -0 "$(cat "$watcher")" 2>/dev/null; then
    exit 0
  fi
  openvpn_pid=$PPID
  (
    trap '' HUP
    while kill -0 "$openvpn_pid" 2>/dev/null; do sleep 5; done
    remove
    rm -f "$watcher"
  ) </dev/null >/dev/null 2>&1 &
  echo $! > "$watcher"
}

case "$script_type" in
  up) up ;;
  down) remove ;;
esac
exit 0
