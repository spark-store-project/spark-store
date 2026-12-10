#!/bin/bash
#
# 回归测试：extras/shell-caller.sh 的确认对话框与参数处理。
#
# 覆盖的场景（都是「Wayland 下卸载失败」问题里踩过的坑）：
#   1. 正常确认后执行卸载
#   2. 用户取消 → 退出码 3（不再伪装成成功）
#   3. 对话框弹不出来 → 退出码 1，且绝不能执行卸载
#   4. 商店已确认时跳过提权侧二次确认（--assume-confirmed 不透传给 aptss）
#   5. 首选后端失败时回退到下一个后端
#   6. 缺包名 / 白名单外指令被拒绝
#
# 用法：bash tests/shell-caller.test.sh
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/extras/shell-caller.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

pass=0
fail=0

check() { # check <描述> <期望> <实际>
    if [[ "$2" == "$3" ]]; then
        pass=$((pass + 1))
        printf '  ok   %s\n' "$1"
    else
        fail=$((fail + 1))
        printf '  FAIL %s\n       期望: [%s]\n       实际: [%s]\n' "$1" "$2" "$3"
    fi
}

mkdir -p "$WORK/bin"

# 假对话框工具：按 DIALOG_MODE 决定行为，并记录每次调用使用的后端。
# zenity 与 garma 都替换掉，避免回退到本机真实 GUI 工具后卡住等用户点击。
make_fake_dialog() {
    cat >"$WORK/bin/$1" <<'EOF'
#!/bin/bash
printf '%s\n' "${GDK_BACKEND:-default}" >>"${DIALOG_BACKEND_LOG:-/dev/null}"
[[ -n "${DIALOG_ENV_LOG:-}" ]] && printf 'LC_ALL=%s\n' "${LC_ALL:-none}" >>"$DIALOG_ENV_LOG"
case "${DIALOG_MODE:-ok}" in
ok) exit 0 ;;
cancel) exit 1 ;;
nodisplay)
    echo "cannot open display: " >&2
    exit 1
    ;;
firstfail)
    n=$(( $(cat "${DIALOG_COUNTER:?}" 2>/dev/null || echo 0) + 1 ))
    echo "$n" >"$DIALOG_COUNTER"
    if [[ "$n" -eq 1 ]]; then
        echo "Gtk-WARNING **: cannot open display: " >&2
        exit 1
    fi
    exit 0
    ;;
*)
    exit 1
    ;;
esac
EOF
    chmod +x "$WORK/bin/$1"
}

make_fake_dialog zenity
make_fake_dialog garma

# 假 ssinstall / apm：用于证明安装路径完全不经过对话框
cat >"$WORK/bin/ssinstall" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >"${SSINSTALL_LOG:?}"
exit "${SSINSTALL_RC:-0}"
EOF
cat >"$WORK/bin/apm" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >"${APM_LOG:?}"
exit "${APM_RC:-0}"
EOF
chmod +x "$WORK/bin/ssinstall" "$WORK/bin/apm"

# 假 aptss：把收到的参数写进 APTSS_LOG，便于断言
cat >"$WORK/bin/aptss" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >"${APTSS_LOG:?}"
exit "${APTSS_RC:-0}"
EOF
chmod +x "$WORK/bin/aptss"

APTSS_LOG="$WORK/aptss.log"
export APTSS_LOG

# run_main [ENV=VAL ...] -- <main 参数...>
# 在子 shell 里加载脚本并执行 main，超时 20 秒防止真实弹窗把测试挂死。
run_main() {
    local -a envs=()
    while [[ "$1" != "--" ]]; do
        envs+=("$1")
        shift
    done
    shift

    (
        export PATH="$WORK/bin:$PATH"
        export APTSS_BIN="$WORK/bin/aptss"
        # 让脚本按「调用者=当前用户」初始化图形会话信息
        export PKEXEC_UID="$(id -u)"
        local kv
        for kv in "${envs[@]}"; do export "$kv"; done
        timeout 20 bash -c 'source "$1"; shift; main "$@"' _ "$SCRIPT" "$@"
    ) >"$WORK/out.log" 2>"$WORK/err.log"
}

# main_case <描述> <期望退出码> <期望 aptss 参数> [ENV=VAL ...] -- <main 参数...>
main_case() {
    local desc="$1" expected_rc="$2" expected_args="$3"
    shift 3

    rm -f "$APTSS_LOG"
    local rc=0
    run_main "$@" || rc=$?
    [[ "$rc" -eq 124 ]] && desc="$desc（超时：可能弹出了真实窗口）"

    check "$desc（退出码）" "$expected_rc" "$rc"
    check "$desc（aptss 参数）" "$expected_args" "$(cat "$APTSS_LOG" 2>/dev/null)"
}

echo "== shell-caller 回归测试 =="

main_case "确认后执行卸载" 0 "remove foo -y" DIALOG_MODE=ok -- aptss remove foo
main_case "用户取消" 3 "" DIALOG_MODE=cancel -- aptss remove foo
main_case "弹窗失败必须拒绝执行" 1 "" DIALOG_MODE=nodisplay -- aptss remove foo
main_case "商店已确认时跳过二次确认" 0 "remove foo -y" \
    DIALOG_MODE=nodisplay -- aptss remove foo --assume-confirmed
main_case "首选后端失败后回退" 0 "remove foo -y" \
    DIALOG_MODE=firstfail DIALOG_COUNTER="$WORK/counter" -- aptss remove foo
