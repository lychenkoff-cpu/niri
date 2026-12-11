#!/usr/bin/env bash
set -u

# ── Цвета и стили ────────────────────────────────────────────────────────
BOLD="\e[1m"; DIM="\e[2m"
GREEN="\e[32m"; RED="\e[31m"; YELLOW="\e[33m"; BLUE="\e[34m"; CYAN="\e[36m"; NC="\e[0m"

FAILED=()
SKIPPED_COUNT=0
OK_COUNT=0
LOG_DIR="/tmp/install-logs-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$LOG_DIR"

# ── Хелперы вывода ───────────────────────────────────────────────────────
section(){ echo -e "\n${BOLD}${CYAN}── $1 ──${NC}"; }
log(){ echo -e "${BLUE}==>${NC} $1"; }
ok(){ echo -e "${GREEN}✔ OK${NC}"; ((OK_COUNT++)); }
skip(){ echo -e "${YELLOW}⏭ SKIPPED${NC}"; ((SKIPPED_COUNT++)); }
fail(){ echo -e "${RED}✘ FAILED${NC}"; FAILED+=("$1"); }
die(){ echo -e "${RED}${BOLD}Ошибка:${NC} $1"; exit 1; }

# Выполняет команду, логирует шаг в отдельный файл, показывает хвост лога при ошибке
run() {
  local name="$1"; shift
  local logfile="$LOG_DIR/$(echo "$name" | tr -c 'a-zA-Zа-яА-Я0-9' '_').log"
  printf "  %-42s" "$name"
  if "$@" >"$logfile" 2>&1; then
    ok
    return 0
  else
    fail "$name"
    echo -e "    ${DIM}└─ последние строки лога ($logfile):${NC}"
    tail -n 5 "$logfile" | sed 's/^/       /'
    return 1
  fi
}

# Как run(), но при ошибке немедленно прерывает выполнение скрипта
run_critical() {
  run "$@" || die "Критический шаг провален: $1. Смотрите лог выше."
}

SUDO_KEEPALIVE_PID=""
cleanup(){
  [[ -n "$SUDO_KEEPALIVE_PID" ]] && kill "$SUDO_KEEPALIVE_PID" 2>/dev/null
}
trap 'echo -e "\n${RED}Скрипт прерван (Ctrl+C).${NC}"; cleanup; exit 130' INT
trap cleanup EXIT

# ── Предварительные проверки ────────────────────────────────────────────
[[ $EUID -eq 0 ]] && die "Запускайте от обычного пользователя с правом sudo, не от root."
command -v sudo   >/dev/null || die "sudo не найден."
command -v pacman >/dev/null || die "Это не Arch Linux (pacman не найден)."

echo -e "${BOLD}${CYAN}"
echo "╔══════════════════════════════════════════╗"
echo "║   Установка окружения — Arch Linux        ║"
echo "╚══════════════════════════════════════════╝"
echo -e "${NC}Логи каждого шага: ${DIM}$LOG_DIR${NC}"

# ── Пароль sudo спрашиваем один раз и держим сессию активной ────────────
log "Введите пароль sudo (потребуется один раз за весь запуск)"
sudo -v || die "Не удалось получить права sudo."
# Фоновый процесс продлевает sudo-сессию, пока жив родительский скрипт
( while true; do sudo -n true; sleep 30; kill -0 "$$" 2>/dev/null || exit; done ) 2>/dev/null &
SUDO_KEEPALIVE_PID=$!

# ── Обновление системы ──────────────────────────────────────────────────
section "Обновление системы"
run_critical "Обновление системы (pacman -Syu)" sudo pacman -Syu --noconfirm

# ── Multilib ─────────────────────────────────────────────────────────────
if ! grep -q "^\[multilib\]" /etc/pacman.conf; then
  section "Multilib"
  run_critical "Включение multilib" sudo sed -i '/^\#\[multilib\]/{s/^#//;n;s/^#//;}' /etc/pacman.conf
  run_critical "Синхронизация после multilib" sudo pacman -Sy
else
  log "Multilib уже включён — пропуск"
fi

# ── Время: RTC в локальном времени ──────────────────────────────────────
# Нужно при дуалбуте с Windows: она хранит в BIOS локальное время, Linux по
# умолчанию — UTC, из-за чего время «прыгает» при переключении систем.
section "Время (RTC)"
if [[ "$(timedatectl show -p LocalRTC --value 2>/dev/null)" == "yes" ]]; then
  printf "  %-42s" "RTC в локальном времени"
  skip
  echo -e "    ${DIM}└─ уже включено${NC}"
else
  run "RTC в локальном времени (set-local-rtc 1)" sudo timedatectl set-local-rtc 1
fi

# ── makepkg: параллельная сборка ────────────────────────────────────────
# По умолчанию makepkg собирает в один поток (MAKEFLAGS в /etc/makepkg.conf
# закомментирован). Задаём -j по числу потоков в пользовательском
# ~/.makepkg.conf — он перекрывает системный и ускоряет ffmpeg-full,
# mpv-git и остальные AUR-пакеты. Если MAKEFLAGS уже задан — не трогаем.
section "Настройка makepkg"
printf "  %-42s" "Параллельная сборка (MAKEFLAGS)"
if grep -qE '^[[:space:]]*MAKEFLAGS=' /etc/makepkg.conf ~/.makepkg.conf 2>/dev/null; then
  skip
  echo -e "    ${DIM}└─ MAKEFLAGS уже задан — не трогаю${NC}"
else
  echo 'MAKEFLAGS="-j$(nproc)"' >> ~/.makepkg.conf
  ok
  echo -e "    ${DIM}└─ записано в ~/.makepkg.conf: MAKEFLAGS=\"-j$(nproc)\"${NC}"
fi

# ── yay (AUR helper) ─────────────────────────────────────────────────────
if ! command -v yay >/dev/null; then
  section "Установка yay (AUR helper)"
  sudo -v   # освежаем sudo-сессию перед сборкой — makepkg сам вызывает sudo для установки
  run_critical "Установка base-devel git" sudo pacman -S --needed --noconfirm base-devel git

  cd /tmp || die "Не удалось перейти в /tmp"
  rm -rf yay
  run_critical "Клонирование репозитория yay" git clone https://aur.archlinux.org/yay.git
  cd yay || die "Не удалось перейти в /tmp/yay"
  sudo -v   # ещё раз освежаем сессию непосредственно перед makepkg -si
  run_critical "Сборка и установка yay" makepkg -si --noconfirm

  command -v yay >/dev/null || die "yay всё ещё не найден после установки — что-то пошло не так."
  cd - >/dev/null || true
else
  log "yay уже установлен — пропуск"
fi

# ── ffmpeg с поддержкой SMB ─────────────────────────────────────────────
# Официальный ffmpeg из репозитория Arch собран без --enable-libsmbclient,
# поэтому mpv и т.п. не могут открывать smb://-ссылки напрямую.
# В AUR есть ffmpeg-full (с libsmbclient), он "provides" ffmpeg, поэтому
# заменяет официальный пакет. Ставим его ДО остальных пакетов, чтобы
# зависимости (fooyin, mpv-git и др.) сразу собирались/ставились на него.
# Если в будущем официальный ffmpeg получит smb — шаг сам пропустится.
section "ffmpeg с поддержкой SMB"
ffmpeg_has_smb() {
  command -v ffmpeg >/dev/null 2>&1 && \
    ffmpeg -hide_banner -protocols 2>/dev/null | grep -qiw smb
}

printf "  %-42s" "Проверка smb в текущем ffmpeg"
if ffmpeg_has_smb; then
  skip
  echo -e "    ${DIM}└─ ffmpeg уже поддерживает smb — замена не нужна${NC}"
else
  echo
  log "Сборка ffmpeg-full из AUR — это ДОЛГО (десятки зависимостей, полная сборка ffmpeg)"
  # --ask 4 = автоматически согласиться на удаление конфликтующего пакета
  # ffmpeg (иначе при --noconfirm pacman отвечает "N" и замена срывается).
  # Старый ffmpeg удаляется только после успешной сборки, так что при
  # ошибке сборки система остаётся с рабочим ffmpeg.
  run "Установка ffmpeg-full (замена ffmpeg)" yay -S --noconfirm --needed --ask 4 ffmpeg-full

  printf "  %-42s" "Проверка smb после установки"
  if ffmpeg_has_smb; then
    ok
  else
    fail "ffmpeg без поддержки smb после установки"
  fi
