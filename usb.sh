#!/usr/bin/env bash
set -euo pipefail

show_all=0
verbose=0
for arg in "$@"; do
  case "$arg" in
    --all) show_all=1 ;;
    --verbose) verbose=1 ;;
  esac
done

echo "== USB устройства (serial + без COM-порта) =="

trim() {
  # trim <max_len> <string>
  local max_len="$1"
  shift
  local s="$*"
  if (( ${#s} > max_len )); then
    if (( max_len > 3 )); then
      printf "%s..." "${s:0:max_len-3}"
    else
      printf "%s" "${s:0:max_len}"
    fi
  else
    printf "%s" "$s"
  fi
}

dash() {
  # dash <n>
  local n="$1"
  printf "%*s" "$n" "" | tr " " "-"
}

get_bus_dev_for_tty() {
  # get_bus_dev_for_tty </dev/ttyACM0|/dev/ttyUSB0>
  # prints: "<busnum> <devnum>" or nothing
  local tty="$1"
  local p d
  p="$(readlink -f "/sys/class/tty/$(basename "$tty")/device" 2>/dev/null || true)"
  [[ -n "$p" ]] || return 0

  d="$p"
  while [[ "$d" != "/" && ! -f "$d/busnum" && ! -f "$d/devnum" ]]; do
    d="$(dirname "$d")"
  done
  [[ -f "$d/busnum" && -f "$d/devnum" ]] || return 0
  printf "%s %s" "$(cat "$d/busnum" 2>/dev/null || true)" "$(cat "$d/devnum" 2>/dev/null || true)"
}

driver_from_lsusb_tree() {
  # driver_from_lsusb_tree <busnum> <devnum> <tree_text>
  # prints: "<driver>" or "-" (e.g. "cdc_acm", "hub/4p", "[none]")
  local bus="${1:-}"
  local dev="${2:-}"
  local tree="${3:-}"
  [[ -n "$bus" && -n "$dev" && -n "$tree" ]] || { printf "%s" "-"; return 0; }

  local target_bus target_dev cur_bus
  target_bus=$((10#$bus))
  target_dev=$((10#$dev))
  cur_bus=-1

  local line dev_found driver
  while IFS= read -r line; do
    if [[ "$line" =~ Bus[[:space:]]+([0-9]+)\. ]]; then
      cur_bus=$((10#${BASH_REMATCH[1]}))
    fi
    if (( cur_bus != target_bus )); then
      continue
    fi
    if [[ "$line" =~ Dev[[:space:]]+([0-9]+), ]]; then
      dev_found=$((10#${BASH_REMATCH[1]}))
      if (( dev_found == target_dev )); then
        if [[ "$line" =~ Driver=([^,[:space:]]+) ]]; then
          driver="${BASH_REMATCH[1]}"
          printf "%s" "$driver"
          return 0
        fi
      fi
    fi
  done <<<"$tree"

  printf "%s" "-"
}

port_from_lsusb_tree() {
  # port_from_lsusb_tree <busnum> <devnum> <tree_text>
  # prints: "<port>" or nothing
  local bus="${1:-}"
  local dev="${2:-}"
  local tree="${3:-}"
  [[ -n "$bus" && -n "$dev" && -n "$tree" ]] || return 0

  # нормализовать ведущие нули
  local target_bus target_dev cur_bus
  target_bus=$((10#$bus))
  target_dev=$((10#$dev))
  cur_bus=-1

  local line port dev_found
  while IFS= read -r line; do
    # "/:  Bus 06.Port 1: Dev 1,"
    if [[ "$line" =~ Bus[[:space:]]+([0-9]+)\. ]]; then
      cur_bus=$((10#${BASH_REMATCH[1]}))
    fi

    if (( cur_bus != target_bus )); then
      continue
    fi

    # "|__ Port 5: Dev 2, If 0, ..."
    if [[ "$line" =~ Port[[:space:]]+([0-9]+):[[:space:]]+Dev[[:space:]]+([0-9]+), ]]; then
      port=$((10#${BASH_REMATCH[1]}))
      dev_found=$((10#${BASH_REMATCH[2]}))
      if (( dev_found == target_dev )); then
        printf "%s" "$port"
        return 0
      fi
    fi
  done <<<"$tree"
}

serial_dir="/dev/serial/by-id"
links=()
if [[ -d "$serial_dir" ]]; then
  shopt -s nullglob
  links=( "$serial_dir"/* )
  shopt -u nullglob
fi

use_column=0
if command -v column >/dev/null 2>&1; then
  use_column=1
fi

tmp_files=()
mktemp_file() {
  local f
  f="$(mktemp)"
  tmp_files+=( "$f" )
  printf "%s" "$f"
}
cleanup() {
  for f in "${tmp_files[@]:-}"; do
    rm -f "$f" 2>/dev/null || true
  done
}
trap cleanup EXIT

lsusb_tree=""
if command -v lsusb >/dev/null 2>&1; then
  lsusb_tree="$(lsusb -t 2>/dev/null || true)"
fi

declare -A usb_dev_to_path=()
build_usb_path_map() {
  # build map usb_dev_to_path["<bus>:<dev>"]="<portpath>", e.g. "3:32" -> "1-4"
  local tree="${1:-}"
  [[ -n "$tree" ]] || return 0

  local cur_bus=""
  local line indent depth port dev
  local -a stack=()

  while IFS= read -r line; do
    # root hub line: "/:  Bus 003.Port 001: Dev 001, ..."
    if [[ "$line" =~ ^/: ]]; then
      if [[ "$line" =~ Bus[[:space:]]+([0-9]+)\.Port[[:space:]]+([0-9]+):[[:space:]]+Dev[[:space:]]+([0-9]+), ]]; then
        cur_bus=$((10#${BASH_REMATCH[1]}))
        stack=()
      fi
      continue
    fi

    # child device lines: "    |__ Port 004: Dev 032, If 0, ..."
    if [[ "$line" =~ Port[[:space:]]+([0-9]+):[[:space:]]+Dev[[:space:]]+([0-9]+), ]]; then
      port=$((10#${BASH_REMATCH[1]}))
      dev=$((10#${BASH_REMATCH[2]}))

      indent="${line%%|__*}"
      # depth = indent spaces / 4 (lsusb -t uses 4 spaces per level)
      depth=$(( ${#indent} / 4 ))
      # stack index: depth 1..N
      stack[$depth]="$port"
      # truncate deeper
      local i
      for ((i=depth+1; i<${#stack[@]}; i++)); do
        unset 'stack[i]'
      done

      # build path from stack[1..depth]
      local path=""
      for ((i=1; i<=depth; i++)); do
        [[ -n "${stack[$i]:-}" ]] || continue
        if [[ -z "$path" ]]; then
          path="${stack[$i]}"
        else
          path+="-${stack[$i]}"
        fi
      done

      if [[ -n "$cur_bus" && -n "$path" ]]; then
        usb_dev_to_path["${cur_bus}:${dev}"]="$path"
      fi
    fi
  done <<<"$tree"
}

label_from_bus_dev() {
  # label_from_bus_dev <busnum> <devnum>  -> label like "1", "2", "x1", "x1-3"
  local bus="${1:-}"
  local dev="${2:-}"
  [[ -n "$bus" && -n "$dev" ]] || { printf "%s" "-"; return 0; }
  local b d
  b=$((10#$bus))
  d=$((10#$dev))

  local path="${usb_dev_to_path["${b}:${d}"]:-}"
  [[ -n "$path" ]] || { printf "%s" "-"; return 0; }

  # Разбор пути вида "1-3-1-..." из lsusb -t:
  #  - 1-й сегмент обычно "порт на первом хабе" (часто 1)
  #  - 2-й сегмент = порт передней панели (front)
  #  - 3-й сегмент = порт на расширителе/хабе (downstream) — если он есть
  local -a parts
  IFS='-' read -r -a parts <<<"$path"

  local front="${parts[1]:-}"
  local downstream="${parts[2]:-}"

  # Боковой USB контроллер (Bus 006) помечаем префиксом x
  if (( b == 6 )); then
    if [[ -n "$front" && -n "$downstream" ]]; then
      printf "x%s:%s" "$front" "$downstream"
      return 0
    fi
    if [[ -n "$front" ]]; then
      printf "x%s" "$front"
      return 0
    fi
    printf "x%s" "${parts[0]}"
    return 0
  fi

  # Передняя панель: если есть расширитель — показываем "front:downstream"
  if [[ -n "$front" && -n "$downstream" ]]; then
    printf "%s:%s" "$front" "$downstream"
    return 0
  fi
  if [[ -n "$front" ]]; then
    printf "%s" "$front"
    return 0
  fi

  # fallback: если по какой-то причине нет 2-го сегмента
  printf "%s" "${parts[0]}"
}

build_usb_path_map "$lsusb_tree"

table_tmp="$(mktemp_file)"

printf "%s\t%s\t%s\t%s\t%s\n" "Порт" "TTY" "Драйвер" "Модель" "Имя" >"$table_tmp"
printf "%s\t%s\t%s\t%s\t%s\n" "$(dash 4)" "$(dash 3)" "$(dash 6)" "$(dash 5)" "$(dash 3)" >>"$table_tmp"

declare -A serial_vidpids=()
declare -A tty_to_name=()
declare -A seen_ttys=()
ttys=()

# 1) Сопоставить tty <- имя by-id (если есть)
for link in "${links[@]}"; do
  tty="$(readlink -f "$link" || true)"
  [[ -n "$tty" ]] || continue
  tty_to_name["$tty"]="$(basename "$link")"
done

# 2) Собрать tty из /dev/ttyACM* и /dev/ttyUSB*
shopt -s nullglob
for tty in /dev/ttyACM* /dev/ttyUSB*; do
  [[ -e "$tty" ]] || continue
  if [[ -z "${seen_ttys[$tty]+x}" ]]; then
    seen_ttys["$tty"]=1
    ttys+=( "$tty" )
  fi
done
shopt -u nullglob

# 3) Если tty нет — показать "(нет)" и продолжить (например, когда подключён только ST-LINK без VCP)
if [[ ${#ttys[@]} -eq 0 ]]; then
  : # пока ничего не добавляем — возможно, ниже будут устройства без tty (ST-LINK и т.п.)
else
  # Стабильный порядок
  IFS=$'\n' ttys_sorted=( $(printf "%s\n" "${ttys[@]}" | sort) )
  unset IFS

  for tty in "${ttys_sorted[@]}"; do
    bus_dev="$(get_bus_dev_for_tty "$tty" || true)"
    busnum="$(awk '{print $1}' <<<"$bus_dev")"
    devnum="$(awk '{print $2}' <<<"$bus_dev")"
    port_label="$(label_from_bus_dev "$busnum" "$devnum" || true)"
    [[ -n "$port_label" ]] || port_label="-"

    props="$(udevadm info -q property -n "$tty" 2>/dev/null || true)"
    vid="$(sed -n 's/^ID_VENDOR_ID=//p' <<<"$props" | head -n1)"
    pid="$(sed -n 's/^ID_MODEL_ID=//p' <<<"$props" | head -n1)"
    driver="$(sed -n 's/^ID_USB_DRIVER=//p' <<<"$props" | head -n1)"
    model="$(sed -n 's/^ID_MODEL=//p' <<<"$props" | head -n1)"
    if [[ -z "$model" ]]; then
      model="$(sed -n 's/^ID_USB_MODEL=//p' <<<"$props" | head -n1)"
    fi

    name="${tty_to_name[$tty]:--}"
    name_trimmed="$(trim 44 "$name")"
    printf "%s\t%s\t%s\t%s\t%s\n" "${port_label}" "${tty}" "${driver:-?}" "${model:-?}" "${name_trimmed}" >>"$table_tmp"

    if [[ -n "$vid" && -n "$pid" ]]; then
      serial_vidpids["${vid}:${pid}"]=1
    fi

    if [[ $verbose -eq 1 ]]; then
      echo "  tty: $tty"
      if [[ -n "${tty_to_name[$tty]+x}" ]]; then
        echo "  by-id: ${tty_to_name[$tty]}"
      fi
      ls -l "$tty" 2>/dev/null | sed 's/^/  /' || true
      if [[ -n "$vid" && -n "$pid" ]]; then
        echo "  vid:pid: ${vid}:${pid}"
      fi
    fi
  done
fi

# Добавить ST-LINK даже если он не создал /dev/tty*
if command -v lsusb >/dev/null 2>&1; then
  stlink_lines="$(lsusb | grep -i 'ST-LINK' || true)"
  if [[ -n "$stlink_lines" ]]; then
    while IFS= read -r line; do
      [[ -n "$line" ]] || continue
      vidpid=""
      bus=""
      dev=""
      if [[ "$line" =~ ID[[:space:]]+([0-9a-fA-F]{4}:[0-9a-fA-F]{4}) ]]; then
        vidpid="$(tr 'A-F' 'a-f' <<<"${BASH_REMATCH[1]}")"
      fi
      if [[ "$line" =~ Bus[[:space:]]+([0-9]+) ]]; then
        bus="${BASH_REMATCH[1]}"
      fi
      if [[ "$line" =~ Device[[:space:]]+([0-9]+) ]]; then
        dev="${BASH_REMATCH[1]}"
      fi
      if [[ -n "$vidpid" && -z "${serial_vidpids[$vidpid]+x}" ]]; then
        portno="$(port_from_lsusb_tree "$bus" "$dev" "$lsusb_tree" || true)"
        port_label="$(label_from_bus_dev "$bus" "$dev" || true)"
        [[ -n "$port_label" ]] || port_label="-"
        drv="$(driver_from_lsusb_tree "$bus" "$dev" "$lsusb_tree" || true)"
        # модель/имя: возьмём хвост после VID:PID, чтобы было короче, чем вся строка
        desc="$(sed -n 's/.* ID [0-9a-fA-F]\\{4\\}:[0-9a-fA-F]\\{4\\} //p' <<<"$line" | head -n1)"
        [[ -n "$desc" ]] || desc="$line"
        desc_trimmed="$(trim 44 "$desc")"
        printf "%s\t%s\t%s\t%s\t%s\n" "$port_label" "-" "$drv" "$desc_trimmed" "lsusb:${vidpid}" >>"$table_tmp"
      fi
    done <<<"$stlink_lines"
  fi
fi

# Если вообще ничего не нашли — вывести одну строку "(нет)"
if [[ "$(wc -l <"$table_tmp")" -le 2 ]]; then
  printf "%s\t%s\t%s\t%s\t%s\n" "(нет)" "-" "-" "-" "-" >>"$table_tmp"
fi

if [[ $use_column -eq 1 ]]; then
  column -t -s $'\t' <"$table_tmp"
else
  cat "$table_tmp"
fi

if [[ $show_all -eq 1 ]]; then
  echo
  echo "== Все USB устройства (lsusb --all) =="
  if command -v lsusb >/dev/null 2>&1; then
    lsusb
  else
    echo "lsusb не найден. Установите пакет 'usbutils' (Debian/Ubuntu: apt-get install -y usbutils)."
  fi
fi


