# Samsung T22C310 · brilho, contraste e perfil de cor pelo tema do GNOME

`samsung-t22c310-theme.sh` ajusta **apenas** o monitor externo Samsung
T22C310LB conforme `org.gnome.desktop.interface color-scheme`
(`default`/`prefer-light` → claro, `prefer-dark` → escuro), em duas camadas
independentes:

1. **DDC/CI** (`ddcutil`): Brilho (VCP `10`) e Contraste (VCP `12`) do OSD.
2. **Perfil de cor ICC** (`colormgr`/Mutter): à noite, um perfil com curva
   VCGT reduz a luminância do sinal, fazendo o papel da Luz de Fundo menor,
   que o firmware não expõe por DDC/CI. De dia volta o perfil EDID que o
   Mutter gera para o monitor.

A tela interna nunca é tocada. O monitor é localizado pelo EDID (fabricante
`SAM` + modelo `T22C310`) só entre conectores externos (`eDP`/`LVDS`/`DSI` são
ignorados), sem número de display fixo, e no colord só o dispositivo não
embutido do modelo `T22C310` recebe perfis.

## Instalação (idempotente)

Um único comando, executado como seu usuário num terminal da sessão gráfica:

```bash
./samsung-t22c310-theme.sh
```

O instalador:

1. instala pelo APT os pacotes ausentes (`ddcutil` e `colord`, que fornece o
   `colormgr`). Se já estiverem instalados, pula esta etapa sem chamar o
   `sudo`. Depois de instalar, roda `udevadm trigger` para que a regra udev do
   `ddcutil` (`uaccess`) libere os `/dev/i2c-*` para o usuário da sessão, sem
   grupo `i2c` nem novo login;
2. copia o script para `~/.local/libexec/`;
3. cria `~/.config/samsung-t22c310-theme.conf` (só se não existir; chaves novas
   são acrescentadas uma única vez);
4. habilita `samsung-t22c310-theme.service` (`systemd --user`, ligado a
   `graphical-session.target`).

Rode de novo após editar o script.

O instalador também define `org.gnome.desktop.interface font-antialiasing` como
`grayscale` (constante `FONT_ANTIALIASING` no script): o subpixel RGB não combina
com o painel na vertical. Essa configuração é global do GNOME e vale também para
a tela interna. Para voltar: `gsettings set org.gnome.desktop.interface font-antialiasing 'rgba'`.

O serviço reage, sem polling, a:

- troca de tema (`gsettings monitor`, manual ou pela automação de Luz noturna);
- hotplug e religamento do monitor (`udevadm monitor`, subsistema `drm`);
- retorno de suspensão (`PrepareForSleep` do logind).

Eventos de hardware esperam 3 s antes de aplicar. Com o monitor desconectado,
nada é feito (uma linha no log por desconexão). Só os códigos VCP com valor
diferente do alvo são escritos, com 0,2 s entre `setvcp` e conferência por
`getvcp`. O perfil de cor só é trocado se o ativo for outro.

## Uso manual

```bash
./samsung-t22c310-theme.sh --status          # monitor, tema, valores e perfil de cor
./samsung-t22c310-theme.sh --apply           # perfil do tema atual
./samsung-t22c310-theme.sh --light           # força o perfil claro
./samsung-t22c310-theme.sh --dark            # força o perfil escuro
./samsung-t22c310-theme.sh --dark --dry-run  # mostra o que faria, sem alterar
```

Logs: `journalctl --user -u samsung-t22c310-theme -f`

## Calibragem

Edite `~/.config/samsung-t22c310-theme.conf` e rode `--apply`. O arquivo é
relido a cada aplicação, sem reiniciar o serviço. Valores calibrados no olho
em 2026-12-17:

| Ajuste | Controle | Claro | Escuro |
| :--- | :---: | :---: | :---: |
| Brilho do OSD (nível de preto) | VCP `10` | `LIGHT_BRIGHTNESS=85` | `DARK_BRIGHTNESS=75` |
| Contraste do OSD | VCP `12` | `LIGHT_CONTRAST=85` | `DARK_CONTRAST=100` |
| Luminância do branco | ICC (VCGT) | perfil EDID (100%) | `DARK_ICC_LUMINANCE=75` |
| Temperatura de cor | ICC (VCGT) | perfil EDID | `DARK_ICC_KELVIN=6500` |

- `DARK_ICC_LUMINANCE` (20–100): % do branco do dia; 75 equivale à Luz de
  Fundo 15 de 20. Desça de 5 em 5 se o tema escuro ainda ofuscar.
- `DARK_ICC_KELVIN` (3000–6500): 6500 é neutro, porque a Luz noturna do GNOME
  já aquece as duas telas; valores menores aquecem só o Samsung.
- `DARK_ICC_LUMINANCE=100` com `DARK_ICC_KELVIN=6500` desativa o perfil noturno.
- O perfil gerado fica em `~/.local/share/icc/samsung-t22c310-dark-l<lum>-k<K>.icc`;
  ao mudar a calibragem, o antigo é removido do colord e do disco.
- Também dá para ajustar Brilho e Contraste direto no OSD e depois ler os
  números com `--status`. No Padrão, Brilho abaixo de ~45 esmaga os cinzas.

## Configuração física (OSD, uma vez)

Luz de Fundo, Modo de Imagem, MagicAngle e Nitidez não respondem a DDC/CI e
valem para os dois temas. Configuração atual (menu **Imagem**):

| Item do OSD | Valor | Controle |
| :--- | :---: | :--- |
| Modo de Imagem | `Padrão` | só OSD (`Entretenimento` lava o preto) |
| Samsung MagicAngle | `Modo Fixo` (1 de dia, 6 à noite, manual) | só OSD |
| Luz de Fundo | `20` (máx.) | só OSD; a noite fica com o ICC |
| Contraste | `85` / `100` | VCP `12` |
| Brilho | `85` / `75` | VCP `10` |
| Nitidez | `60` | só OSD (VCP `87` lê, não usado) |
| Cor | `50` | só OSD |

Dica: dentro das listas do OSD, quem confirma a opção é o botão **Source**
(o MENU só volta). Cada modo de imagem guarda seus próprios valores: ao trocar
de modo, rode `--apply`.

## Diagnóstico do T22C310LB (ddcutil 2.2.0, HDMI-A-1)

| VCP | Resultado |
| :---: | :--- |
| `10` Brightness | barra **Brilho** do OSD; leitura e escrita confiáveis (0–100) |
| `12` Contrast | barra **Contraste** do OSD; leitura e escrita confiáveis (0–100) |
| `14` Color preset | escritas não correspondem ao valor lido; **não usado** |
| `DC` Display Mode | aceita escrita, sem efeito no Modo de Imagem; **não usado** |
| `87` Sharpness | reflete a Nitidez do OSD (`0x3c` = 60); não usado |
| Luz de Fundo, MagicAngle | não aparecem em nenhum VCP (varredura `getvcp scan` antes e depois) |
| `capabilities` | falha (`Maximum DDC retries exceeded`) |

Valores de fábrica lidos antes dos testes (2026-12-17, modo Entretenimento):
brilho `100`, contraste `71`, color preset `0x05` (6500 K), display mode `0x00`.
Para voltar ao perfil de cor padrão do Samsung, rode `--light` ou defina
`DARK_ICC_LUMINANCE=100`.