fi

# ── Пакеты из официальных репозиториев ──────────────────────────────────
# KDE-приложения заменены аналогами без KDE: kate -> mousepad,
# kcalc -> gnome-calculator, ark -> file-roller. doublecmd -> doublecmd-qt6
# (в extra нет пакета "doublecmd" — только варианты -qt5/-qt6; Qt6 без KDE).
PACMAN_PKGS=(
  # окружение: композитор, шелл, порталы, Xwayland (Steam, winbox)
  niri
  noctalia
  xwayland-satellite
  xdg-desktop-portal-gnome
  xdg-desktop-portal-gtk
  qt6-wayland
  wl-clipboard
  xdg-user-dirs
  # видео: Radeon RX 5700 XT (RDNA1) — драйвер amdgpu уже в ядре, нужны Mesa/Vulkan
  linux-firmware
  mesa
  vulkan-radeon
  libva-mesa-driver
  lib32-mesa
  lib32-vulkan-radeon
  vulkan-icd-loader
  lib32-vulkan-icd-loader
  # сеть и bluetooth (панель noctalia управляет ими)
  networkmanager
  bluez
  bluez-utils
  # звук
  pipewire
  pipewire-pulse
  pipewire-alsa
  wireplumber
  pipewire-zeroconf
  # шрифты (на минимальной системе их нет)
  noto-fonts
  noto-fonts-emoji
  ttf-dejavu
  # приложения
  gnome-disk-utility
  steam
  kitty
  doublecmd-qt6
  telegram-desktop
  firefox
  mc
  mousepad
  fooyin
  gnome-calculator
  file-roller
)

AUR_PKGS=(
  winbox
  songrec
  tremotesf
  cctv-viewer
  onlinefix-linux-launcher-bin
  protonup-qt
  mpv-git
  lampa
  amneziavpn-bin
)

section "Пакеты pacman (${#PACMAN_PKGS[@]})"

# Обычный mpv из репозитория не подходит для SVP4 (он не распознаёт его как
# совместимый плеер, даже с vapoursynth в зависимостях) — нужен именно mpv-git.
# Если стоит обычный mpv, убираем его перед установкой mpv-git (конфликт файлов).
if pacman -Qi mpv &>/dev/null; then
  run "Удаление mpv (конфликтует с mpv-git)" sudo pacman -R --noconfirm mpv
fi

for p in "${PACMAN_PKGS[@]}"; do
  if pacman -Qi "$p" &>/dev/null; then
    printf "  %-42s" "$p"; skip
  else
    run "Установка $p" sudo pacman -S --noconfirm --needed "$p"
  fi
done

section "Пакеты AUR (${#AUR_PKGS[@]})"
for p in "${AUR_PKGS[@]}"; do
  if pacman -Qi "$p" &>/dev/null; then
    printf "  %-42s" "$p"; skip
  else
    run "Установка $p" yay -S --noconfirm --needed "$p"
  fi
done


# ── Системные службы ─────────────────────────────────────────────────────
section "Системные службы"
printf "  %-42s" "NetworkManager (автозапуск)"
if systemctl is-enabled --quiet NetworkManager 2>/dev/null; then
  skip
  echo -e "    ${DIM}└─ уже включён${NC}"
elif systemctl is-enabled --quiet systemd-networkd 2>/dev/null; then
  skip
  echo -e "    ${DIM}└─ используется systemd-networkd — не трогаю (без NetworkManager панель noctalia не покажет сети)${NC}"
else
  # без --now: не рвём текущее соединение посреди установки
  sudo systemctl enable NetworkManager.service >/dev/null 2>&1 && ok || fail "Включение NetworkManager"
  echo -e "    ${DIM}└─ включён, заработает после перезагрузки${NC}"
fi

printf "  %-42s" "Bluetooth (bluetooth.service)"
sudo systemctl enable --now bluetooth.service >/dev/null 2>&1 && ok || skip

# ── AmneziaVPN: systemd-resolved для корректного DNS ─────────────────────
# Без этого после подключения AmneziaVPN резолвинг DNS через туннель
# работает некорректно (NetworkManager сам по себе не подхватывает DNS
# от WireGuard-интерфейса амнезии так, как ожидает клиент).
section "Настройка DNS для AmneziaVPN"
printf "  %-42s" "Включение systemd-resolved"
sudo systemctl enable --now systemd-resolved >/dev/null 2>&1 && ok || fail "Включение systemd-resolved"

printf "  %-42s" "Симлинк /etc/resolv.conf -> stub-resolv.conf"
if sudo ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf; then
  ok
else
  fail "Симлинк /etc/resolv.conf"
fi

printf "  %-42s" "Перезапуск NetworkManager"
if systemctl is-active --quiet NetworkManager; then
  sudo systemctl restart NetworkManager >/dev/null 2>&1 && ok || fail "Перезапуск NetworkManager"
else
  skip
  echo -e "    ${DIM}└─ NetworkManager не запущен — подхватится после перезагрузки${NC}"
fi


# ── Настройка mpv (IPC-сокет для SVP) ───────────────────────────────────
section "Настройка mpv"
printf "  %-42s" "IPC-сокет для интеграции с SVP"
mkdir -p ~/.config/mpv
cat > ~/.config/mpv/mpv.conf <<'EOF'
input-ipc-server=/tmp/mpvsocket
cache=yes
demuxer-max-bytes=200M
demuxer-max-back-bytes=50M
EOF
ok

# mpv-git собран из исходников и линкуется против текущих на момент сборки
# версий системных библиотек (libbluray, libplacebo, ffmpeg и т.д.). При их
# обновлении через pacman -Syu mpv-git не пересобирается автоматически и может
# перестать запускаться с ошибкой "error while loading shared libraries".
# Кладём скрипт-помощник для быстрой пересборки в один шаг.
printf "  %-42s" "Скрипт для пересборки mpv-git при поломке"
mkdir -p ~/.local/bin
cat > ~/.local/bin/fix-mpv-git.sh <<'EOF'
#!/usr/bin/env bash
# Пересобирает mpv-git — запускать, если mpv перестал запускаться
# с ошибкой "error while loading shared libraries: lib....so.N"
set -e
echo "Пересборка mpv-git..."
yay -S mpv-git --noconfirm
echo "Готово."
EOF
chmod +x ~/.local/bin/fix-mpv-git.sh
ok
echo -e "    ${DIM}└─ при ошибке 'error while loading shared libraries' запускайте: fix-mpv-git.sh${NC}"

# ── PipeWire: постоянная автозагрузка RAOP-модуля (Moode AirPlay) ───────
# Найдено методом диагностики: module-zeroconf-discover ищет только
# удалённые PulseAudio-серверы (_pulse-server._tcp) и НЕ имеет отношения
# к RAOP/AirPlay. Нужен отдельный модуль module-raop-discover — именно он
# создаёт синк "Moode AirPlay" на основе Avahi/_raop._tcp. Без закрепления
# в pipewire.conf.d синк пропадает после каждой перезагрузки ПК/PipeWire.
#
# ВАЖНО: сам .so-файл этого модуля лежит НЕ в пакете pipewire, а в
# отдельном пакете pipewire-zeroconf (см. PACMAN_PKGS выше). Без него
# pipewire считает raop-discover "mandatory"-модулем, не находит .so и
# падает целиком с exit-code 254 — из-за этого отваливается ВЕСЬ звук,
# а не только AirPlay. Проверено на практике 03.09.2026: пропущенный
# pipewire-zeroconf положил звук во всей системе после чистой установки.
section "Настройка PipeWire (RAOP / Moode AirPlay)"
printf "  %-42s" "Конфиг автозагрузки raop-discover"
mkdir -p ~/.config/pipewire/pipewire.conf.d

