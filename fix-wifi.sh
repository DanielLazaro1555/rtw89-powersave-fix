#!/usr/bin/env bash
# fix-wifi.sh - Diagnostic & fix tool for Linux Wi-Fi power-save latency/drop issues
# Especially targets Realtek rtw89 (e.g. RTL8852CE / RTL8852BE) LPS/ASPM bugs.
# License: MIT

set -euo pipefail

MODPROBE_CONF="/etc/modprobe.d/rtw89.conf"
RUN_SPEED=0
ACTION="status"

usage() {
  cat <<'EOF'
Uso: fix-wifi.sh [OPCIÓN]

Herramienta de diagnóstico y reparación para Wi-Fi lento o con pérdida de paquetes
en Linux (especialmente tarjetas Realtek rtw89 con fallos de ahorro de energía).

Opciones:
  -s, --status    Solo diagnostica el estado actual (por defecto, no requiere sudo)
  -a, --apply     Aplica la reparación (desactiva power_save, configura rtw89 y verifica)
  -r, --revert    Revierte los cambios realizados por --apply
      --speed     Incluye prueba rápida de velocidad de descarga y TTFB (curl)
  -h, --help      Muestra esta ayuda

Ejemplos:
  ./fix-wifi.sh --status --speed
  ./fix-wifi.sh --apply
  ./fix-wifi.sh --revert
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -s|--status) ACTION="status"; shift ;;
      -a|--apply)  ACTION="apply"; shift ;;
      -r|--revert) ACTION="revert"; shift ;;
      --speed)     RUN_SPEED=1; shift ;;
      -h|--help)   usage; exit 0 ;;
      *)
        echo "Opción desconocida: $1" >&2
        usage >&2
        exit 1
        ;;
    esac
  done
}

require_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    exec sudo "$0" "${ORIG_ARGS[@]}"
  fi
}

detect_wifi_iface() {
  local iface
  iface=$(iw dev 2>/dev/null | awk '$1=="Interface"{print $2; exit}')
  if [[ -z "$iface" ]]; then
    echo "Error: No se detectó ninguna interfaz Wi-Fi activa." >&2
    exit 1
  fi
  echo "$iface"
}

get_driver() {
  local iface="$1"
  local driver_path="/sys/class/net/${iface}/device/driver"
  if [[ -L "$driver_path" ]]; then
    basename "$(readlink -f "$driver_path")"
  else
    echo "desconocido"
  fi
}

get_active_con_name() {
  local iface="$1"
  nmcli -t -f DEVICE,NAME con show --active 2>/dev/null \
    | awk -F: -v dev="$iface" '$1==dev {print $2; exit}' || true
}

get_gateway() {
  local iface="$1"
  ip route show default dev "$iface" 2>/dev/null | awk '{print $3; exit}' || true
}

detect_band() {
  local freq="$1"
  local mhz="${freq%%.*}"
  if [[ -z "$mhz" || ! "$mhz" =~ ^[0-9]+$ ]]; then
    echo "desconocida"
  elif (( mhz < 3000 )); then
    echo "2.4 GHz"
  elif (( mhz < 5900 )); then
    echo "5 GHz"
  else
    echo "6 GHz"
  fi
}

print_wifi_stats() {
  local iface="$1"
  local driver con_name link_info ssid freq band signal rx_rate tx_rate tx_failed ps_state

  driver=$(get_driver "$iface")
  con_name=$(get_active_con_name "$iface")
  ps_state=$(iw dev "$iface" get power_save 2>/dev/null | awk '{print $NF}' || echo "N/A")
  link_info=$(iw dev "$iface" link 2>/dev/null || true)

  echo "=== Estado Wi-Fi ($iface) ==="
  echo "  Driver       : $driver"
  echo "  Conexión NM  : ${con_name:-ninguna}"
  echo "  Power save   : $ps_state"

  if echo "$link_info" | grep -q "Not connected"; then
    echo "  Estado       : Desconectado"
    return
  fi

  ssid=$(echo "$link_info" | awk -F'SSID: ' '/SSID:/{print $2; exit}')
  freq=$(echo "$link_info" | awk '/freq:/{print $2; exit}')
  band=$(detect_band "${freq:-0}")
  signal=$(echo "$link_info" | awk '/signal:/{print $2, $3; exit}')
  rx_rate=$(echo "$link_info" | awk -F'rx bitrate: ' '/rx bitrate:/{print $2; exit}')
  tx_rate=$(echo "$link_info" | awk -F'tx bitrate: ' '/tx bitrate:/{print $2; exit}')
  tx_failed=$(iw dev "$iface" station dump 2>/dev/null | awk '/tx failed:/{print $3; exit}' || echo "N/A")

  echo "  SSID         : ${ssid:-N/A}"
  echo "  Banda / Freq : $band (${freq:-N/A} MHz)"
  echo "  Señal        : ${signal:-N/A}"
  echo "  RX bitrate   : ${rx_rate:-N/A}"
  echo "  TX bitrate   : ${tx_rate:-N/A}"
  echo "  TX fallidos  : ${tx_failed:-N/A}"
}

