#!/usr/bin/env bash
# Run only on a disposable GitHub-hosted Linux runner.
set -euxo pipefail
prefix=/usr/local/nginx
unit=/etc/systemd/system/nginx.service
[[ ! -e $prefix && ! -e $unit && ! -L $unit ]]
archive=$(realpath -- "$1")
tmp=$(mktemp -d)
stage=$(mktemp -d /root/nginx-deploy.XXXXXXXX)
vendor=$(systemctl show -p FragmentPath --value nginx.service)
moved_vendor=false
moved_init=false
cleanup() {
    if "$moved_init"; then mv "$tmp/vendor.init" /etc/init.d/nginx; fi
    if "$moved_vendor"; then
        mv "$tmp/vendor.service" "$vendor"
        systemctl daemon-reload
    fi
    rm -rf -- "$stage" "$tmp"
}
trap cleanup EXIT
if [[ -n $vendor ]]; then
    [[ $vendor == /usr/lib/systemd/system/nginx.service || $vendor == /lib/systemd/system/nginx.service ]]
    if systemctl is-active --quiet nginx.service; then exit 1; fi
    mv "$vendor" "$tmp/vendor.service"
    moved_vendor=true
    if [[ -f /etc/init.d/nginx ]]; then
        mv /etc/init.d/nginx "$tmp/vendor.init"
        moved_init=true
    fi
    systemctl daemon-reload
fi
tar -xf "$archive" -C "$stage" --no-same-owner
pkg_dir=("$stage"/nginx-*-linux-*)
cd "${pkg_dir[0]}"
reject() { if "$@"; then echo "unexpected success: $*" >&2; exit 1; fi; }

# Verify environment sanitization (BASH_ENV and PATH hijacking).
printf 'touch "%s/bashenv.ran"\n' "$tmp" > "$tmp/bashenv.sh"
mkdir -p "$tmp/hijack"
printf '#!/bin/sh\ntouch "%s/path.ran"\nexec /usr/bin/dirname "$@"\n' "$tmp" > "$tmp/hijack/dirname"
chmod 0755 "$tmp/hijack/dirname"
for script in install update uninstall; do
    BASH_ENV="$tmp/bashenv.sh" "./$script.sh" --help >/dev/null
    [[ ! -e $tmp/bashenv.ran ]]
    PATH="$tmp/hijack:/usr/bin:/bin" "./$script.sh" --help >/dev/null
    [[ ! -e $tmp/path.ran ]]
    "./$script.sh" --lang zh --help | grep -q '用法'
    reject "./$script.sh" --bad --lang zh 2>"$tmp/argument-error"
    grep -Fxq '未知选项：--bad' "$tmp/argument-error"
    "./$script.sh" --lang en --help | grep -q Usage
done

# Verify untrusted staging-tree rejection before sourcing deploy.bash or running sbin/nginx.
mkdir -p "$tmp/untrusted-parent"
tar -xf "$archive" -C "$tmp/untrusted-parent" --no-same-owner
untrusted_pkg=("$tmp/untrusted-parent"/nginx-*-linux-*)
printf 'touch "%s/sourced.ran"\n' "$tmp" > "${untrusted_pkg[0]}/deploy.bash"
for script in install update uninstall; do
    reject "${untrusted_pkg[0]}/$script.sh" --lang zh 2>"$tmp/staging-error"
    grep -Fq '暂存路径不可信' "$tmp/staging-error"
    [[ ! -e $tmp/sourced.ran ]]
done

mkdir -p "$stage/bad-mode" "$stage/bad-owner" "$stage/bad-link" "$stage/bad-bin"
cp -a "${pkg_dir[0]}/." "$stage/bad-mode/"
printf 'touch "%s/sourced.ran"\n' "$tmp" > "$stage/bad-mode/deploy.bash"
chmod 0777 "$stage/bad-mode"
reject "$stage/bad-mode/install.sh" --no-service
[[ ! -e $tmp/sourced.ran ]]