# Убираем ошибочный конфиг с zeroconf-discover, если он остался с прошлой
# отладки этой проблемы — этот модуль для RAOP бесполезен.
OLD_ZEROCONF_CONF=~/.config/pipewire/pipewire.conf.d/20-zeroconf-discover.conf
if [[ -f "$OLD_ZEROCONF_CONF" ]] && \
   grep -q "libpipewire-module-zeroconf-discover" "$OLD_ZEROCONF_CONF" && \
   ! grep -q "libpipewire-module-raop-discover" "$OLD_ZEROCONF_CONF"; then
  rm -f "$OLD_ZEROCONF_CONF"
fi

cat > ~/.config/pipewire/pipewire.conf.d/20-raop-discover.conf <<'EOF'
context.modules = [
    { name = libpipewire-module-raop-discover
        args = { }
    }
]
EOF
ok

printf "  %-42s" "Перезапуск PipeWire для применения RAOP"
if command -v systemctl >/dev/null && systemctl --user is-active --quiet pipewire.service 2>/dev/null; then
  systemctl --user restart pipewire pipewire-pulse wireplumber >/dev/null 2>&1 && ok || skip
else
  skip
  echo -e "    ${DIM}└─ PipeWire user-сервис сейчас не активен, применится при следующем входе${NC}"
fi


# ── Niri + Noctalia ─────────────────────────────────────────────────────
# Noctalia v5 — нативный шелл (панель, лаунчер, уведомления, обои, экран
# блокировки, OSD, управление звуком/сетью/bluetooth), пакет из [extra].
# Запускается из niri через spawn-at-startup, управляется командами
# `noctalia msg ...` (бинды лежат в конфиге niri).
# Раскладка: us,ru, переключение Ctrl+Shift, своя на каждое окно
# (track-layout "window" — аналог SwitchMode=Window из прежнего KDE-конфига).
section "Niri + Noctalia"
mkdir -p "$HOME/.config/niri" "$HOME/Pictures/Screenshots" "$HOME/Pictures/reddit_wallpapers"
NIRI_CFG="$HOME/.config/niri/config.kdl"

printf "  %-42s" "Конфиг niri (config.kdl)"
if [[ -f "$NIRI_CFG" ]]; then
  cp "$NIRI_CFG" "$NIRI_CFG.bak-$(date +%Y%m%d-%H%M%S)"
fi
cat > "$NIRI_CFG" <<'NIRI_KDL'
// Конфиг niri, создан install.sh. Документация: https://yalter.github.io/niri/

input {
    keyboard {
        xkb {
            layout "us,ru"
            options "grp:ctrl_shift_toggle"
        }
        // своя раскладка у каждого окна
        track-layout "window"
    }
    touchpad {
        tap
        natural-scroll
    }
}

prefer-no-csd
hotkey-overlay {
    skip-at-startup
}
screenshot-path "~/Pictures/Screenshots/Screenshot from %Y-%m-%d %H-%M-%S.png"

layout {
    gaps 12
    center-focused-column "never"
    preset-column-widths {
        proportion 0.33333
        proportion 0.5
        proportion 0.66667
    }
    default-column-width { proportion 0.5; }
}

// Шелл: панель, лаунчер, уведомления, обои, блокировка
spawn-at-startup "noctalia"

// Позволяет уведомлениям Noctalia активировать окна
debug {
    honor-xdg-activation-with-invalid-serial
}

binds {
    Mod+Shift+Slash { show-hotkey-overlay; }

    // Программы
    Mod+T { spawn "kitty"; }
    Mod+Return { spawn "kitty"; }

    // Noctalia
    Mod+Space { spawn-sh "noctalia msg panel-toggle launcher"; }
    Mod+D { spawn-sh "noctalia msg panel-toggle launcher"; }
    Mod+S { spawn-sh "noctalia msg panel-toggle control-center"; }
    Mod+Comma { spawn-sh "noctalia msg settings-toggle"; }
    Alt+Tab { spawn-sh "noctalia msg window-switcher"; }
    Mod+L { spawn-sh "noctalia msg session lock"; }

    // Сон (как Ctrl+Alt+S в прежнем KDE-конфиге)
    Ctrl+Alt+S { spawn "systemctl" "suspend"; }

    // Звук и яркость
    XF86AudioRaiseVolume allow-when-locked=true { spawn-sh "noctalia msg volume-up"; }
    XF86AudioLowerVolume allow-when-locked=true { spawn-sh "noctalia msg volume-down"; }
    XF86AudioMute allow-when-locked=true { spawn-sh "noctalia msg volume-mute"; }
    XF86MonBrightnessUp allow-when-locked=true { spawn-sh "noctalia msg brightness-up"; }
    XF86MonBrightnessDown allow-when-locked=true { spawn-sh "noctalia msg brightness-down"; }

    // Окна и колонки
    Mod+Q repeat=false { close-window; }
    Mod+O repeat=false { toggle-overview; }

    Mod+Left  { focus-column-left; }
    Mod+Right { focus-column-right; }
    Mod+Down  { focus-window-down; }
    Mod+Up    { focus-window-up; }
    Mod+H     { focus-column-left; }
    Mod+J     { focus-window-down; }
    Mod+K     { focus-window-up; }

    Mod+Ctrl+Left  { move-column-left; }
    Mod+Ctrl+Right { move-column-right; }
    Mod+Ctrl+Down  { move-window-down; }
    Mod+Ctrl+Up    { move-window-up; }

    Mod+Home { focus-column-first; }
    Mod+End  { focus-column-last; }

    Mod+Page_Down { focus-workspace-down; }
    Mod+Page_Up   { focus-workspace-up; }
    Mod+Ctrl+Page_Down { move-column-to-workspace-down; }
    Mod+Ctrl+Page_Up   { move-column-to-workspace-up; }

    Mod+WheelScrollDown cooldown-ms=150 { focus-workspace-down; }
    Mod+WheelScrollUp   cooldown-ms=150 { focus-workspace-up; }

    Mod+1 { focus-workspace 1; }
    Mod+2 { focus-workspace 2; }
    Mod+3 { focus-workspace 3; }
    Mod+4 { focus-workspace 4; }
    Mod+5 { focus-workspace 5; }
    Mod+6 { focus-workspace 6; }
    Mod+7 { focus-workspace 7; }
    Mod+8 { focus-workspace 8; }
    Mod+9 { focus-workspace 9; }
    Mod+Ctrl+1 { move-column-to-workspace 1; }
    Mod+Ctrl+2 { move-column-to-workspace 2; }
    Mod+Ctrl+3 { move-column-to-workspace 3; }
    Mod+Ctrl+4 { move-column-to-workspace 4; }
    Mod+Ctrl+5 { move-column-to-workspace 5; }
    Mod+Ctrl+6 { move-column-to-workspace 6; }
    Mod+Ctrl+7 { move-column-to-workspace 7; }
    Mod+Ctrl+8 { move-column-to-workspace 8; }
    Mod+Ctrl+9 { move-column-to-workspace 9; }

    Mod+R { switch-preset-column-width; }
    Mod+F { maximize-column; }
    Mod+Shift+F { fullscreen-window; }
    Mod+C { center-column; }
    Mod+Minus { set-column-width "-10%"; }
    Mod+Equal { set-column-width "+10%"; }
    Mod+V { toggle-window-floating; }

    // Скриншоты
    Print { screenshot; }
    Ctrl+Print { screenshot-screen; }
    Alt+Print { screenshot-window; }

    Mod+Shift+E { quit; }
}
NIRI_KDL
ok

if command -v niri >/dev/null; then
  printf "  %-42s" "Проверка конфига (niri validate)"
  if niri validate -c "$NIRI_CFG" >"$LOG_DIR/niri_validate.log" 2>&1; then
    ok
  else
    fail "niri validate"
    echo -e "    ${DIM}└─ последние строки лога ($LOG_DIR/niri_validate.log):${NC}"
    tail -n 5 "$LOG_DIR/niri_validate.log" | sed 's/^/       /'
  fi
fi

printf "  %-42s" "Папки пользователя (xdg-user-dirs-update)"
xdg-user-dirs-update >/dev/null 2>&1 && ok || skip


