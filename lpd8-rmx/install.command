#!/bin/bash
# Встановлює мапінг AKAI LPD8 → RMX-1000 у VirtualDJ на Маку.
# Двічі клацни цей файл у Finder (або запусти в Терміналі: ./install.command).
set -euo pipefail
cd "$(dirname "$0")"

if pgrep -xq VirtualDJ; then
  echo "⚠️  Закрий VirtualDJ і запусти ще раз (він перезаписує налаштування при виході)."
  read -r -p "Натисни Enter, щоб вийти..." _ || true
  exit 1
fi

# VirtualDJ 2021+ тримає дані тут; старі версії — у ~/Documents/VirtualDJ.
CANDIDATES=("$HOME/Library/Application Support/VirtualDJ" "$HOME/Documents/VirtualDJ")
TARGETS=()
for d in "${CANDIDATES[@]}"; do
  [ -d "$d" ] && TARGETS+=("$d")
done
if [ ${#TARGETS[@]} -eq 0 ]; then
  echo "Не знайшов папку VirtualDJ. Спершу встанови й хоч раз запусти VirtualDJ."
  read -r -p "Натисни Enter, щоб вийти..." _ || true
  exit 1
fi

for d in "${TARGETS[@]}"; do
  mkdir -p "$d/Devices" "$d/Mappers"
  for f in VirtualDJ/Devices/*.xml; do
    dst="$d/Devices/$(basename "$f")"
    [ -f "$dst" ] && cp "$dst" "$dst.bak"
    cp "$f" "$dst"
  done
  for f in VirtualDJ/Mappers/*.xml; do
    dst="$d/Mappers/$(basename "$f")"
    [ -f "$dst" ] && cp "$dst" "$dst.bak"
    cp "$f" "$dst"
  done
  echo "✅ Встановлено в: $d"
done

echo
echo "Підключені MIDI-пристрої (шукаємо LPD8 і SC LIVE 4):"
system_profiler SPUSBDataType 2>/dev/null | grep -Ei "lpd8|sc live|denon|akai" | sed 's/^ */  • /' || true
echo
echo "Далі: відкрий VirtualDJ → Settings → CONTROLLERS, вибери LPD8 і мапінг «AKAI LPD8 RMX»."
echo "Шпаргалка по кнопках: CHEATSHEET.md"
read -r -p "Натисни Enter, щоб закрити..." _ || true
