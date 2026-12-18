#!/usr/bin/env bash
set -euo pipefail

# Ajusta o monitor externo Samsung T22C310 conforme o tema claro/escuro do
# GNOME, em duas camadas independentes:
#   1. DDC/CI (ddcutil): Brilho (VCP 10) e Contraste (VCP 12) do OSD;
#   2. Perfil de cor ICC (colord/Mutter): à noite, uma curva VCGT que reduz a
#      luminância no sinal, imitando a Luz de Fundo menor, que não é exposta
#      por DDC/CI.
# A tela interna (eDP/LVDS/DSI) nunca é tocada: o monitor é localizado pelo
# EDID, só entre conectores externos, e no colord só o dispositivo não
# embutido do modelo T22C310 recebe perfis.
#
# Diagnóstico do T22C310LB (ddcutil 2.2.0, HDMI-A-1, /dev/i2c-4):
#   - "ddcutil capabilities" falha (Maximum DDC retries exceeded);
#   - VCP 10 = barra Brilho do OSD (nível de preto), 12 = Contraste: confiáveis;
#   - VCP 14 (Color preset) e DC (Display Mode): escritas sem efeito previsível;
#   - VCP 87 reflete a Nitidez do OSD, mas não é usado;
#   - Luz de Fundo, Modo de Imagem e MagicAngle não aparecem em nenhum VCP.

# ---------------------------------------------------------------------------
# Perfis padrão. Para calibrar, edite o arquivo de configuração criado pelo
# instalador (~/.config/samsung-t22c310-theme.conf); ele é relido a cada
# aplicação, sem reiniciar o serviço.
# ---------------------------------------------------------------------------
LIGHT_BRIGHTNESS=85     # VCP 10 (Brilho do OSD)
LIGHT_CONTRAST=85       # VCP 12 (Contraste do OSD)
DARK_BRIGHTNESS=75      # VCP 10
DARK_CONTRAST=100       # VCP 12
# Perfil ICC noturno. Luminância em % do branco do dia (75 ~ Luz de Fundo
# 15 de 20); temperatura em kelvin (6500 = neutro: a Luz noturna do GNOME já
# aquece as duas telas). 100 e 6500 juntos desativam o perfil noturno.
DARK_ICC_LUMINANCE=75
DARK_ICC_KELVIN=6500
# ---------------------------------------------------------------------------

export LC_ALL=C
MONITOR_MFG=SAM
MONITOR_MODEL=T22C310
SETVCP_INTERVAL=0.2   # Pausa entre setvcp consecutivos.
SETTLE_SECONDS=3      # Espera após hotplug/retorno de suspensão.
RETRIES=3
# Antialiasing de fontes do GNOME, definido pelo instalador. Subpixel RGB não
# combina com o painel na vertical; "grayscale" evita franjas coloridas. É uma
# configuração global: vale também para a tela interna.
FONT_ANTIALIASING=grayscale
# Pacotes do APT usados pelo script; o instalador só instala os ausentes.
REQUIRED_PACKAGES=(ddcutil colord)

interface_schema=org.gnome.desktop.interface
icc_dir=${XDG_DATA_HOME:-$HOME/.local/share}/icc
icc_prefix=samsung-t22c310-dark
unit=samsung-t22c310-theme
config=${XDG_CONFIG_HOME:-$HOME/.config}/$unit.conf
installed=$HOME/.local/libexec/samsung-t22c310-theme.sh
dry_run=false

fail() {
  printf '%s\n' "$*" >&2
  exit 1
}

usage() {
  # Mostra o caminho usado na chamada (relativo ou absoluto).
  printf 'Uso: %s [opção] [--dry-run]\n' "$0"
  cat <<'EOF'

  (sem opção)  Instala/atualiza o serviço systemd --user e o arquivo de
               configuração (pode ser executado várias vezes).
  --apply      Aplica o perfil do tema atual do GNOME.
  --light      Aplica o perfil claro.
  --dark       Aplica o perfil escuro.
  --status     Mostra monitor, tema, valores atuais e alvos.
  --dry-run    Com --apply/--light/--dark: só mostra o que seria feito.
  -h, --help   Mostra esta ajuda.

Configuração: ~/.config/samsung-t22c310-theme.conf
Logs:         journalctl --user -u samsung-t22c310-theme -f
EOF
}