# ── Восстановление сохранённых конфигов (CCTV Viewer, tremotesf) ────────
# ВНИМАНИЕ: эти файлы содержат пароли открытым текстом (RTSP-камеры,
# Transmission RPC). Они встроены прямо в этот скрипт по вашей просьбе —
# если планируете публиковать/шарить install.sh где-либо, сначала вырежьте
# эту секцию или замените пароли.
section "Восстановление сохранённых конфигов"

printf "  %-42s" "CCTV Viewer — конфиг камер"
mkdir -p "$HOME/.config/CCTV Viewer"
# Убираем возможный файл с неверным именем (подчёркивание) от старых прогонов —
# приложение реально читает имя с пробелом: "CCTV Viewer.conf".
rm -f "$HOME/.config/CCTV Viewer/CCTV_Viewer.conf"
base64 -d > "$HOME/.config/CCTV Viewer/CCTV Viewer.conf" <<'CCTV_CONF_B64'
W0dlbmVyYWxdCnNpbmdsZUFwcGxpY2F0aW9uPXRydWUKCltQcmVzZXRzXQpjYXJvdXNlbEludGVydmFsPTE1MDAwCmNhcm91c2VsUnVubmluZz1mYWxzZQoKW1Jvb3RXaW5kb3ddCmZ1bGxTY3JlZW49ZmFsc2UKaGVpZ2h0PTEwMTQKc2lkZWJhckF1dG9Db2xsYXBzZT10cnVlCndpZHRoPTE5MTIKCltTaWRlQmFyXQpjb21wYWN0PWZhbHNlCml0ZW1zU3RhdGU9IntcInByZXNldHNcIjp7XCJjb2xsYXBzZWRcIjp0cnVlfSxcInZpZXdwb3J0XCI6e1wiY29sbGFwc2VkXCI6dHJ1ZX0sXCJ0b29sc1wiOntcImNvbGxhcHNlZFwiOmZhbHNlfX0iCndpbmRvd0RpdmlzaW9uPQoKW1ZpZXddCmhpZGVDdXJzb3JXaGVuRnVsbFNjcmVlbj10cnVlCgpbVmlld3BvcnRdCnVubXV0ZVdoZW5GdWxsU2NyZWVuPWZhbHNlCgpbVmlld3BvcnRzTGF5b3V0c0NvbGxlY3Rpb25dCmN1cnJlbnRJbmRleD0wCmRlZmF1bHRBVkZvcm1hdE9wdGlvbnM9IntcImFuYWx5emVkdXJhdGlvblwiOjAsXCJwcm9iZXNpemVcIjo1MDAwMDB9Igptb2RlbHM9Ilt7XCJhc3BlY3RSYXRpb1wiOntcIndpZHRoXCI6MTYsXCJoZWlnaHRcIjo5fSxcIml0ZW1zXCI6W3tcImF2Rm9ybWF0T3B0aW9uc1wiOnt9LFwiY29sdW1uU3BhblwiOjEsXCJyb3dTcGFuXCI6MSxcInVybFwiOlwicnRzcDovL2FkbWluOkdvdGlrYXgxQDE5Mi4xNjguMTUuMzQ6NTU0L1N0cmVhbWluZy9DaGFubmVscy8xMDFcIixcInZpc2libGVcIjowLFwidm9sdW1lXCI6MH0se1wiYXZGb3JtYXRPcHRpb25zXCI6e30sXCJjb2x1bW5TcGFuXCI6MSxcInJvd1NwYW5cIjoxLFwidXJsXCI6XCJydHNwOi8vYWRtaW46R290aWtheDFAMTkyLjE2OC4xNS4zNDo1NTQvU3RyZWFtaW5nL0NoYW5uZWxzLzIwMVwiLFwidmlzaWJsZVwiOjAsXCJ2b2x1bWVcIjowfSx7XCJhdkZvcm1hdE9wdGlvbnNcIjp7fSxcImNvbHVtblNwYW5cIjoxLFwicm93U3BhblwiOjEsXCJ1cmxcIjpcInJ0c3A6Ly9hZG1pbjpHb3Rpa2F4MUAxOTIuMTY4LjE1LjM0OjU1NC9TdHJlYW1pbmcvQ2hhbm5lbHMvMzAxXCIsXCJ2aXNpYmxlXCI6MCxcInZvbHVtZVwiOjB9LHtcImF2Rm9ybWF0T3B0aW9uc1wiOnt9LFwiY29sdW1uU3BhblwiOjEsXCJyb3dTcGFuXCI6MSxcInVybFwiOlwicnRzcDovL2FkbWluOkdvdGlrYXgxQDE5Mi4xNjguMTUuMzQ6NTU0L1N0cmVhbWluZy9DaGFubmVscy80MDFcIixcInZpc2libGVcIjowLFwidm9sdW1lXCI6MH1dLFwic2l6ZVwiOntcIndpZHRoXCI6MixcImhlaWdodFwiOjJ9fSx7XCJhc3BlY3RSYXRpb1wiOntcIndpZHRoXCI6MTYsXCJoZWlnaHRcIjo5fSxcIml0ZW1zXCI6W3tcImF2Rm9ybWF0T3B0aW9uc1wiOnt9LFwiY29sdW1uU3BhblwiOjEsXCJyb3dTcGFuXCI6MSxcInVybFwiOlwiXCIsXCJ2aXNpYmxlXCI6MCxcInZvbHVtZVwiOjB9LHtcImF2Rm9ybWF0T3B0aW9uc1wiOnt9LFwiY29sdW1uU3BhblwiOjEsXCJyb3dTcGFuXCI6MSxcInVybFwiOlwiXCIsXCJ2aXNpYmxlXCI6MCxcInZvbHVtZVwiOjB9LHtcImF2Rm9ybWF0T3B0aW9uc1wiOnt9LFwiY29sdW1uU3BhblwiOjEsXCJyb3dTcGFuXCI6MSxcInVybFwiOlwiXCIsXCJ2aXNpYmxlXCI6MCxcInZvbHVtZVwiOjB9LHtcImF2Rm9ybWF0T3B0aW9uc1wiOnt9LFwiY29sdW1uU3BhblwiOjEsXCJyb3dTcGFuXCI6MSxcInVybFwiOlwiXCIsXCJ2aXNpYmxlXCI6MCxcInZvbHVtZVwiOjB9LHtcImF2Rm9ybWF0T3B0aW9uc1wiOnt9LFwiY29sdW1uU3BhblwiOjEsXCJyb3dTcGFuXCI6MSxcInVybFwiOlwiXCIsXCJ2aXNpYmxlXCI6MCxcInZvbHVtZVwiOjB9LHtcImF2Rm9ybWF0T3B0aW9uc1wiOnt9LFwiY29sdW1uU3BhblwiOjEsXCJyb3dTcGFuXCI6MSxcInVybFwiOlwiXCIsXCJ2aXNpYmxlXCI6MCxcInZvbHVtZVwiOjB9LHtcImF2Rm9ybWF0T3B0aW9uc1wiOnt9LFwiY29sdW1uU3BhblwiOjEsXCJyb3dTcGFuXCI6MSxcInVybFwiOlwiXCIsXCJ2aXNpYmxlXCI6MCxcInZvbHVtZVwiOjB9LHtcImF2Rm9ybWF0T3B0aW9uc1wiOnt9LFwiY29sdW1uU3BhblwiOjEsXCJyb3dTcGFuXCI6MSxcInVybFwiOlwiXCIsXCJ2aXNpYmxlXCI6MCxcInZvbHVtZVwiOjB9LHtcImF2Rm9ybWF0T3B0aW9uc1wiOnt9LFwiY29sdW1uU3BhblwiOjEsXCJyb3dTcGFuXCI6MSxcInVybFwiOlwiXCIsXCJ2aXNpYmxlXCI6MCxcInZvbHVtZVwiOjB9XSxcInNpemVcIjp7XCJ3aWR0aFwiOjMsXCJoZWlnaHRcIjozfX0se1wiYXNwZWN0UmF0aW9cIjp7XCJ3aWR0aFwiOjE2LFwiaGVpZ2h0XCI6OX0sXCJpdGVtc1wiOlt7XCJhdkZvcm1hdE9wdGlvbnNcIjp7fSxcImNvbHVtblNwYW5cIjoxLFwicm93U3BhblwiOjEsXCJ1cmxcIjpcIlwiLFwidmlzaWJsZVwiOjAsXCJ2b2x1bWVcIjowfV0sXCJzaXplXCI6e1wid2lkdGhcIjoxLFwiaGVpZ2h0XCI6MX19LHtcImFzcGVjdFJhdGlvXCI6e1wid2lkdGhcIjoxNixcImhlaWdodFwiOjl9LFwiaXRlbXNcIjpbe1wiYXZGb3JtYXRPcHRpb25zXCI6e30sXCJjb2x1bW5TcGFuXCI6MSxcInJvd1NwYW5cIjoxLFwidXJsXCI6XCJcIixcInZpc2libGVcIjowLFwidm9sdW1lXCI6MH0se1wiYXZGb3JtYXRPcHRpb25zXCI6e30sXCJjb2x1bW5TcGFuXCI6MSxcInJvd1NwYW5cIjoxLFwidXJsXCI6XCJcIixcInZpc2libGVcIjowLFwidm9sdW1lXCI6MH0se1wiYXZGb3JtYXRPcHRpb25zXCI6e30sXCJjb2x1bW5TcGFuXCI6MSxcInJvd1NwYW5cIjoxLFwidXJsXCI6XCJcIixcInZpc2libGVcIjowLFwidm9sdW1lXCI6MH0se1wiYXZGb3JtYXRPcHRpb25zXCI6e30sXCJjb2x1bW5TcGFuXCI6MSxcInJvd1NwYW5cIjoxLFwidXJsXCI6XCJcIixcInZpc2libGVcIjowLFwidm9sdW1lXCI6MH0se1wiYXZGb3JtYXRPcHRpb25zXCI6e30sXCJjb2x1bW5TcGFuXCI6MSxcInJvd1NwYW5cIjoxLFwidXJsXCI6XCJcIixcInZpc2libGVcIjowLFwidm9sdW1lXCI6MH0se1wiYXZGb3JtYXRPcHRpb25zXCI6e30sXCJjb2x1bW5TcGFuXCI6MSxcInJvd1NwYW5cIjoxLFwidXJsXCI6XCJcIixcInZpc2libGVcIjowLFwidm9sdW1lXCI6MH0se1wiYXZGb3JtYXRPcHRpb25zXCI6e30sXCJjb2x1bW5TcGFuXCI6MSxcInJvd1NwYW5cIjoxLFwidXJsXCI6XCJcIixcInZpc2libGVcIjowLFwidm9sdW1lXCI6MH0se1wiYXZGb3JtYXRPcHRpb25zXCI6e30sXCJjb2x1bW5TcGFuXCI6MSxcInJvd1NwYW5cIjoxLFwidXJsXCI6XCJcIixcInZpc2libGVcIjowLFwidm9sdW1lXCI6MH0se1wiYXZGb3JtYXRPcHRpb25zXCI6e30sXCJjb2x1bW5TcGFuXCI6MSxcInJvd1NwYW5cIjoxLFwidXJsXCI6XCJcIixcInZpc2libGVcIjowLFwidm9sdW1lXCI6MH1dLFwic2l6ZVwiOntcIndpZHRoXCI6MyxcImhlaWdodFwiOjN9fV0iCnByZXNldEluZGljYXRvcj10cnVlCg==
CCTV_CONF_B64
ok

