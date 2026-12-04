#!/usr/bin/env bash
set -euo pipefail

FROM="17:20"
TO="04:30"

export LC_ALL=C
color_schema=org.gnome.settings-daemon.plugins.color
color_path=/org/gnome/settings-daemon/plugins/color
interface_schema=org.gnome.desktop.interface
color_bus=org.gnome.SettingsDaemon.Color
color_object=/org/gnome/SettingsDaemon/Color
extension=nightthemeswitcher@romainvigier.fr
unit=gnome-night-mode
timer=$unit-transition.timer
runtime_dir=${XDG_RUNTIME_DIR:-}/$unit
events=$runtime_dir/events
timer_file=${XDG_RUNTIME_DIR:-}/systemd/user/$timer

fail() {
  printf '%s\n' "$*" >&2
  exit 1
}

# As horas decimais do GNOME são convertidas para o segundo local mais próximo.
hours_to_seconds() {
  awk -v hours="$1" 'BEGIN {
    if (hours !~ /^[0-9]+([.][0-9]+)?([eE][+-]?[0-9]+)?$/ || hours >= 24)
      exit 1
    print int(hours * 3600 + 0.5) % 86400
  }'
}

seconds_to_clock() {
  printf '%02d:%02d:%02d' "$(($1 / 3600))" "$(($1 / 60 % 60))" "$(($1 % 60))"
}