cp -a "${pkg_dir[0]}/." "$stage/bad-owner/"
printf 'touch "%s/sourced.ran"\n' "$tmp" > "$stage/bad-owner/deploy.bash"
chown 65534:65534 "$stage/bad-owner"
reject "$stage/bad-owner/install.sh" --no-service
[[ ! -e $tmp/sourced.ran ]]

cp -a "${pkg_dir[0]}/." "$stage/bad-link/"
rm -f "$stage/bad-link/deploy.bash"
ln -s "${pkg_dir[0]}/deploy.bash" "$stage/bad-link/deploy.bash"
reject "$stage/bad-link/install.sh" --no-service

cp -a "${pkg_dir[0]}/." "$stage/bad-bin/"
printf '#!/bin/sh\ntouch "%s/nginx.ran"\n' "$tmp" > "$stage/bad-bin/sbin/nginx"
chmod 0777 "$stage/bad-bin/sbin/nginx"
reject "$stage/bad-bin/install.sh" --no-service
[[ ! -e $tmp/nginx.ran ]]

# Use the distribution defaults, with a private test listener.
sed -i 's/listen       80;/listen       127.0.0.1:18880;/' conf/nginx.conf
sed -i '/^http {/a\    real_ip_header X-Forwarded-For;' conf/nginx.conf
(umask 0002 && ./install.sh --lang zh)
for installed in "$prefix" "$prefix/sbin" "$prefix/conf" "$prefix/conf/nginx.conf" "$prefix/html" "$prefix/logs" "$prefix/.unofficial-build"; do
    perms=$(stat -c %a "$installed")
    [[ $((8#$perms & 022)) == 0 ]]
done
systemctl is-enabled nginx.service
curl -fsS http://127.0.0.1:18880/ | grep -q 'Welcome to nginx'
systemctl reload nginx.service
echo preserved > "$prefix/html/site"
echo certificate-fixture > "$prefix/conf/site.crt"
sha256sum "$prefix"/{conf/nginx.conf,conf/site.crt,html/site} > "$tmp/keep"
oldpid=$(systemctl show -p MainPID --value nginx)
./update.sh
[[ $(systemctl show -p MainPID --value nginx) == "$oldpid" ]]
# ELF tolerates trailing bytes. Exercise a same-version/different-digest update.
printf '\0' >> sbin/nginx
echo 'invalid_directive;' >> "$prefix/conf/nginx.conf"
reject ./update.sh
[[ $(systemctl show -p MainPID --value nginx) == "$oldpid" ]]
sed -i '$d' "$prefix/conf/nginx.conf"
./update.sh --lang zh
cmp sbin/nginx "$prefix/sbin/nginx"
[[ $(systemctl show -p MainPID --value nginx) != "$oldpid" ]]
cp sbin/nginx "$tmp/good"
# Failure injection: validates successfully but cannot start as a service.
printf '#!/bin/sh\ncase "$1" in -v|-t) exit 0;; *) exit 1;; esac\n' > sbin/nginx
reject ./update.sh
cmp "$tmp/good" "$prefix/sbin/nginx"
curl -fsS http://127.0.0.1:18880/ >/dev/null
cp "$tmp/good" sbin/nginx
./uninstall.sh --lang zh
sha256sum -c "$tmp/keep"
[[ ! -e $unit && ! -e $prefix/sbin/nginx ]]
reject ./install.sh
# Inject an external unit to check conflict handling.
install -m 0644 nginx.service "$unit"
systemctl daemon-reload
reject ./install.sh --adopt
rm "$unit"
systemctl daemon-reload
./install.sh --adopt --no-start
systemctl is-enabled nginx.service
reject systemctl is-active --quiet nginx.service
./uninstall.sh
./install.sh --adopt --no-service
./update.sh
[[ ! -e $unit ]]
./uninstall.sh
sha256sum -c "$tmp/keep"
