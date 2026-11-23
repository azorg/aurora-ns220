#!/bin/sh
# File: "ns220-chroot-svc.sh"
#
# Постоянный Debian-chroot на NS220: монтирование rootfs и запуск сервисов
# внутри него (csshd на порту 222 и узел cnet node-ns220).
#
# Зачем отдельный скрипт: debian-chroot/debian-enter монтируют proc/sys/dev
# только на время сессии и размонтируют их при выходе. Сервисам (csshd,
# cnet) нужны постоянные /proc, /sys, /dev, /tmp — их держит этот скрипт.
# Пока стенд поднят, существует /run/ns220-svc.active; debian-chroot видит
# этот файл и не трогает монтирования (см. scripts/debian-chroot).
#
# Установка (на планшете):
#   sudo install -m0755 ns220-chroot-svc.sh /usr/local/bin/ns220-svc
#   sudo install -m0644 ns220-chroot.service /etc/systemd/system/
#   sudo systemctl daemon-reload && sudo systemctl enable --now ns220-chroot
#
# Использование:
#   ns220-svc mount|umount        — только монтирования (для отдельных юнитов
#                                   csshd-chroot/cnet-chroot)
#   ns220-svc start|stop|restart  — монтирования + оба сервиса внутри chroot
#   ns220-svc status

set -u

R=${NS220_CHROOT_ROOT:-/home/chroot/debian}
FLAG=/run/ns220-svc.active
INCHROOT=/opt/ns220

die() { echo "ns220-svc: $*" >&2; exit 1; }

# Точка монтирования — «раб» (slave): ни mount, ни umount внутри chroot не
# распространяются на хост (B049, doc/17 §17.14). Без этого bind-копия
# /dev/pts попадает в ту же peer-группу, что хостовый /dev/pts (shared:4), и
# остановка стенда снимала /dev/pts ХОСТА: процессы с pty остаются, а новых
# терминалов (ClearTERM) нет — "start pty: open /dev/pts/N: no such file".
make_slave() {
	[ -d "$1" ] || return 0
	mount --make-rprivate "$1" 2>/dev/null ||
		mount --make-rslave "$1" 2>/dev/null || true
}

# Хостовый /dev/pts обязан быть живым до запуска сервисов стенда. Восстановить
# devpts можно только пока на нём нет открытых pty, поэтому проверка — в начале
# mount_chroot (юнит стартует рано, до входа пользователя).
ensure_host_pts() {
	if ! grep -q " /dev/pts " /proc/self/mountinfo 2>/dev/null; then
		mkdir -p /dev/pts
		mount -t devpts devpts /dev/pts -o gid=5,mode=620 2>/dev/null &&
			echo "ns220-svc: /dev/pts восстановлен (devpts)" >&2 || true
	fi
}