solar_schedule() {
  local properties sunrise sunset
  properties=$(gdbus call --session --timeout 2 --dest "$color_bus" \
    --object-path "$color_object" --method org.freedesktop.DBus.Properties.GetAll \
    "$color_bus" 2>/dev/null) || return 1
  [[ $properties =~ \'Sunrise\':\ \<([0-9.eE+-]+)\> ]] || return 1
  sunrise=$(hours_to_seconds "${BASH_REMATCH[1]}") || return 1
  [[ $properties =~ \'Sunset\':\ \<([0-9.eE+-]+)\> ]] || return 1
  sunset=$(hours_to_seconds "${BASH_REMATCH[1]}") || return 1
  # O GNOME usa os horários manuais quando algum dos dois valores é <= 0.
  (( sunrise > 0 && sunset > 0 )) || return 1
  from=$sunset to=$sunrise
}

schedule_timer() {
  if [[ -e $timer_file ]]; then
    systemctl --user stop "$timer"
  fi
  if [[ $mode == disabled ]] || (( from == to )); then
    if [[ -e $timer_file ]]; then
      rm -- "$timer_file"
      systemctl --user daemon-reload
    fi
    return
  fi

  mkdir -p -- "${timer_file%/*}"
  cat > "$timer_file.new" <<EOF
[Unit]
Description=GNOME Night Light theme transition
PartOf=$unit.service

[Timer]
OnCalendar=*-*-* $(seconds_to_clock "$from")
OnCalendar=*-*-* $(seconds_to_clock "$to")
AccuracySec=1s
WakeSystem=false
EOF
  mv -f -- "$timer_file.new" "$timer_file"
  systemctl --user daemon-reload
  systemctl --user start "$timer"
  printf 'Transições locais em %s e %s.\n' \
    "$(seconds_to_clock "$from")" "$(seconds_to_clock "$to")"
}

reconcile() {
  local event=$1 from=0 to=0 mode=disabled source= range= enabled automatic raw
  local hour minute second now
  local theme=prefer-light
  enabled=$(gsettings get "$color_schema" night-light-enabled)
  if [[ $enabled == true ]]; then
    mode=manual
    automatic=$(gsettings get "$color_schema" night-light-schedule-automatic)
    if [[ $automatic == true ]]; then
      mode=automatic
    fi
    if [[ $mode == automatic ]] && solar_schedule; then
      source=solar
    else
      source=manual
      raw=$(gsettings get "$color_schema" night-light-schedule-from)
      from=$(hours_to_seconds "$raw")
      raw=$(gsettings get "$color_schema" night-light-schedule-to)
      to=$(hours_to_seconds "$raw")
    fi
    range="$from/$to"
  fi

  if [[ $mode == automatic && $source == manual &&
        ( $previous_source != manual || $previous_mode != automatic ) ]]; then
    printf 'Horários solares indisponíveis. Usando os horários manuais salvos.\n'
  fi

  if [[ $event == startup || $range != "$previous_range" ]]; then
    schedule_timer
  fi

  if [[ $mode != disabled ]]; then
    IFS=: read -r hour minute second < <(date +%H:%M:%S)
    now=$((10#$hour * 3600 + 10#$minute * 60 + 10#$second))
    # Horários iguais representam 24 h de Luz noturna no GNOME.
    if (( from < to ? now >= from && now < to : now >= from || now < to )); then
      theme=prefer-dark
    fi
  fi

  if [[ $event == startup || $event == transition || $mode != "$previous_mode" ||
        $theme != "$previous_theme" || ( $event == settings && $range != "$previous_range" ) ]]; then
    if [[ $(gsettings get "$interface_schema" color-scheme) != "'$theme'" ]]; then
      gsettings set "$interface_schema" color-scheme "$theme"
      printf 'Tema aplicado: %s.\n' "$theme"
    fi
  fi
  previous_range=$range previous_mode=$mode previous_source=$source previous_theme=$theme
}

watch_settings() {
  local line previous_range= previous_mode= previous_source= previous_theme=
  # O serviço e o temporizador entregam eventos na mesma fila. Só o serviço
  # decide o tema, lendo o relógio atual inclusive após uma suspensão.
  [[ -p $events ]] || mkfifo -m 600 -- "$events"
  exec 3<> "$events"
  (
    gsettings monitor "$color_schema" || :
    printf 'monitor-ended\n'
  ) >&3 &
  (
    gdbus monitor --session --dest "$color_bus" --object-path "$color_object" || :
    printf 'monitor-ended\n'
  ) >&3 &

  reconcile startup
  while IFS= read -r line <&3; do
    case "$line" in
      night-light-enabled:*|night-light-schedule-automatic:*|night-light-schedule-from:*|night-light-schedule-to:*)
        reconcile settings
        ;;
      *PropertiesChanged*"'${color_bus}'"*"'Sunrise'"*|*PropertiesChanged*"'${color_bus}'"*"'Sunset'"*|"The name $color_bus "*)
        if [[ $previous_mode == automatic ]]; then
          reconcile solar
        fi
        ;;
      transition) reconcile transition ;;
      monitor-ended) fail 'Um monitor do GNOME foi encerrado.' ;;
    esac
  done
}

initialize_schedule() {
  local key saved
  # dconf distingue valores gravados de padrões do schema, mesmo quando
  # o usuário gravou exatamente o valor padrão.
  # Luz noturna já usada pode estar no modo automático padrão do schema.
  for key in night-light-enabled night-light-schedule-automatic night-light-schedule-from night-light-schedule-to; do
    saved=$(dconf read "$color_path/$key")
    [[ -z $saved ]] || return 0
  done
  awk -v from="$FROM" -v to="$TO" 'BEGIN {
    split(from, start, ":")
    split(to, end, ":")
    print "[/]\nnight-light-enabled=true"
    printf "night-light-schedule-automatic=false\n"
    printf "night-light-schedule-from=double %.17g\n", start[1] + start[2] / 60
    printf "night-light-schedule-to=double %.17g\n", end[1] + end[2] / 60
  }' | dconf load "$color_path/"
}

install_night_mode() {
  local tool key enabled_extensions restart=false
  local unit_dir=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user
  local installed=$HOME/.local/libexec/configure-gnome-night-mode.sh

  [[ $EUID != 0 ]] || fail 'Execute como seu usuário na sessão gráfica do GNOME.'
  for tool in awk dconf gsettings gdbus gnome-extensions systemctl; do
    command -v "$tool" >/dev/null || fail "Comando necessário: $tool."
  done
  systemctl --user is-active --quiet graphical-session.target ||
    fail 'Abra um terminal na sessão gráfica do GNOME para executar o instalador.'
  for key in night-light-enabled night-light-schedule-automatic night-light-schedule-from night-light-schedule-to; do
    gsettings get "$color_schema" "$key" >/dev/null
  done
  gsettings get "$interface_schema" color-scheme >/dev/null

  enabled_extensions=$(gnome-extensions list --enabled)
  if grep -Fxq -- "$extension" <<< "$enabled_extensions"; then
    gnome-extensions disable "$extension"
    printf 'Night Theme Switcher desativado.\n'
  fi
  initialize_schedule

  mkdir -p -- "$unit_dir" "${installed%/*}"
  if ! cmp -s -- "${BASH_SOURCE[0]}" "$installed"; then
    install -m 755 -- "${BASH_SOURCE[0]}" "$installed"
    restart=true
  fi
  cat > "$unit_dir/$unit.service" <<'EOF'
[Unit]
Description=Follow the GNOME Night Light schedule
PartOf=graphical-session.target

[Service]
Type=exec
ExecStart=/bin/bash "%h/.local/libexec/configure-gnome-night-mode.sh" --watch
Restart=on-failure
RestartSec=2s
RuntimeDirectory=gnome-night-mode
RuntimeDirectoryMode=0700

[Install]
WantedBy=graphical-session.target
EOF
  cat > "$unit_dir/$unit-transition.service" <<'EOF'
[Unit]
Description=Apply the theme for the current GNOME Night Light interval
PartOf=graphical-session.target

[Service]
Type=oneshot
ExecStart=/bin/bash "%h/.local/libexec/configure-gnome-night-mode.sh" --transition
TimeoutStartSec=5s
EOF
  systemctl --user daemon-reload
  systemctl --user enable "$unit.service"
  if [[ $restart == true ]]; then
    systemctl --user restart "$unit.service"
  else
    systemctl --user start "$unit.service"
  fi
  printf 'Serviço de usuário instalado: %s.service.\n' "$unit"
}

case "${1:-}" in
  '') install_night_mode ;;
  --watch)
    [[ -n ${XDG_RUNTIME_DIR:-} && -d $runtime_dir ]] || fail 'Diretório de execução do serviço indisponível.'
    watch_settings
    ;;
  --transition)
    [[ -n ${XDG_RUNTIME_DIR:-} && -p $events ]] || exit 0
    printf 'transition\n' > "$events"
    ;;
  *) fail "Uso: ${0##*/}" ;;
esac
