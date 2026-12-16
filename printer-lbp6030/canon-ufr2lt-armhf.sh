#!/bin/bash
# Canon UFRII LT (LBP6030/6030B/6030w) на 32-бітній Raspberry Pi OS (armhf) з 64-бітним ядром.
#
# Canon випускає драйвер лише для ARM64. Ядро Pi 3/4/5 запускає ARM64-програми напряму,
# тож скрипт:
#   1) створює в /opt/canon-arm64 мінімальну 64-бітну Debian bookworm (лише бібліотеки);
#   2) ставить туди пакет Canon разом з його залежностями;
#   3) копіює PPD і файли даних Canon у звичайну систему, щоб їх бачив 32-бітний CUPS;
#   4) копіює програми Canon у систему і через patchelf прописує в них 64-бітний
#      завантажувач і бібліотеки з /opt/canon-arm64;
#   5) додає принтер у CUPS з драйвером Canon.
#
# Запуск:     sudo bash canon-ufr2lt-armhf.sh [шлях до *_arm64.deb]
# Видалення:  sudo bash canon-ufr2lt-armhf.sh --uninstall
set -euo pipefail

ROOT=/opt/canon-arm64
LIST="$ROOT/.host-files"
SUITE=bookworm
MIRROR=http://deb.debian.org/debian