main_case "缺少包名" 1 "" DIALOG_MODE=ok -- aptss remove
main_case "拒绝白名单外指令" 1 "" DIALOG_MODE=ok -- evil cmd

# 确认「弹窗失败」时有可读的错误信息，而不是静默的「操作已取消」
run_main DIALOG_MODE=nodisplay -- aptss remove foo || true
check "弹窗失败时不输出「操作已取消」" "0" "$(grep -c '操作已取消' "$WORK/out.log")"
gui_error_lines="$(grep -c '无法显示确认对话框' "$WORK/err.log")"
check "弹窗失败时给出明确错误" "yes" "$([[ "${gui_error_lines:-0}" -ge 1 ]] && echo yes)"

# 没有 UTF-8 locale 时 zenity 4 会拒绝中文参数并以 255 退出（对话框根本不出现），
# 脚本必须给 GUI 子进程补一个 UTF-8 locale
rm -f "$WORK/locale.log"
run_main DIALOG_MODE=ok DIALOG_ENV_LOG="$WORK/locale.log" LANG= LC_ALL= LC_CTYPE= -- \
    aptss remove foo || true
check "无 locale 时给 GUI 注入 C.UTF-8" "1" "$(grep -c 'LC_ALL=C.UTF-8' "$WORK/locale.log")"

rm -f "$WORK/locale-root.log"
run_main DIALOG_MODE=ok DIALOG_ENV_LOG="$WORK/locale-root.log" PKEXEC_UID= LANG= LC_ALL= \
    LC_CTYPE= -- aptss remove foo || true
check "root 直接运行时同样注入 C.UTF-8" "1" \
    "$(grep -c 'LC_ALL=C.UTF-8' "$WORK/locale-root.log")"

# 安装路径（商店实际使用的 ssinstall / apm ssinstall）不弹任何对话框、也不降权：
# 降权只作用在「显示确认/进度窗口」的进程上，包管理器始终由 root 执行。
rm -f "$WORK/dialog.calls" "$WORK/ssinstall.log" "$WORK/apm.log"
run_main DIALOG_MODE=ok DIALOG_BACKEND_LOG="$WORK/dialog.calls" \
    SSINSTALL_BIN="$WORK/bin/ssinstall" SSINSTALL_LOG="$WORK/ssinstall.log" -- \
    ssinstall /tmp/foo.deb || true
check "ssinstall 参数原样透传" "/tmp/foo.deb --native" "$(cat "$WORK/ssinstall.log" 2>/dev/null)"
check "ssinstall 不弹对话框" "0" "$(cat "$WORK/dialog.calls" 2>/dev/null | wc -l)"

run_main DIALOG_MODE=ok DIALOG_BACKEND_LOG="$WORK/dialog.calls" \
    APM_BIN="$WORK/bin/apm" APM_LOG="$WORK/apm.log" -- apm ssinstall /tmp/foo.deb || true
check "apm ssinstall 参数原样透传" "ssinstall /tmp/foo.deb" "$(cat "$WORK/apm.log" 2>/dev/null)"
check "apm ssinstall 不弹对话框" "0" "$(cat "$WORK/dialog.calls" 2>/dev/null | wc -l)"

# ---- 安全加固 ----
# 对话框程序必须由 root 拥有且组/其他人不可写，否则退出码（=「用户已确认」）可被伪造
pred() {
    (
        export PATH="$WORK/bin:$PATH"
        # shellcheck disable=SC1090
        source "$SCRIPT"
        "$@"
    ) >/dev/null 2>&1
    echo $?
}

if [[ -x /usr/bin/zenity ]]; then
    check "可信判定：root 拥有的 /usr/bin/zenity" "0" "$(pred root_trusted_executable /usr/bin/zenity)"
fi
printf '#!/bin/sh\n' >"$WORK/user-owned"
chmod 755 "$WORK/user-owned"
check "可信判定：普通用户拥有的程序" "1" "$(pred root_trusted_executable "$WORK/user-owned")"
printf '#!/bin/sh\n' >"$WORK/world-writable"
chmod 777 "$WORK/world-writable"
check "可信判定：其他人可写的程序" "1" "$(pred root_trusted_executable "$WORK/world-writable")"

# 包名白名单：-o 之类会被 apt 当成选项，等价于给 root 注入 apt 配置
main_case "拒绝给 apt 注入选项" 1 "" DIALOG_MODE=ok -- \
    aptss remove -o --assume-confirmed
main_case "拒绝把 apt 配置当包名" 1 "" DIALOG_MODE=ok -- \
    aptss remove "Dpkg::Pre-Invoke::=id" --assume-confirmed
main_case "允许带架构后缀的包名" 0 "remove libfoo:amd64 -y" DIALOG_MODE=ok -- \
    aptss remove libfoo:amd64 --assume-confirmed

# 商店已确认路径不应再调用任何对话框工具
rm -f "$WORK/dialog.calls"
run_main DIALOG_MODE=ok DIALOG_BACKEND_LOG="$WORK/dialog.calls" -- \
    aptss remove foo --assume-confirmed || true
check "商店已确认时不弹对话框" "0" "$(cat "$WORK/dialog.calls" 2>/dev/null | wc -l)"

echo
if [[ "$fail" -ne 0 ]]; then
    echo "失败：$fail 项，通过：$pass 项"
    echo "--- 最后一次标准输出 ---"
    tail -n 20 "$WORK/out.log" 2>/dev/null
    echo "--- 最后一次标准错误 ---"
    tail -n 20 "$WORK/err.log" 2>/dev/null
    exit 1
fi
echo "全部通过：$pass 项"