run_ping_test() {
  local target="$1"
  local label="$2"
  local out loss rtt

  echo "--- Ping a $label ($target) ---"
  if out=$(ping -c 10 -i 0.2 -W 2 "$target" 2>/dev/null); then
    loss=$(echo "$out" | awk -F', ' '/packet loss/{print $3}')
    rtt=$(echo "$out" | awk -F'= ' '/rtt|round-trip/{print $2}')
    echo "  Pérdida: ${loss:-N/A} | Latencia (min/avg/max/mdev): ${rtt:-N/A}"
  else
    echo "  Error al hacer ping a $target"
  fi
}

check_rtw89_errors() {
  local count
  count=$(journalctl -k --since "1 hour ago" --no-pager 2>/dev/null \
    | grep -cE "failed to leave lps state|firmware failed to ack for leaving ps mode|SER catches error" || true)
  echo "--- Errores rtw89 en kernel (última hora) ---"
  echo "  Eventos detectados: $count"
}

run_speed_test() {
  if ! command -v curl >/dev/null 2>&1; then
    echo "curl no está instalado; omitiendo prueba de velocidad."
    return
  fi
  echo "--- Prueba rápida de descarga (10 MB Cloudflare) ---"
  curl -s -o /dev/null -w \
    "  DNS: %{time_namelookup}s | Conexión: %{time_connect}s | TTFB: %{time_starttransfer}s | Velocidad: %{speed_download} B/s\n" \
    "https://speed.cloudflare.com/__down?bytes=10000000" || echo "  No se pudo completar la prueba."
}

cmd_status() {
  local iface gw
  iface=$(detect_wifi_iface)
  gw=$(get_gateway "$iface")

  print_wifi_stats "$iface"
  [[ -n "$gw" ]] && run_ping_test "$gw" "Router/Gateway"
  run_ping_test "1.1.1.1" "Internet (1.1.1.1)"
  check_rtw89_errors
  if [[ "$RUN_SPEED" -eq 1 ]]; then
    run_speed_test
  fi
}

cmd_apply() {
  require_root
  local iface driver con_name gw
  iface=$(detect_wifi_iface)
  driver=$(get_driver "$iface")
  con_name=$(get_active_con_name "$iface")
  gw=$(get_gateway "$iface")

  echo ">>> Diagnóstico ANTES de aplicar cambios:"
  print_wifi_stats "$iface"
  [[ -n "$gw" ]] && run_ping_test "$gw" "Router/Gateway"

  echo ""
  echo ">>> Aplicando configuración..."
  if [[ "$driver" == rtw89* ]]; then
    if [[ -f "$MODPROBE_CONF" ]]; then
      cp -a "$MODPROBE_CONF" "${MODPROBE_CONF}.bak.$(date +%Y%m%d%H%M%S)"
      echo "  Respaldo creado de $MODPROBE_CONF"
    fi
    cat <<'EOF' > "$MODPROBE_CONF"
options rtw89_core disable_ps_mode=Y
options rtw89_pci disable_aspm_l1=Y disable_aspm_l1ss=Y
EOF
    echo "  Escrito $MODPROBE_CONF para driver $driver"
  else
    echo "  Aviso: Driver '$driver' no es rtw89*; se omite $MODPROBE_CONF."
  fi

  iw dev "$iface" set power_save off
  echo "  power_save desactivado en $iface"

  if [[ -n "$con_name" ]]; then
    nmcli con modify "$con_name" 802-11-wireless.powersave 2
    nmcli con up "$con_name" >/dev/null
    echo "  NetworkManager powersave=2 aplicado a '$con_name'"
  fi

  sleep 2
  echo ""
  echo ">>> Diagnóstico DESPUÉS de aplicar cambios:"
  print_wifi_stats "$iface"
  [[ -n "$gw" ]] && run_ping_test "$gw" "Router/Gateway"
  if [[ "$RUN_SPEED" -eq 1 ]]; then
    run_speed_test
  fi

  echo ""
  echo "Listo. Reinicia el equipo para que $MODPROBE_CONF cargue en el kernel."
}

cmd_revert() {
  require_root
  local iface con_name latest_bak
  iface=$(detect_wifi_iface)
  con_name=$(get_active_con_name "$iface")

  latest_bak=$(ls -1t "${MODPROBE_CONF}.bak."* 2>/dev/null | head -n 1 || true)
  if [[ -n "$latest_bak" ]]; then
    mv "$latest_bak" "$MODPROBE_CONF"
    echo "Restaurado respaldo: $MODPROBE_CONF"
  elif [[ -f "$MODPROBE_CONF" ]]; then
    rm -f "$MODPROBE_CONF"
    echo "Eliminado: $MODPROBE_CONF"
  fi

  iw dev "$iface" set power_save on || true
  if [[ -n "$con_name" ]]; then
    nmcli con modify "$con_name" 802-11-wireless.powersave 0
    nmcli con up "$con_name" >/dev/null
  fi
  echo "Configuración revertida. Reinicia si modificaste $MODPROBE_CONF."
}

ORIG_ARGS=("$@")
parse_args "$@"

case "$ACTION" in
  status) cmd_status ;;
  apply)  cmd_apply ;;
  revert) cmd_revert ;;
esac