printf "  %-42s" "tremotesf — конфиг приложения"
mkdir -p "$HOME/.config/tremotesf"
base64 -d > "$HOME/.config/tremotesf/tremotesf.conf" <<'TREMOTESF_CONF_B64'
W0dlbmVyYWxdCmxhc3RPcGVuVG9ycmVudERpcmVjdG9yeT0vaG9tZS9qb2hubnkv0JfQsNCz0YDRg9C30LrQuApsb2NhbFRvcnJlbnRGaWxlc1ZpZXdIZWFkZXJTdGF0ZT1AQnl0ZUFycmF5KFwwXDBcMFx4ZmZcMFwwXDBcMFwwXDBcMFx4MVwwXDBcMFwwXDBcMFwwXDBceDFcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXDBceDFceGQzXDBcMFwwXHgzXHgxXHgxXDBceDFcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXDBceDY0XHhmZlx4ZmZceGZmXHhmZlwwXDBcMFx4ODFcMFwwXDBcMFwwXDBcMFx4M1wwXDBcMFx4YmJcMFwwXDBceDFcMFwwXDBcMFwwXDBcMFx4OGFcMFwwXDBceDFcMFwwXDBcMFwwXDBcMFx4OGVcMFwwXDBceDFcMFwwXDBcMFwwXDBceDNceGU4XDBcMFwwXDBceDY0XDBcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXHgxKQptYWluV2luZG93R2VvbWV0cnk9QEJ5dGVBcnJheShceDFceGQ5XHhkMFx4Y2JcMFx4M1wwXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFx4NFx4ZTRcMFwwXHgyXHhjNlwwXDBcMFwwXDBcMFwwXDBcMFwwXHg0XHhlNFwwXDBceDJceGM2XDBcMFwwXDBcMFwwXDBcMFxhXHg4MFwwXDBcMFwwXDBcMFwwXDBcMFwwXHg0XHhlNFwwXDBceDJceGM2KQptYWluV2luZG93U3RhdGU9QEJ5dGVBcnJheShcMFwwXDBceGZmXDBcMFwwXDBceGZkXDBcMFwwXDBcMFwwXHg0XHhlNVwwXDBceDJaXDBcMFwwXHg0XDBcMFwwXHg0XDBcMFwwXGJcMFwwXDBcYlx4ZmNcMFwwXDBceDFcMFwwXDBceDJcMFwwXDBceDFcMFwwXDBceGVcMHRcMG9cMG9cMGxcMFx4NDJcMFx4NjFcMHJceDFcMFwwXDBcMFx4ZmZceGZmXHhmZlx4ZmZcMFwwXDBcMFwwXDBcMFwwKQpwZWVyc1ZpZXdIZWFkZXJTdGF0ZT1AQnl0ZUFycmF5KFwwXDBcMFx4ZmZcMFwwXDBcMFwwXDBcMFx4MVwwXDBcMFx4MVwwXDBcMFwwXHgxXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXHgyXHhiY1wwXDBcMFxhXHgxXHgxXDBceDFcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXDBceDY0XHhmZlx4ZmZceGZmXHhmZlwwXDBcMFx4ODFcMFwwXDBcMFwwXDBcMFxhXDBcMFwwXHg2NFwwXDBcMFx4MVwwXDBcMFwwXDBcMFwwXHg2NFwwXDBcMFx4MVwwXDBcMFwwXDBcMFwwXHg2NFwwXDBcMFx4MVwwXDBcMFwwXDBcMFwwXHg2NFwwXDBcMFx4MVwwXDBcMFwwXDBcMFwwXHg2NFwwXDBcMFx4MVwwXDBcMFwwXDBcMFwwXHg2NFwwXDBcMFx4MVwwXDBcMFwwXDBcMFwwXHg2NFwwXDBcMFx4MVwwXDBcMFwwXDBcMFx4M1x4ZThcMFwwXDBcMFx4NjRcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXDBceDEpCnNwbGl0dGVyU3RhdGU9QEJ5dGVBcnJheShcMFwwXDBceGZmXDBcMFwwXHgxXDBcMFwwXHgyXDBcMFwwXHhhNFwwXDBceDFcMFwwXHhmZlx4ZmZceGZmXHhmZlx4MVwwXDBcMFx4MVwwKQp0b3JyZW50RmlsZXNWaWV3SGVhZGVyU3RhdGU9QEJ5dGVBcnJheShcMFwwXDBceGZmXDBcMFwwXDBcMFwwXDBceDFcMFwwXDBcMFwwXDBcMFwwXHgxXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXHgxXHhmNFwwXDBcMFx4NVx4MVx4MVwwXHgxXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXHg2NFx4ZmZceGZmXHhmZlx4ZmZcMFwwXDBceDgxXDBcMFwwXDBcMFwwXDBceDVcMFwwXDBceDY0XDBcMFwwXHgxXDBcMFwwXDBcMFwwXDBceDY0XDBcMFwwXHgxXDBcMFwwXDBcMFwwXDBceDY0XDBcMFwwXHgxXDBcMFwwXDBcMFwwXDBceDY0XDBcMFwwXHgxXDBcMFwwXDBcMFwwXDBceDY0XDBcMFwwXHgxXDBcMFwwXDBcMFwwXHgzXHhlOFwwXDBcMFwwXHg2NFwwXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFx4MSkKdG9ycmVudFByb3BlcnRpZXNEaWFsb2dHZW9tZXRyeT1AQnl0ZUFycmF5KFx4MVx4ZDlceGQwXHhjYlwwXHgzXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXHgyXHhhN1wwXDBceDJceGZcMFwwXDBcMFwwXDBcMFwwXDBcMFx4Mlx4YTdcMFwwXHgyXHhmXDBcMFwwXDBcMFwwXDBcMFxhXHg4MFwwXDBcMFwwXDBcMFwwXDBcMFwwXHgyXHhhN1wwXDBceDJceGYpCnRvcnJlbnRzVmlld0hlYWRlclN0YXRlPUBCeXRlQXJyYXkoXDBcMFwwXHhmZlwwXDBcMFwwXDBcMFwwXHgxXDBcMFwwXHgxXDBcMFwwXHgxMFx4MVwwXDBcMFx4MWFcMFwwXDBcMFwwXDBcMFx4MVwwXDBcMFx4MlwwXDBcMFx4M1wwXDBcMFx4NFwwXDBcMFx4NVwwXDBcMFxiXDBcMFwwXHRcMFwwXDBcblwwXDBcMFx2XDBcMFwwXGZcMFwwXDBcclwwXDBcMFx4ZVwwXDBcMFx4ZlwwXDBcMFxhXDBcMFwwXHgxMFwwXDBcMFx4NlwwXDBcMFx4MTFcMFwwXDBceDEyXDBcMFwwXHgxM1wwXDBcMFx4MTRcMFwwXDBceDE1XDBcMFwwXHgxNlwwXDBcMFx4MTdcMFwwXDBceDE4XDBcMFwwXHgxOVwwXDBcMFx4MWFcMFwwXDBcMFwwXDBcMFx4MVwwXDBcMFx4MlwwXDBcMFx4M1wwXDBcMFx4NFwwXDBcMFx4NVwwXDBcMFx4MTBcMFwwXDBceGVcMFwwXDBceDZcMFwwXDBcYVwwXDBcMFxiXDBcMFwwXHRcMFwwXDBcblwwXDBcMFx2XDBcMFwwXGZcMFwwXDBcclwwXDBcMFx4ZlwwXDBcMFx4MTFcMFwwXDBceDEyXDBcMFwwXHgxM1wwXDBcMFx4MTRcMFwwXDBceDE1XDBcMFwwXHgxNlwwXDBcMFx4MTdcMFwwXDBceDE4XDBcMFwwXHgxOVwwXDBcMFx4MWFSM1x4ZmVceDNcMFwwXDBceDEwXDBcMFwwXHZcMFwwXDBceDY0XDBcMFwwXHgxN1wwXDBcMFx4NjRcMFwwXDBceDEwXDBcMFwwXHg2NFwwXDBcMFx4MVwwXDBcMFx4NjRcMFwwXDBceDE2XDBcMFwwXHg2NFwwXDBcMFx4MTFcMFwwXDBceDY0XDBcMFwwXG5cMFwwXDBceDY0XDBcMFwwXHgxNVwwXDBcMFx4NjRcMFwwXDBcYVwwXDBcMFx4NjRcMFwwXDBceDE5XDBcMFwwXHg2NFwwXDBcMFx4MTJcMFwwXDBceDY0XDBcMFwwXHgxM1wwXDBcMFx4NjRcMFwwXDBceDE0XDBcMFwwXHg2NFwwXDBcMFx4MThcMFwwXDBceDY0XDBcMFwwXHg2XDBcMFwwXHg2NFwwXDBcMFx4NFwwXDBcMFx4NjRcMFwwXHg0QFwwXDBcMFx4MWFceDFceDFcMFx4MVwwXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFx4NjRceGZmXHhmZlx4ZmZceGZmXDBcMFwwXHg4MVwwXDBcMFwwXDBcMFwwXHgxYVwwXDBceDFuXDBcMFwwXHgxXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFx4MVwwXDBcMFwwXDBcMFwwXHg2NFwwXDBcMFx4MVwwXDBcMFwwXDBcMFwwXHg2NFwwXDBcMFx4MVwwXDBcMFwwXDBcMFwwXDBcMFwwXDBceDFcMFwwXDBcMFwwXDBcMFVcMFwwXDBceDFcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXHgxXDBcMFwwXDBcMFwwXDBceDQyXDBcMFwwXHgxXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFx4MVwwXDBcMFwwXDBcMFwwXDBcMFwwXDBceDFcMFwwXDBcMFwwXDBcMFx4MzFcMFwwXDBceDFcMFwwXDBcMFwwXDBcMFx4MzFcMFwwXDBceDFcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXHgxXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFx4MVwwXDBcMFwwXDBcMFwwTlwwXDBcMFx4MVwwXDBcMFwwXDBcMFwwXHg0M1wwXDBcMFx4MVwwXDBcMFwwXDBcMFwwXHg4MFwwXDBcMFx4MVwwXDBcMFwwXDBcMFwwXDBcMFwwXDBceDFcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXHgxXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFx4MVwwXDBcMFwwXDBcMFwwXDBcMFwwXDBceDFcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXHgxXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFx4MVwwXDBcMFwwXDBcMFwwXDBcMFwwXDBceDFcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXHgxXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFx4MVwwXDBcMFwwXDBcMFx4M1x4ZThcMFwwXDBcMFx4NjRcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXDBceDEpCnRyYWNrZXJzVmlld0hlYWRlclN0YXRlPUBCeXRlQXJyYXkoXDBcMFwwXHhmZlwwXDBcMFwwXDBcMFwwXHgxXDBcMFwwXHgxXDBcMFwwXDBceDFcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXDBceDJceGJjXDBcMFwwXGFceDFceDFcMFx4MVwwXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFx4NjRceGZmXHhmZlx4ZmZceGZmXDBcMFwwXHg4MVwwXDBcMFwwXDBcMFwwXGFcMFwwXDBceDY0XDBcMFwwXHgxXDBcMFwwXDBcMFwwXDBceDY0XDBcMFwwXHgxXDBcMFwwXDBcMFwwXDBceDY0XDBcMFwwXHgxXDBcMFwwXDBcMFwwXDBceDY0XDBcMFwwXHgxXDBcMFwwXDBcMFwwXDBceDY0XDBcMFwwXHgxXDBcMFwwXDBcMFwwXDBceDY0XDBcMFwwXHgxXDBcMFwwXDBcMFwwXDBceDY0XDBcMFwwXHgxXDBcMFwwXDBcMFwwXHgzXHhlOFwwXDBcMFwwXHg2NFwwXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFwwXDBcMFx4MSkKdmVydGljYWxTcGxpdHRlclN0YXRlPUBCeXRlQXJyYXkoXDBcMFwwXHhmZlwwXDBcMFx4MVwwXDBcMFx4MVwwXDBcMFx4YzBcMFx4ZmZceGZmXHhmZlx4ZmZceDFcMFwwXDBceDJcMCkK
TREMOTESF_CONF_B64
ok