load_config() {
  if [[ -r $config ]]; then
    # shellcheck source=/dev/null
    source "$config"
  fi
  local name
  for name in LIGHT_BRIGHTNESS LIGHT_CONTRAST DARK_BRIGHTNESS DARK_CONTRAST; do
    [[ ${!name} =~ ^[0-9]+$ ]] && (( ${!name} <= 100 )) ||
      fail "Valor inválido em $config: $name=${!name} (use 0-100)."
  done
  [[ $DARK_ICC_LUMINANCE =~ ^[0-9]+$ ]] && (( DARK_ICC_LUMINANCE >= 20 && DARK_ICC_LUMINANCE <= 100 )) ||
    fail "Valor inválido em $config: DARK_ICC_LUMINANCE=$DARK_ICC_LUMINANCE (use 20-100)."
  [[ $DARK_ICC_KELVIN =~ ^[0-9]+$ ]] && (( DARK_ICC_KELVIN >= 3000 && DARK_ICC_KELVIN <= 6500 )) ||
    fail "Valor inválido em $config: DARK_ICC_KELVIN=$DARK_ICC_KELVIN (use 3000-6500)."
}

# Procura o Samsung entre os conectores externos conectados, pelo EDID.
# Define $connector e $bus (número do /dev/i2c-N). Retorna 1 se ausente.
find_monitor() {
  local dir name edid mfg offset text char i ddc
  local letters=ABCDEFGHIJKLMNOPQRSTUVWXYZ
  local -a b
  connector= bus=
  for dir in /sys/class/drm/card*-*; do
    name=${dir##*/}
    name=${name#card*-}
    case $name in eDP-*|LVDS-*|DSI-*) continue ;; esac
    [[ $(cat -- "$dir/status" 2>/dev/null) == connected ]] || continue
    [[ -r $dir/edid && -e $dir/ddc ]] || continue
    edid=$(od -An -v -tu1 -N128 -- "$dir/edid" 2>/dev/null) || continue
    read -r -d "" -a b <<< "$edid" || :
    (( ${#b[@]} == 128 )) || continue
    # Código do fabricante: três letras de 5 bits nos bytes 8-9.
    mfg=$(( b[8] << 8 | b[9] ))
    mfg=${letters:(mfg >> 10 & 31) - 1:1}${letters:(mfg >> 5 & 31) - 1:1}${letters:(mfg & 31) - 1:1}
    [[ $mfg == "$MONITOR_MFG" ]] || continue
    # Nome do modelo: descritor 0xFC em um dos quatro blocos de 18 bytes.
    text=
    for offset in 54 72 90 108; do
      (( b[offset] == 0 && b[offset + 1] == 0 && b[offset + 3] == 0xfc )) || continue
      for (( i = offset + 5; i < offset + 18 && b[i] != 10; i++ )); do
        printf -v char "\\$(printf %03o "${b[i]}")"
        text+=$char
      done
    done
    text=${text%"${text##*[! ]}"}
    [[ $text == "$MONITOR_MODEL" ]] || continue
    ddc=$(readlink -f -- "$dir/ddc")
    [[ ${ddc##*/} =~ ^i2c-([0-9]+)$ ]] || continue
    connector=$name bus=${BASH_REMATCH[1]}
    return 0
  done
  return 1
}

current_theme() {
  if [[ $(gsettings get "$interface_schema" color-scheme) == "'prefer-dark'" ]]; then
    printf dark
  else
    printf light
  fi
}

# Lê um VCP contínuo; imprime o valor atual.
get_vcp() {
  local output
  output=$(ddcutil --bus "$bus" --syslog NEVER getvcp "$1" --terse 2>/dev/null) || return 1
  [[ $output =~ ^VCP\ [0-9A-Fa-f]+\ C\ ([0-9]+)\ [0-9]+$ ]] || return 1
  printf '%s' "${BASH_REMATCH[1]}"
}

set_vcp() {
  # O ddcutil 2.2 avisa "Both --verify and --noverify" mesmo sem --verify;
  # a confirmação é feita aqui, relendo o valor.
  ddcutil --bus "$bus" --syslog NEVER --noverify setvcp "$1" "$2" 2>/dev/null
}

# Aplica um perfil nas duas camadas; uma falha de DDC não impede o ICC.
apply_profile() {
  local profile=$1 status=0
  load_config
  if ! find_monitor; then
    # No serviço, a ausência é registrada só uma vez por desconexão.
    if [[ $quiet_absent == false || $present != false ]]; then
      printf 'Samsung %s não conectado; nada a fazer.\n' "$MONITOR_MODEL"
    fi
    present=false
    return 0
  fi
  if [[ $quiet_absent == true && $present != true ]]; then
    printf 'Samsung %s em %s (/dev/i2c-%s).\n' "$MONITOR_MODEL" "$connector" "$bus"
  fi
  present=true
  apply_ddc "$profile" || status=1
  apply_icc "$profile" || status=1
  return "$status"
}

# Só escreve os códigos VCP cujo valor atual é diferente do alvo.
apply_ddc() {
  local profile=$1 attempt code target value changed i pause=false
  local -a codes=(10 12) targets
  if [[ $profile == dark ]]; then
    targets=("$DARK_BRIGHTNESS" "$DARK_CONTRAST")
  else
    targets=("$LIGHT_BRIGHTNESS" "$LIGHT_CONTRAST")
  fi

  for (( attempt = 1; attempt <= RETRIES; attempt++ )); do
    changed=
    for i in "${!codes[@]}"; do
      code=${codes[i]} target=${targets[i]}
      value=$(get_vcp "$code") || { value=; break; }
      [[ $value == "$target" ]] && continue
      if [[ $dry_run == true ]]; then
        printf '[dry-run] ddcutil --bus %s --syslog NEVER --noverify setvcp %s %s  (atual: %s)\n' \
          "$bus" "$code" "$target" "$value"
        changed+=" $code"
        continue
      fi
      [[ $pause == false ]] || sleep "$SETVCP_INTERVAL"
      pause=true
      set_vcp "$code" "$target" || { value=; break; }
      sleep "$SETVCP_INTERVAL"
      value=$(get_vcp "$code") || { value=; break; }
      [[ $value == "$target" ]] || { value=; break; }
      changed+=" $code=$target"
    done
    if [[ -n $value ]]; then
      if [[ $dry_run == true ]]; then
        [[ -n $changed ]] || printf '[dry-run] DDC do perfil %s já aplicado em %s.\n' "$profile" "$connector"
      elif [[ -n $changed ]]; then
        printf 'DDC do perfil %s aplicado em %s (i2c-%s):%s.\n' "$profile" "$connector" "$bus" "$changed"
      fi
      return 0
    fi
    (( attempt < RETRIES )) && sleep 1
  done
  printf 'Falha de DDC/CI ao aplicar o perfil %s em %s (i2c-%s).\n' "$profile" "$connector" "$bus" >&2
  return 1
}

# Dispositivo do Samsung no colord (criado pelo Mutter): modelo T22C310 e
# não embutido. Define $color_device e $color_profiles (IDs associados).
find_color_device() {
  local listing
  color_device= color_profiles=
  listing=$(colormgr get-devices-by-kind display 2>/dev/null) || return 1
  read -r color_device color_profiles < <(awk -v model="$MONITOR_MODEL" '
    /^Object Path:/ { if (ok) exit; path = $3; m = ""; e = ""; ids = "" }
    /^Model:/ { sub(/^Model:[ \t]+/, ""); m = $0 }
    /^Embedded:/ { e = $2 }
    /^Profile [0-9]+:/ { ids = ids " " $3 }
    m == model && e == "No" { ok = 1 }
    END { if (ok) print path ids }' <<< "$listing") || :
  [[ -n $color_device ]]
}

# Perfil gerado pelo Mutter a partir do EDID do Samsung (usado de dia e como
# base do perfil noturno). Define $edid_profile e $edid_file.
find_edid_profile() {
  local id info
  edid_profile= edid_file=
  for id in $color_profiles; do
    info=$(colormgr find-profile "$id" 2>/dev/null) || continue
    grep -q 'DATA_source=edid' <<< "$info" || continue
    edid_profile=$(awk '/^Object Path:/ { print $3; exit }' <<< "$info")
    edid_file=$(awk '/^Filename:/ { print $2; exit }' <<< "$info")
    [[ -n $edid_profile && -r $edid_file ]] && return 0
  done
  return 1
}

# Copia o perfil EDID trocando a descrição e acrescentando uma tag VCGT que
# escala o sinal por canal (luminância alvo com gama 2,2 e temperatura).
write_dark_icc() {
  python3 -I - "$@" <<'PY'
import hashlib, math, struct, sys, time

src, dst, lum, kelvin, desc = sys.argv[1], sys.argv[2], float(sys.argv[3]), float(sys.argv[4]), sys.argv[5]
data = open(src, 'rb').read()
count = struct.unpack('>I', data[128:132])[0]
tags = [struct.unpack('>4sII', data[132 + 12 * i:144 + 12 * i]) for i in range(count)]


def blackbody(k):
    # Aproximação de Tanner Helland (RGB de 0 a 1).
    t = k / 100
    r = 255 if t <= 66 else 329.698727446 * (t - 60) ** -0.1332047592
    g = 99.4708025861 * math.log(t) - 161.1195681661 if t <= 66 else 288.1221695283 * (t - 60) ** -0.0755148492
    b = 255 if t >= 66 else (0 if t <= 19 else 138.5177312231 * math.log(t - 10) - 305.0447927307)
    return [min(max(c, 0), 255) / 255 for c in (r, g, b)]


signal = lum ** (1 / 2.2)
mult = [signal * min(c / n, 1.0) for c, n in zip(blackbody(kelvin), blackbody(6500))]
vcgt = b'vcgt' + bytes(4) + struct.pack('>IHHH', 0, 3, 256, 2)
for m in mult:
    vcgt += b''.join(struct.pack('>H', round(i / 255 * m * 65535)) for i in range(256))
text = desc.encode('utf-16-be')
mluc = b'mluc' + bytes(4) + struct.pack('>II2s2sII', 1, 12, b'en', b'US', len(text), 28) + text

entries = [(b'desc', mluc)]
entries += [(sig, (off, size)) for sig, off, size in tags if sig not in (b'desc', b'meta', b'vcgt')]
entries.append((b'vcgt', vcgt))
start = 132 + 12 * len(entries)
table, body, placed = b'', b'', {}
for sig, payload in entries:
    shared = isinstance(payload, tuple)
    if shared and payload in placed:
        off, size = placed[payload]
    else:
        blob = data[payload[0]:payload[0] + payload[1]] if shared else payload
        body += bytes(-(start + len(body)) % 4)
        off, size = start + len(body), len(blob)
        body += blob
        if shared:
            placed[payload] = (off, size)
    table += struct.pack('>4sII', sig, off, size)
out = bytearray(data[:128] + struct.pack('>I', len(entries)) + table + body)
out += bytes(-len(out) % 4)
struct.pack_into('>I', out, 0, len(out))
# Data atual no cabeçalho: cada perfil gerado tem checksum novo (o Mutter não
# registra de novo um checksum que já viu na sessão).
struct.pack_into('>6H', out, 24, *time.gmtime()[:6])
out[84:100] = bytes(16)
digest = bytearray(out)
digest[44:48] = digest[64:68] = bytes(4)
out[84:100] = hashlib.md5(digest).digest()
open(dst, 'wb').write(out)
PY
}

# Garante o perfil noturno registrado no colord e remove versões antigas.
# Define $dark_profile (vazio em --dry-run quando ainda não existe).
ensure_dark_profile() {
  local name file old path tmp
  name=$icc_prefix-l$DARK_ICC_LUMINANCE-k$DARK_ICC_KELVIN.icc
  file=$icc_dir/$name
  dark_profile=$(colormgr find-profile-by-filename "$file" 2>/dev/null |
    awk '/^Object Path:/ { print $3; exit }') || :
  if [[ -z $dark_profile ]]; then
    if [[ $dry_run == true ]]; then
      printf '[dry-run] Gerar e importar %s (luminância %s%%, %s K).\n' \
        "$file" "$DARK_ICC_LUMINANCE" "$DARK_ICC_KELVIN"
      return 0
    fi
    # Arquivo que sobrou sem registro (o import exige nome livre).
    rm -f -- "$file"
    tmp=$(mktemp -d)
    write_dark_icc "$edid_file" "$tmp/$name" "$(awk -v l="$DARK_ICC_LUMINANCE" 'BEGIN { print l / 100 }')" \
      "$DARK_ICC_KELVIN" "Samsung T22C310 noite ($DARK_ICC_LUMINANCE%, $DARK_ICC_KELVIN K)" ||
      { rm -rf -- "$tmp"; return 1; }
    colormgr import-profile "$tmp/$name" >/dev/null || { rm -rf -- "$tmp"; return 1; }
    rm -rf -- "$tmp"
    dark_profile=$(colormgr find-profile-by-filename "$file" 2>/dev/null |
      awk '/^Object Path:/ { print $3; exit }') || :
    [[ -n $dark_profile ]] || return 1
    printf 'Perfil de cor noturno criado: %s.\n' "$file"
  fi
  [[ $dry_run == false ]] || return 0
  for old in "$icc_dir/$icc_prefix"-*.icc; do
    [[ -e $old && $old != "$file" ]] || continue
    path=$(colormgr find-profile-by-filename "$old" 2>/dev/null |
      awk '/^Object Path:/ { print $3; exit }') || :
    # delete-profile também desassocia o perfil do dispositivo.
    [[ -z $path ]] || colormgr delete-profile "$path" >/dev/null 2>&1 || :
    rm -f -- "$old"
  done
}

# Dia: perfil EDID do Mutter. Noite: perfil com VCGT. Só o dispositivo do
# Samsung no colord é alterado.
apply_icc() {
  local profile=$1 target current label
  command -v colormgr >/dev/null || return 0
  if ! find_color_device; then
    printf 'Dispositivo do Samsung %s ainda não registrado no colord.\n' "$MONITOR_MODEL" >&2
    return 1
  fi
  if ! find_edid_profile; then
    printf 'Perfil EDID do Samsung %s não encontrado no colord.\n' "$MONITOR_MODEL" >&2
    return 1
  fi
  target=$edid_profile label='EDID (dia)'
  if [[ $profile == dark ]] && (( DARK_ICC_LUMINANCE < 100 || DARK_ICC_KELVIN < 6500 )); then
    ensure_dark_profile || { printf 'Falha ao preparar o perfil de cor noturno.\n' >&2; return 1; }
    target=$dark_profile
    label="noturno ($DARK_ICC_LUMINANCE%, $DARK_ICC_KELVIN K)"
    [[ -n $target ]] || return 0
  fi
  current=$(colormgr --value-only device-get-default-profile "$color_device" 2>/dev/null | head -n 1) || :
  if [[ $current == "$target" ]]; then
    [[ $dry_run == false ]] || printf '[dry-run] Perfil de cor %s já ativo.\n' "$label"
    return 0
  fi
  if [[ $dry_run == true ]]; then
    printf '[dry-run] colormgr device-make-profile-default %s %s  (%s)\n' "$color_device" "$target" "$label"
    return 0
  fi
  colormgr device-add-profile "$color_device" "$target" >/dev/null 2>&1 || :
  colormgr device-make-profile-default "$color_device" "$target" >/dev/null ||
    { printf 'Falha ao ativar o perfil de cor %s.\n' "$label" >&2; return 1; }
  printf 'Perfil de cor %s ativo no Samsung.\n' "$label"
}

show_status() {
  local theme
  load_config
  theme=$(current_theme)
  printf 'Tema do GNOME:  %s\n' "$theme"
  printf 'Configuração:   %s%s\n' "$config" "$([[ -r $config ]] || printf ' (ausente; usando padrões)')"
  printf 'Perfil claro:   brilho %s, contraste %s\n' "$LIGHT_BRIGHTNESS" "$LIGHT_CONTRAST"
  printf 'Perfil escuro:  brilho %s, contraste %s, ICC %s%% / %s K\n' \
    "$DARK_BRIGHTNESS" "$DARK_CONTRAST" "$DARK_ICC_LUMINANCE" "$DARK_ICC_KELVIN"
  if find_monitor; then
    printf 'Monitor:        Samsung %s em %s (/dev/i2c-%s)\n' "$MONITOR_MODEL" "$connector" "$bus"
    printf 'Valores atuais: brilho %s, contraste %s\n' \
      "$(get_vcp 10 || printf '?')" "$(get_vcp 12 || printf '?')"
    if find_color_device; then
      printf 'Perfil de cor:  %s\n' "$(colormgr --value-only device-get-default-profile \
        "$color_device" 2>/dev/null | grep -m 1 -o '[^/]*\.icc$' || printf '?')"
    fi
  else
    printf 'Monitor:        Samsung %s não conectado\n' "$MONITOR_MODEL"
  fi
  printf 'Serviço:        %s\n' "$(systemctl --user is-active "$unit.service" 2>/dev/null || :)"
}

watch_events() {
  local line pending= theme timeout
  # Três fontes de eventos, sem polling: tema do GNOME, hotplug DRM (inclui
  # ligar/desligar o monitor) e retorno de suspensão via logind.
  exec 3< <(
    (
      stdbuf -oL gsettings monitor "$interface_schema" color-scheme || :
      printf 'monitor-ended\n'
    ) &
    (
      stdbuf -oL udevadm monitor --udev --subsystem-match=drm || :
      printf 'monitor-ended\n'
    ) &
    (
      gdbus monitor --system --dest org.freedesktop.login1 \
        --object-path /org/freedesktop/login1 || :
      printf 'monitor-ended\n'
    ) &
    wait
  )

  theme=$(current_theme)
  apply_profile "$theme" || :
  while :; do
    # Eventos de hardware chegam em rajadas: espera o monitor estabilizar.
    timeout=()
    [[ -z $pending ]] || timeout=(-t "$SETTLE_SECONDS")
    if IFS= read -r "${timeout[@]}" line <&3; then
      case $line in
        color-scheme:*)
          theme=$(current_theme)
          apply_profile "$theme" || :
          ;;
        *' change '*'(drm)'*) pending=hotplug ;;
        *PrepareForSleep*false*) pending=resume ;;
        monitor-ended) fail 'Um monitor de eventos foi encerrado.' ;;
      esac
    elif (( $? > 128 )); then
      pending=
      theme=$(current_theme)
      apply_profile "$theme" || :
    else
      fail 'Fila de eventos encerrada.'
    fi
  done
}

install_packages() {
  local package
  local -a missing=()
  for package in "${REQUIRED_PACKAGES[@]}"; do
    [[ $(dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null) == installed ]] ||
      missing+=("$package")
  done
  (( ${#missing[@]} )) || return 0

  command -v sudo >/dev/null || fail "Instale como root: apt install ${missing[*]}"
  printf 'Instalando %s (o sudo pode pedir sua senha).\n' "${missing[*]}"
  sudo apt-get install -y "${missing[@]}" || fail "Falha ao instalar ${missing[*]}."
  # A regra udev do ddcutil (uaccess) só chega aos /dev/i2c-* já existentes
  # depois de um novo evento; sem isso, o acesso só viria no próximo boot.
  sudo udevadm trigger --subsystem-match=i2c-dev --action=change
  sudo udevadm settle
}

install_service() {
  local tool restart=false
  local unit_dir=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user

  [[ $EUID != 0 ]] || fail 'Execute como seu usuário na sessão gráfica do GNOME.'
  command -v dpkg-query >/dev/null || fail 'Este instalador requer Ubuntu/Debian (dpkg).'
  install_packages
  for tool in ddcutil colormgr python3 awk gsettings gdbus udevadm stdbuf od systemctl; do
    command -v "$tool" >/dev/null || fail "Comando necessário: $tool."
  done
  systemctl --user is-active --quiet graphical-session.target ||
    fail 'Abra um terminal na sessão gráfica do GNOME para executar o instalador.'
  gsettings get "$interface_schema" color-scheme >/dev/null
  if [[ $(gsettings get "$interface_schema" font-antialiasing) != "'$FONT_ANTIALIASING'" ]]; then
    gsettings set "$interface_schema" font-antialiasing "$FONT_ANTIALIASING"
    printf 'Antialiasing de fontes do GNOME: %s.\n' "$FONT_ANTIALIASING"
  fi

  if find_monitor; then
    [[ -r /dev/i2c-$bus && -w /dev/i2c-$bus ]] ||
      fail "Sem acesso a /dev/i2c-$bus. Rode 'sudo udevadm trigger --subsystem-match=i2c-dev' ou faça novo login."
    printf 'Samsung %s encontrado em %s (/dev/i2c-%s).\n' "$MONITOR_MODEL" "$connector" "$bus"
  else
    printf 'Samsung %s não conectado agora; o serviço aplicará ao conectar.\n' "$MONITOR_MODEL"
  fi

  if [[ ! -e $config ]]; then
    mkdir -p -- "${config%/*}"
    cat > "$config" <<EOF
# Perfis do Samsung T22C310 (escala 0-100). Relido a cada aplicação.
# Depois de editar: samsung-t22c310-theme.sh --apply
# Valores de fábrica lidos em 2026-12-17: brilho 100, contraste 71.
LIGHT_BRIGHTNESS=$LIGHT_BRIGHTNESS   # VCP 10 (Brilho do OSD), tema claro
LIGHT_CONTRAST=$LIGHT_CONTRAST     # VCP 12 (Contraste do OSD), tema claro
DARK_BRIGHTNESS=$DARK_BRIGHTNESS    # VCP 10, tema escuro
DARK_CONTRAST=$DARK_CONTRAST     # VCP 12, tema escuro
EOF
    printf 'Configuração criada: %s.\n' "$config"
  else
    printf 'Configuração mantida: %s.\n' "$config"
  fi
  # Chaves do perfil ICC noturno, acrescentadas uma única vez.
  if ! grep -q '^DARK_ICC_LUMINANCE=' "$config"; then
    cat >> "$config" <<EOF
# Perfil de cor noturno (só no Samsung): luminância em % do branco do dia
# (20-100; 75 ~ Luz de Fundo 15 de 20) e temperatura em K (3000-6500;
# 6500 = neutro, a Luz noturna do GNOME já aquece). 100 + 6500 desativa.
DARK_ICC_LUMINANCE=$DARK_ICC_LUMINANCE
DARK_ICC_KELVIN=$DARK_ICC_KELVIN
EOF
    printf 'Chaves do perfil de cor noturno acrescentadas a %s.\n' "$config"
  fi

  mkdir -p -- "$unit_dir" "${installed%/*}"
  if ! cmp -s -- "${BASH_SOURCE[0]}" "$installed"; then
    install -m 755 -- "${BASH_SOURCE[0]}" "$installed"
    restart=true
  fi
  cat > "$unit_dir/$unit.service.new" <<'EOF'
[Unit]
Description=Sync Samsung T22C310 brightness/contrast with the GNOME theme
PartOf=graphical-session.target
After=graphical-session.target

[Service]
Type=exec
ExecStart=/bin/bash "%h/.local/libexec/samsung-t22c310-theme.sh" --watch
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=graphical-session.target
EOF
  if ! cmp -s -- "$unit_dir/$unit.service.new" "$unit_dir/$unit.service"; then
    mv -f -- "$unit_dir/$unit.service.new" "$unit_dir/$unit.service"
    restart=true
  else
    rm -- "$unit_dir/$unit.service.new"
  fi
  systemctl --user daemon-reload
  systemctl --user enable "$unit.service"
  if [[ $restart == true ]]; then
    systemctl --user restart "$unit.service"
  else
    systemctl --user start "$unit.service"
  fi
  printf 'Serviço de usuário instalado: %s.service.\n' "$unit"
}

action= quiet_absent=false present=
for arg in "$@"; do
  case $arg in
    --dry-run) dry_run=true ;;
    --apply|--light|--dark|--status|--watch)
      [[ -z $action ]] || fail "Use apenas uma ação por vez."
      action=$arg
      ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done
if [[ $dry_run == true && ! $action =~ ^--(apply|light|dark)$ ]]; then
  fail '--dry-run só vale com --apply, --light ou --dark.'
fi

case $action in
  '') install_service ;;
  --apply) apply_profile "$(current_theme)" ;;
  --light) apply_profile light ;;
  --dark) apply_profile dark ;;
  --status) show_status ;;
  --watch) quiet_absent=true; watch_events ;;
esac
