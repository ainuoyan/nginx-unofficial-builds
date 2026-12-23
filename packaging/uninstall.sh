#!/bin/bash -p
set -euo pipefail
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH
unset CDPATH ENV BASH_ENV
umask 022

operation=uninstall
script_path=${BASH_SOURCE[0]}
script_dir=$(dirname -- "$script_path")
pkg=$(cd -- "$script_dir" && pwd -P)

if [[ $EUID == 0 ]]; then
    _lang=en
    _args=("$@")
    for ((_i = 0; _i < ${#_args[@]}; _i++)); do
        if [[ ${_args[_i]} == --lang && $((_i + 1)) -lt ${#_args[@]} ]]; then
            _lang=${_args[_i + 1]}
        fi
    done
    _fail() { if [[ $_lang == zh ]]; then echo "$2" >&2; else echo "$1" >&2; fi; exit 1; }
    _check_trusted() {
        local p=$1 owner perms ls_out ls_mode
        [[ ! -L $p ]] || _fail "Unexpected symbolic link: $p" "路径为符号链接：$p"
        [[ -e $p ]] || _fail "Missing required path: $p" "缺少必要路径：$p"
        owner=$(stat -c %u -- "$p")
        perms=$(stat -c %a -- "$p")
        ls_out=$(LC_ALL=C ls -ld -- "$p")
        ls_mode=${ls_out%% *}
        [[ $owner == 0 && $((8#$perms & 022)) == 0 && $ls_mode != *+* ]] ||
            _fail "Untrusted staging path: $p" "暂存路径不可信：$p"
    }
    [[ ! -L $script_path ]] || _fail "Unexpected symbolic link: $script_path" "路径为符号链接：$script_path"
    [[ ! -L $script_dir ]] || _fail "Unexpected symbolic link: $script_dir" "路径为符号链接：$script_dir"
    _cur=$pkg
    while true; do
        _check_trusted "$_cur"
        [[ $_cur == / ]] && break
        _cur=$(dirname -- "$_cur")
    done
    _check_trusted "$script_path"
    _check_trusted "$pkg/deploy.bash"
    unset -f _fail _check_trusted
    unset _lang _args _i _cur
fi

source "$pkg/deploy.bash"