printf "  %-42s" "tremotesf — список серверов"
base64 -d > "$HOME/.config/tremotesf/servers.conf" <<'SERVERS_CONF_B64'
W0dlbmVyYWxdCmN1cnJlbnQ9dHJhCgpbdHJhXQphZGRUb3JyZW50RGlhbG9nRGlyZWN0b3JpZXM9L2hvbWUvam9obm55L25hcywgL21udC9oZGQKYWRkcmVzcz0xOTIuMTY4LjE1LjUzCmFwaVBhdGg9L3RyYW5zbWlzc2lvbi9ycGMKYXV0aGVudGljYXRpb249dHJ1ZQphdXRvUmVjb25uZWN0RW5hYmxlZD10cnVlCmF1dG9SZWNvbm5lY3RJbnRlcnZhbD0zMApjbGllbnRDZXJ0aWZpY2F0ZT1AQnl0ZUFycmF5KCkKY2xpZW50Q2VydGlmaWNhdGVFbmFibGVkPWZhbHNlCmh0dHBzPWZhbHNlCmxhc3REb3dubG9hZERpcmVjdG9yeT0vbW50L2hkZApsYXN0VG9ycmVudHM9QFZhcmlhbnQoXDBcMFwwXGJcMFwwXDBceDJcMFwwXDBceDEwXDBceDY2XDBpXDBuXDBpXDBzXDBoXDBceDY1XDBceDY0XDBcMFwwXHgxXHgxXDBcMFwwXHgxNFwwaFwwXHg2MVwwc1wwaFwwU1wwdFwwclwwaVwwblwwZ1wwXDBcMFxuXDBcMFwwUFwwXHgzMFwwXHgzOFwwXHgzNVwwXHg2M1wwXHgzMVwwXHg2NFwwXHgzNlwwXHgzNFwwXHgzN1wwXHgzOFwwXHgzOFwwXHg2M1wwXHgzNlwwXHg2M1wwXHg2MlwwXHgzOVwwXHgzNlwwXHg2NVwwXHg2NlwwXHgzNFwwXHgzNVwwXHgzNVwwXHgzNFwwXHg2NFwwXHg2MlwwXHg2NlwwXHgzOVwwXHgzNlwwXHgzMlwwXHg2NlwwXHgzMFwwXHg2MlwwXHgzMFwwXHg2MlwwXHg2M1wwXHg2M1wwXHgzNVwwXHg2MlwwXHgzNFwwXHg2MiksIEBWYXJpYW50KFwwXDBcMFxiXDBcMFwwXHgyXDBcMFwwXHgxMFwwXHg2NlwwaVwwblwwaVwwc1wwaFwwXHg2NVwwXHg2NFwwXDBcMFx4MVx4MVwwXDBcMFx4MTRcMGhcMFx4NjFcMHNcMGhcMFNcMHRcMHJcMGlcMG5cMGdcMFwwXDBcblwwXDBcMFBcMFx4MzJcMFx4MzFcMFx4NjFcMFx4MzZcMFx4NjRcMFx4NjNcMFx4MzVcMFx4NjZcMFx4MzNcMFx4MzdcMFx4NjJcMFx4MzVcMFx4MzBcMFx4NjVcMFx4MzVcMFx4NjZcMFx4NjVcMFx4MzhcMFx4MzJcMFx4MzdcMFx4NjZcMFx4NjZcMFx4MzBcMFx4MzNcMFx4MzFcMFx4MzdcMFx4MzVcMFx4MzhcMFx4NjFcMFx4MzVcMFx4MzhcMFx4MzlcMFx4MzdcMFx4NjRcMFx4NjJcMFx4NjNcMFx4MzBcMFx4MzNcMFx4NjVcMFx4MzkpCm1vdW50ZWREaXJlY3Rvcmllcz1AVmFyaWFudChcMFwwXDBcYlwwXDBcMFwwKQpwYXNzd29yZD1nb3Rpa2F4MQpwb3J0PTkwOTEKcHJveHlIb3N0bmFtZT0KcHJveHlQYXNzd29yZD0KcHJveHlQb3J0PTAKcHJveHlUeXBlPURlZmF1bHQKcHJveHlVc2VyPQpzZXJ2ZXJDZXJ0aWZpY2F0ZU1vZGU9bm9uZQpzZXJ2ZXJMZWFmQ2VydGlmaWNhdGU9QEJ5dGVBcnJheSgpCnNlcnZlclJvb3RDZXJ0aWZpY2F0ZT1AQnl0ZUFycmF5KCkKdGltZW91dD0zMAp1cGRhdGVJbnRlcnZhbD01CnVzZXJuYW1lPWpvaG5ueQo=
SERVERS_CONF_B64
ok