mount_chroot() {
	[ -d "$R" ] || die "нет rootfs: $R"
	# /home в Aurora noexec — иначе внутри chroot ничего не запустится
	mount -o remount,exec /home 2>/dev/null || true
	# ВНИМАНИЕ: bind-монтировать rootfs на себя ради suid НЕЛЬЗЯ:
	# после этого ядро не может восстановить путь /proc/self/exe, и
	# csshd не может запустить privsep-worker
	# ("privsep executable: readlink /proc/self/exe: ENOENT").
	# Поэтому setuid-биты (/home смонтирован nosuid) в chroot не работают:
	# sudo/passwd внутри chroot не запускаются. root в chroot — отдельный
	# вход (`cssh -p 2222 root@...`), пароли — через `chpasswd`.
	ensure_host_pts
	for d in proc sys dev; do
		mkdir -p "$R/$d"
		if ! mountpoint -q "$R/$d" 2>/dev/null; then
			mount --bind "/$d" "$R/$d" && make_slave "$R/$d"
		fi
	done
	# dev/pts — отдельно и только после /dev: bind хостового devpts, чтобы
	# pty-номера были одни и те же на хосте и в chroot.
	if [ -d /dev/pts ]; then
		mkdir -p "$R/dev/pts"
		if ! mountpoint -q "$R/dev/pts" 2>/dev/null; then
			mount --bind /dev/pts "$R/dev/pts" && make_slave "$R/dev/pts"
		fi
	fi
	mkdir -p "$R/tmp"
	mountpoint -q "$R/tmp" 2>/dev/null ||
		mount -t tmpfs -o mode=1777 tmpfs "$R/tmp"
	# DNS в chroot: публичные резолверы. В Aurora /etc/resolv.conf — это
	# заглушка connman (nameserver ::1 и 127.0.0.1); из chroot она работает
	# нестабильно и отдаёт в первую очередь AAAA, хотя IPv6-аплинка у
	# планшета нет (IPv6 есть только в оверлее fd00::/16). Публичные
	# резолверы + gai.conf с приоритетом IPv4 решают обе проблемы.
	mkdir -p "$R/etc"
	cat > "$R/etc/resolv.conf" <<'RESOLV'
# cnet-стенд NS220 (Debian chroot): публичные DNS.
# Причина: в Aurora resolv.conf — заглушка connman (::1/127.0.0.1),
# из chroot она ненадёжна; IPv6-аплинка нет, IPv6 только в оверлее.
nameserver 8.8.8.8
nameserver 1.1.1.1
nameserver 9.9.9.9
RESOLV
	# Приоритет IPv4 в getaddrinfo (RFC 3484), иначе curl/apt/pi
	# пробуют недоступный AAAA и ждут таймаут.
	touch "$R/etc/gai.conf"
	grep -q '^precedence ::ffff:0:0/96' "$R/etc/gai.conf" 2>/dev/null ||
		printf 'precedence ::ffff:0:0/96  100\n' >> "$R/etc/gai.conf"
	# hostname -> 127.0.0.1 один раз (иначе sudo ругается
	# "unable to resolve host"): убрать прежние строки и добавить одну.
	if [ -n "${HOSTNAME:-}" ]; then
		grep -v "127.0.0.1[[:space:]]*${HOSTNAME}" "$R/etc/hosts" 2>/dev/null > "$R/etc/hosts.tmp" || true
		[ -s "$R/etc/hosts.tmp" ] && mv "$R/etc/hosts.tmp" "$R/etc/hosts"
		printf '127.0.0.1\t%s\n' "$HOSTNAME" >> "$R/etc/hosts"
	fi

	# Домашний каталог пользователя Aurora и медиа внутри chroot:
	#   /home/aurora  <- /home/user        (скриншоты, загрузки, документы...)
	#   /media/aurora <- /run/media/user   (SD-карта и другие медиа)
	bind_dir "${AURORA_HOME:-/home/user}" "$R/home/aurora"
	bind_dir "${AURORA_MEDIA:-/run/media/user}" "$R/media/aurora"
	[ -L "$R/root/aurora" ] || ln -sfn /home/aurora "$R/root/aurora" 2>/dev/null || true
	[ -L "$R/aurora" ] || ln -sfn /home/aurora "$R/aurora" 2>/dev/null || true
}

bind_dir() {  # $1 = каталог хоста, $2 = цель внутри chroot
	[ -d "$1" ] || return 0
	mkdir -p "$2"
	if ! mountpoint -q "$2" 2>/dev/null; then
		mount --bind "$1" "$2" && make_slave "$2"
	fi
}

umount_chroot() {
	for d in media/aurora home/aurora tmp dev/pts dev sys proc; do
		# снимать только то, что мы сами примонтировали
		[ -d "$R/$d" ] || continue
		while mountpoint -q "$R/$d" 2>/dev/null; do
			umount "$R/$d" 2>/dev/null || umount -l "$R/$d" 2>/dev/null || break
		done
	done
}

in_chroot() {
	# PATH у юнита узкий: chroot в Aurora — busybox-овский /usr/sbin/chroot,
	# без этого `ns220-svc status` падал с "chroot: not found".
	CHROOT_BIN=${CHROOT_BIN:-$(command -v chroot 2>/dev/null || echo /usr/sbin/chroot)}
	"$CHROOT_BIN" "$R" "$@"
}

case "${1:-}" in
mount)
	# Только смонтировать стенд (chroot + /home/aurora) и оставить флаг:
	# сервисы (csshd, cnet) запускают отдельные systemd-юниты
	# csshd-chroot.service/cnet-chroot.service.
	mount_chroot
	touch "$FLAG"
	echo "chroot mounted: $R (флаг $FLAG)"
	;;
umount)
	rm -f "$FLAG"
	umount_chroot
	echo "chroot unmounted: $R"
	;;
start)
	mount_chroot
	touch "$FLAG"
	in_chroot "$INCHROOT/start.sh" || die "ошибка запуска сервисов в chroot"
	;;
stop)
	[ -x "$R$INCHROOT/stop.sh" ] && in_chroot "$INCHROOT/stop.sh"
	rm -f "$FLAG"
	umount_chroot
	;;
restart)
	"$0" stop
	"$0" start
	;;
status)
	if [ -f "$FLAG" ]; then
		echo "chroot: mounted ($R)"
	else
		echo "chroot: not mounted by ns220-svc"
	fi
	[ -x "$R$INCHROOT/status.sh" ] && in_chroot "$INCHROOT/status.sh"
	;;
*)
	echo "usage: $0 mount|umount|start|stop|restart|status" >&2
	exit 2
	;;
esac