fetch() { curl -fsSL --retry 3 -o "$2" "$1" 2>/dev/null || wget -q -O "$2" "$1"; }
say() { printf '\n==> %s\n' "$*"; }
die() { printf '\nПОМИЛКА: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "запустіть через sudo: sudo bash $0"

# ---------- видалення ----------
if [ "${1:-}" = "--uninstall" ]; then
	say "Видаляю файли Canon із системи"
	if [ -f "$LIST" ]; then
		while IFS= read -r f; do
			if [ -f "$f" ] || [ -L "$f" ]; then rm -f -- "$f"; fi
		done < "$LIST"
	fi
	say "Видаляю $ROOT"
	for m in dev/pts dev proc sys; do umount "$ROOT/$m" 2>/dev/null || true; done
	rm -rf --one-file-system -- "$ROOT"
	systemctl restart cups || true
	echo "Готово. Принтер у CUPS залишився; видалити його: sudo lpadmin -x НАЗВА"
	exit 0
fi

# ---------- перевірки ----------
[ "$(uname -m)" = aarch64 ] || die "ядро не 64-бітне (uname -m = $(uname -m)). Потрібна Pi 3/4/5 з 64-бітним ядром."
HOSTARCH="$(dpkg --print-architecture)"
[ "$HOSTARCH" = armhf ] || echo "Увага: система $HOSTARCH, а не armhf. Якщо це arm64, просто встановіть .deb через apt."

USER_HOME="$(getent passwd "${SUDO_USER:-root}" | cut -d: -f6)"
DEB="${1:-}"
if [ -z "$DEB" ]; then
	DEB="$(find "$USER_HOME" -path '*ARM64*' -name 'cnrdrvcups-ufr2lt*_arm64.deb' 2>/dev/null | head -n1 || true)"
fi
if [ -z "$DEB" ]; then
	TGZ="$(find "$USER_HOME" -name 'linux-UFRIILT-drv-v5*.tar.gz' 2>/dev/null | head -n1 || true)"
	[ -n "$TGZ" ] || die "не знайдено ні *_arm64.deb, ні архіву linux-UFRIILT-drv-v5*.tar.gz у $USER_HOME"
	mkdir -p "$USER_HOME/canon" && tar -xzf "$TGZ" -C "$USER_HOME/canon"
	DEB="$(find "$USER_HOME/canon" -path '*ARM64*' -name '*_arm64.deb' | head -n1 || true)"
fi
[ -f "$DEB" ] || die "пакет ARM64 не знайдено"
DEB="$(readlink -f "$DEB")"
say "Пакет Canon: $DEB"

# ---------- інструменти ----------
say "Встановлюю cups, mmdebstrap, curl, gnupg і patchelf"
apt-get update
apt-get install -y cups mmdebstrap curl gnupg patchelf

# ---------- 64-бітне середовище ----------
cleanup() { for m in dev/pts dev proc sys; do umount "$ROOT/$m" 2>/dev/null || true; done; }
trap cleanup EXIT

if [ ! -x "$ROOT/usr/bin/apt-get" ]; then
	say "Створюю 64-бітне середовище в $ROOT (завантаження ~100 МБ, кілька хвилин)"
	rm -rf --one-file-system -- "$ROOT"
	# Ключі Debian: на різних системах лежать як .gpg, .pgp або .asc і в різних папках.
	KEYDIR="$(mktemp -d)"
	while IFS= read -r k; do
		case "$k" in
			*.pgp) cp "$k" "$KEYDIR/$(basename "$k" .pgp).gpg" ;;
			*) cp "$k" "$KEYDIR/" ;;
		esac
	done < <({ dpkg -L debian-archive-keyring 2>/dev/null || true; find /usr/share/keyrings /etc/apt/trusted.gpg.d -maxdepth 1 2>/dev/null || true; } \
		| grep -E '/debian-archive[^/]*\.(gpg|pgp|asc)$' | grep -v removed | sort -u | while IFS= read -r f; do [ -s "$f" ] && echo "$f"; done)
	if [ -z "$(ls -A "$KEYDIR")" ]; then
		# Raspbian підміняє debian-archive-keyring своїм пакетом, тож беремо ключі з сайту Debian (HTTPS).
		echo "Ключів Debian у системі немає, завантажую з ftp-master.debian.org"
		for k in archive-key-12 archive-key-12-security release-12 archive-key-11; do
			fetch "https://ftp-master.debian.org/keys/$k.asc" "$KEYDIR/$k.asc" || rm -f "$KEYDIR/$k.asc"
		done
	fi
	if [ -z "$(ls -A "$KEYDIR")" ]; then
		echo "Пробую пакет debian-archive-keyring з deb.debian.org"
		PKGS="$(mktemp)"
		if fetch "https://deb.debian.org/debian/dists/$SUITE/main/binary-all/Packages.gz" "$PKGS.gz"; then
			KF="$(gzip -dc "$PKGS.gz" | awk '/^Package: debian-archive-keyring$/{p=1} p&&/^Filename:/{print $2; exit}')"
			if [ -n "$KF" ] && fetch "https://deb.debian.org/debian/$KF" "$PKGS.deb"; then
				KX="$(mktemp -d)"; dpkg-deb -x "$PKGS.deb" "$KX"
				find "$KX" -name 'debian-archive-*.gpg' ! -name '*removed*' -exec cp {} "$KEYDIR/" \;
				find "$KX" -name 'debian-archive-*.pgp' ! -name '*removed*' | while IFS= read -r f; do cp "$f" "$KEYDIR/$(basename "$f" .pgp).gpg"; done
				rm -rf "$KX"
			fi
		fi
		rm -f "$PKGS" "$PKGS.gz" "$PKGS.deb"
	fi
	if [ -z "$(ls -A "$KEYDIR")" ]; then
		die "не вдалося отримати ключі Debian. Перевірте інтернет і надішліть фото цього екрана."
	fi
	# apt перевіряє підписи від імені користувача _apt: ключі мають бути доступні для читання,
	# а текстові .asc переводимо в двійкові .gpg.
	for k in "$KEYDIR"/*.asc; do
		[ -e "$k" ] || continue
		gpg --batch --yes --dearmor -o "${k%.asc}.gpg" "$k" && rm -f "$k"
	done
	chmod 755 "$KEYDIR"; chmod 644 "$KEYDIR"/*
	echo "Ключі Debian: $(ls "$KEYDIR" | paste -sd' ')"
	mmdebstrap --arch=arm64 --variant=apt \
		--keyring="$KEYDIR" \
		--include=ca-certificates,debian-archive-keyring,libcups2,libcupsimage2,libjbig0 \
		"$SUITE" "$ROOT" "$MIRROR"
fi

chmod 755 "$ROOT"
mount --bind /proc "$ROOT/proc"
mount --bind /sys "$ROOT/sys"
mount --bind /dev "$ROOT/dev"
mount --bind /dev/pts "$ROOT/dev/pts"
cp -L /etc/resolv.conf "$ROOT/etc/resolv.conf"

say "Ставлю пакет Canon у 64-бітне середовище"
cp "$DEB" "$ROOT/tmp/canon.deb"
# Спершу без графічного налаштувальника (GTK): фільтрам друку він не потрібен.
chroot "$ROOT" dpkg -i --force-depends /tmp/canon.deb || true
PKG="$(dpkg-deb -f "$DEB" Package)"
chroot "$ROOT" dpkg -s "$PKG" >/dev/null 2>&1 || die "пакет Canon не розпакувався в $ROOT"

LD="$(find "$ROOT/usr/lib" "$ROOT/lib" -name 'ld-linux-aarch64.so.1' -type f 2>/dev/null | head -n1 || true)"
[ -n "$LD" ] || die "не знайдено 64-бітний завантажувач ld-linux-aarch64.so.1 у $ROOT"

# ---------- файли Canon у систему ----------
say "Копіюю PPD і файли Canon у систему"
STAGE="$(mktemp -d)"
dpkg-deb -x "$DEB" "$STAGE"
: > "$LIST.new"
ELFS=()
LIBDIRS=()
CANONLIBS=()
SOFILES=()
while IFS= read -r -d '' src; do
	rel="${src#"$STAGE"}"
	dst="$rel"
	is_elf=0
	if [ -f "$src" ] && [ ! -L "$src" ] && [ "$(head -c4 "$src" | od -An -c | tr -d ' ')" = '177ELF' ]; then is_elf=1; fi
	case "$rel" in
		*.so|*.so.*) # 64-бітні бібліотеки лишаються в $ROOT
			LIBDIRS+=("$ROOT$(dirname "$rel")")
			if [ "$is_elf" = 1 ]; then CANONLIBS+=("$ROOT$rel"); fi
			SOFILES+=("$rel")
			continue ;;
	esac
	if [ "$is_elf" = 1 ]; then
		ELFS+=("$rel")
		continue
	fi
	# PPD, дані, налаштування: копіюємо, але не чіпаємо файли, які вже були в системі
	if [ -e "$dst" ] || [ -L "$dst" ]; then
		grep -qxF "$dst" "$LIST" 2>/dev/null || continue
	fi
	mkdir -p "$(dirname "$dst")"
	cp -a "$src" "$dst"
	echo "$dst" >> "$LIST.new"
done < <(find "$STAGE" \( -type f -o -type l \) -print0)

# ---------- програми Canon: 64-бітний завантажувач і бібліотеки прописуються в самі файли ----------
LIBPATH="$(printf '%s\n' "${LIBDIRS[@]}" "$ROOT/usr/lib/aarch64-linux-gnu" "$ROOT/lib/aarch64-linux-gnu" "$ROOT/usr/lib" | awk '!s[$0]++' | paste -sd:)"

missing_any=0
check_libs() {
	local out
	out="$("$LD" --library-path "$LIBPATH" --list "$ROOT$1" 2>&1 || true)"
	if grep -q 'not found' <<<"$out"; then
		echo "  $1: бракує:"; grep 'not found' <<<"$out" | sed 's/^/    /'
		return 1
	fi
}

say "Перевіряю бібліотеки (${#ELFS[@]} програм Canon)"
for rel in "${ELFS[@]}"; do
	check_libs "$rel" || missing_any=1
done

if [ "$missing_any" = 1 ]; then
	say "Доставляю бракуючі бібліотеки (може завантажити GTK, ~200 МБ)"
	chroot "$ROOT" apt-get update
	chroot "$ROOT" apt-get install -f -y --no-install-recommends
	missing_any=0
	for rel in "${ELFS[@]}"; do check_libs "$rel" || missing_any=1; done
fi

say "Налаштовую програми Canon (patchelf)"
# Програма запускається напряму, як звичайна: у файл прописано шлях до 64-бітного
# завантажувача та бібліотек у $ROOT. Тож /proc/self/exe і шляхи до допоміжних програм
# такі самі, як після звичайного встановлення.
for lib in "${CANONLIBS[@]}"; do
	patchelf --force-rpath --set-rpath "$LIBPATH" "$lib"
done
# Бібліотеки Canon також кладемо за їхніми звичними шляхами: програми Canon
# підвантажують модулі через dlopen за повним шляхом (/usr/lib/Canon/...).
for rel in "${SOFILES[@]}"; do
	if { [ -e "$rel" ] || [ -L "$rel" ]; } && ! grep -qxF "$rel" "$LIST" 2>/dev/null; then
		echo "  пропускаю $rel: такий файл уже є в системі"
		continue
	fi
	mkdir -p "$(dirname "$rel")"
	rm -f "$rel"
	cp -a "$ROOT$rel" "$rel"
	echo "$rel" >> "$LIST.new"
done
echo "  бібліотек Canon у системі: ${#SOFILES[@]}"
for rel in "${ELFS[@]}"; do
	if [ -e "$rel" ] && ! grep -qxF "$rel" "$LIST" 2>/dev/null && ! grep -q 'canon-arm64' "$rel" 2>/dev/null; then
		echo "  пропускаю $rel: такий файл уже є в системі"
		continue
	fi
	mkdir -p "$(dirname "$rel")"
	rm -f "$rel"
	cp "$ROOT$rel" "$rel"
	patchelf --set-interpreter "$LD" --force-rpath --set-rpath "$LIBPATH" "$rel"
	chmod 755 "$rel"
	if grep -q 'not found' <<<"$("$LD" --list "$rel" 2>&1 || true)"; then
		echo "  $rel: бракує бібліотек"; missing_any=1
	fi
	echo "$rel" >> "$LIST.new"
	echo "  $rel"
done

if [ -f "$LIST" ]; then cat "$LIST" >> "$LIST.new"; fi
sort -u "$LIST.new" > "$LIST"; rm -f "$LIST.new"
rm -rf "$STAGE"

[ "$missing_any" = 0 ] || echo "Увага: деяким програмам Canon досі бракує бібліотек (див. вище). Друк може не працювати."

# ---------- принтер ----------
say "Перезапускаю CUPS і додаю принтер"
cancel -a 2>/dev/null || true   # завислі тестові завдання
systemctl restart cups
sleep 3

PPD="$(lpinfo -m 2>/dev/null | grep -i canon | grep 6030 | head -n1 | cut -d' ' -f1 || true)"
[ -n "$PPD" ] || { lpinfo -m | grep -i canon || true; die "CUPS не бачить драйвер Canon для 6030"; }
echo "Драйвер: $PPD"

URI="$(lpinfo -v 2>/dev/null | grep -i 'usb://canon' | head -n1 | cut -d' ' -f2 || true)"
NAME="$(lpstat -v 2>/dev/null | grep -i 'usb://canon' | head -n1 | sed -E 's/^device for ([^:]+):.*/\1/' || true)"
NAME="${NAME:-LBP6030B}"

if [ -n "$URI" ]; then
	lpadmin -p "$NAME" -m "$PPD" -v "$URI" -E
else
	echo "Увага: принтер не видно по USB; перевірте кабель і живлення."
	lpstat -p "$NAME" >/dev/null 2>&1 || die "принтер не додано: немає USB-адреси"
	lpadmin -p "$NAME" -m "$PPD" -E
fi
lpadmin -d "$NAME"

say "Готово. Принтер: $NAME"
echo "Тест:      lp -d $NAME /etc/os-release"
echo "Якщо не друкує: lpstat -t; sudo journalctl -u cups -n 50 --no-pager"