# ── Переключение на SDDM + тема SilentSDDM ──────────────────────────────
section "Дисплей-менеджер (SDDM)"
run_critical "Установка sddm" sudo pacman -S --noconfirm --needed sddm

# без --now: не запускаем SDDM посреди установки — стартует после reboot
printf "  %-42s" "Включение sddm.service"
if sudo systemctl enable sddm.service >"$LOG_DIR/sddm_enable.log" 2>&1; then
  ok
else
  fail "Включение sddm.service"
fi

log "Установка темы SilentSDDM (интерактивный установщик — следите за подсказками ниже)"
SILENT_TMP="$(mktemp -d)"
if git clone -b main --depth=1 https://github.com/uiriansan/SilentSDDM "$SILENT_TMP/SilentSDDM" >"$LOG_DIR/silentsddm_clone.log" 2>&1; then
  if (cd "$SILENT_TMP/SilentSDDM" && ./install.sh); then
    echo -e "  ${GREEN}✔ Тема SilentSDDM установлена${NC}"
    ((OK_COUNT++))
  else
    fail "Установка темы SilentSDDM"
  fi
else
  fail "Клонирование SilentSDDM"
  echo -e "    ${DIM}└─ подробности: $LOG_DIR/silentsddm_clone.log${NC}"
fi
rm -rf "$SILENT_TMP"

# ── Автовход в систему (SDDM → niri) ────────────────────────────────────
printf "  %-42s" "Автовход при загрузке"
SDDM_SESSION=""
[[ -f /usr/share/wayland-sessions/niri.desktop ]] && SDDM_SESSION="niri.desktop"

if [[ -z "$SDDM_SESSION" ]]; then
  skip
  echo -e "    ${DIM}└─ не найден niri.desktop, автологин не настроен${NC}"
else
  sudo mkdir -p /etc/sddm.conf.d
  sudo tee /etc/sddm.conf.d/autologin.conf >/dev/null <<EOF
[Autologin]
User=$USER
Session=$SDDM_SESSION
EOF
  ok
  echo -e "    ${DIM}└─ SDDM, пользователь $USER, сессия: $SDDM_SESSION${NC}"
fi


# ── Настройка kitty (копирование/вставка) ───────────────────────────────
section "Настройка kitty"
printf "  %-42s" "Горячие клавиши Ctrl+Insert / Shift+Insert"
mkdir -p ~/.config/kitty
KITTY_CONF=~/.config/kitty/kitty.conf
touch "$KITTY_CONF"
grep -q "^map ctrl+insert copy_to_clipboard" "$KITTY_CONF" || \
  echo "map ctrl+insert copy_to_clipboard" >> "$KITTY_CONF"
grep -q "^map shift+insert paste_from_clipboard" "$KITTY_CONF" || \
  echo "map shift+insert paste_from_clipboard" >> "$KITTY_CONF"
ok

# ── Автосмена обоев (r/wallpapers через RSS) ─────────────────────────────
# Отдельный самодостаточный установщик — пишет ~/bin/wallpaper.py и
# systemd --user service/timer, делает тестовый запуск перед включением
# таймера. Встроен целиком как есть, без переделки логики.
section "Автосмена обоев"
WALLPAPER_TMP="$(mktemp -d)"
WALLPAPER_INSTALLER="$WALLPAPER_TMP/install-wallpaper.sh"

cat > "$WALLPAPER_INSTALLER" <<'WALLPAPER_SCRIPT_EOF'
#!/usr/bin/env bash
#
# install-wallpaper.sh (v2, RSS-based)
# Устанавливает и включает автосмену обоев из r/wallpapers каждые N минут.
# Использует RSS-фид reddit (не требует авторизации/API-ключей).
#
set -euo pipefail

SUBREDDIT="${SUBREDDIT:-wallpapers}"
INTERVAL="${INTERVAL:-5min}"
KEEP="${KEEP:-30}"
BIN_DIR="$HOME/bin"
SYSTEMD_DIR="$HOME/.config/systemd/user"
SCRIPT_PATH="$BIN_DIR/wallpaper.py"

echo "==> Проверяю зависимости"
if ! command -v python3 &>/dev/null; then
    echo "!! python3 не найден. Установи: sudo pacman -S python"
    exit 1
fi

if ! command -v noctalia &>/dev/null; then
    echo "!! noctalia не найден в PATH (sudo pacman -S noctalia)."
    echo "   Обои применяются командой 'noctalia msg wallpaper-set' — нужен запущенный noctalia."
fi

echo "==> Создаю $BIN_DIR"
mkdir -p "$BIN_DIR"

echo "==> Пишу $SCRIPT_PATH"
cat > "$SCRIPT_PATH" <<'PYEOF'
#!/usr/bin/env python3
import html
import os
import random
import re
import subprocess
import sys
import time
import urllib.request

SUBREDDIT = "__SUBREDDIT__"
SAVE_DIR = os.path.expanduser("~/Pictures/reddit_wallpapers")
KEEP = __KEEP__
UA = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36")
RSS_URL = f"https://www.reddit.com/r/{SUBREDDIT}/.rss?limit=50"

ENTRY_RE = re.compile(r"<entry>.*?</entry>", re.DOTALL)
CONTENT_RE = re.compile(r'<content type="html">(.*?)</content>', re.DOTALL)
LINK_RE = re.compile(r'<a href="([^"]+)">\[link\]</a>')
IMG_EXT_RE = re.compile(r"\.(jpe?g|png)(\?|$)", re.IGNORECASE)


def fetch_rss() -> str:
    req = urllib.request.Request(RSS_URL, headers={"User-Agent": UA})
    with urllib.request.urlopen(req, timeout=15) as resp:
        return resp.read().decode("utf-8", errors="replace")


def extract_image_urls(rss_text: str) -> list[str]:
    urls = []
    for entry in ENTRY_RE.findall(rss_text):
        m = CONTENT_RE.search(entry)
        if not m:
            continue
        # контент внутри <content> экранирован дважды (XML + reddit-HTML),
        # поэтому unescape применяем дважды
        content_html = html.unescape(html.unescape(m.group(1)))
        for link_url in LINK_RE.findall(content_html):
            if IMG_EXT_RE.search(link_url):
                urls.append(link_url)
    return urls


def main() -> None:
    os.makedirs(SAVE_DIR, exist_ok=True)

    try:
        rss_text = fetch_rss()
    except Exception as e:
        print(f"Ошибка получения RSS: {e}", file=sys.stderr)
        sys.exit(1)

    urls = extract_image_urls(rss_text)
    if not urls:
        print("Не нашлось подходящих картинок в RSS", file=sys.stderr)
        sys.exit(1)

    url = random.choice(urls)
    ext = url.split("?", 1)[0].rsplit(".", 1)[-1]
    filename = os.path.join(SAVE_DIR, f"wallpaper_{int(time.time())}.{ext}")

    req = urllib.request.Request(url, headers={"User-Agent": UA})
    try:
        with urllib.request.urlopen(req, timeout=20) as resp:
            data = resp.read()
    except Exception as e:
        print(f"Ошибка скачивания {url}: {e}", file=sys.stderr)
        sys.exit(1)

    if len(data) < 10_000:
        print(f"Скачанный файл подозрительно мал ({len(data)} байт), пропускаем", file=sys.stderr)
        sys.exit(1)

    with open(filename, "wb") as f:
        f.write(data)

    if "--no-apply" in sys.argv:
        print(f"Скачано (без применения): {url} -> {filename}")
        return

    try:
        subprocess.run(["noctalia", "msg", "wallpaper-set", filename], check=True)
    except Exception as e:
        print(f"Ошибка установки обоев (запущен ли noctalia?): {e}", file=sys.stderr)
        sys.exit(1)

    print(f"Установлены обои: {url} -> {filename}")

    # чистим старые файлы, оставляем последние KEEP
    files = sorted(
        (os.path.join(SAVE_DIR, f) for f in os.listdir(SAVE_DIR)),
        key=os.path.getmtime,
        reverse=True,
    )
    for old in files[KEEP:]:
        try:
            os.remove(old)
        except OSError:
            pass


if __name__ == "__main__":
    main()
PYEOF

# подставляем параметры
sed -i "s/__SUBREDDIT__/${SUBREDDIT}/" "$SCRIPT_PATH"
sed -i "s/__KEEP__/${KEEP}/" "$SCRIPT_PATH"
chmod +x "$SCRIPT_PATH"

echo "==> Создаю systemd unit'ы в $SYSTEMD_DIR"
mkdir -p "$SYSTEMD_DIR"

cat > "$SYSTEMD_DIR/wallpaper.service" <<EOF
[Unit]
Description=Random reddit wallpaper (r/${SUBREDDIT})

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 ${SCRIPT_PATH}
EOF

cat > "$SYSTEMD_DIR/wallpaper.timer" <<EOF
[Unit]
Description=Меняет обои каждые ${INTERVAL}

[Timer]
OnBootSec=1min
OnUnitActiveSec=${INTERVAL}
Persistent=true

[Install]
WantedBy=timers.target
EOF

echo "==> Тестовый запуск: только скачивание (применение требует запущенный noctalia)"
if /usr/bin/python3 "$SCRIPT_PATH" --no-apply; then
    echo "    Тест прошёл успешно."
else
    echo "!! Тестовый запуск завершился с ошибкой, таймер НЕ включаю."
    echo "   Разберись с ошибкой выше и запусти установщик заново."
    exit 1
fi

echo "==> Включаю таймер"
systemctl --user daemon-reload
systemctl --user enable --now wallpaper.timer

echo
echo "Готово. Обои будут меняться каждые ${INTERVAL} из r/${SUBREDDIT}."
echo
echo "Полезные команды:"
echo "  systemctl --user status wallpaper.timer"
echo "  journalctl --user -u wallpaper.service -f"
echo "  systemctl --user start wallpaper.service   # сменить обои прямо сейчас"
echo "  systemctl --user disable --now wallpaper.timer   # выключить автосмену"
echo "  python3 ~/bin/wallpaper.py   # запустить вручную и увидеть подробный вывод"
WALLPAPER_SCRIPT_EOF
chmod +x "$WALLPAPER_INSTALLER"

log "Установка автосмены обоев (см. вывод ниже — тестовый запуск и настройка таймера)"
bash "$WALLPAPER_INSTALLER"
rm -rf "$WALLPAPER_TMP"

# ── Очистка кэша ─────────────────────────────────────────────────────────
section "Очистка"
printf "  %-42s" "Очистка кэша yay"
yay -Sc --noconfirm >/dev/null 2>&1 && ok || skip

# ── Итоги ────────────────────────────────────────────────────────────────
echo
echo -e "${BOLD}${CYAN}── Итог ──${NC}"
echo -e "  ${GREEN}Успешно: $OK_COUNT${NC}   ${YELLOW}Пропущено: $SKIPPED_COUNT${NC}   ${RED}Ошибок: ${#FAILED[@]}${NC}"

if ((${#FAILED[@]})); then
  echo
  echo -e "${RED}${BOLD}Шаги, завершившиеся с ошибкой:${NC}"
  printf '  \xe2\x9c\x98 %s\n' "${FAILED[@]}"
  echo -e "\n${DIM}Подробные логи сохранены в: $LOG_DIR${NC}"
  exit 1
else
  echo -e "\n${GREEN}${BOLD}Все операции завершены успешно.${NC}"
  echo -e "${YELLOW}⚠ Перезагрузитесь (reboot): SDDM с автовходом запустит сессию niri + noctalia.${NC}"
  echo -e "${YELLOW}⚠ Раскладка us/ru — Ctrl+Shift, сон — Ctrl+Alt+S, список биндов — Super+Shift+/.${NC}"
  echo -e "${YELLOW}⚠ Видеодрайвер (mesa/vulkan-*/nvidia + lib32-*) нужно поставить под вашу видеокарту.${NC}"
  exit 0
fi
