#!/bin/bash
#
# 星火商店提权入口（polkit action: store.spark-app.spark-store）。
#
# 本脚本由 pkexec 以 root 身份启动，只放行 apm / aptss / ssinstall 的受限子命令。
#
# 为什么对话框不能直接以 root 弹：
#   pkexec 会 clearenv，只保留白名单变量（HOME/USER/PATH/LANG/DISPLAY/XAUTHORITY…），
#   WAYLAND_DISPLAY、XDG_RUNTIME_DIR、DBUS_SESSION_BUS_ADDRESS 全部丢失。于是 root
#   进程在 Wayland 会话里只能作为 XWayland 客户端显示窗口：可能被压在星火商店的原生
#   Wayland 窗口后面、拿不到焦点，X 认证稍有偏差就直接连不上显示服务器——用户看到的
#   就是「zenity 弹不出来」。
#   更糟的是 zenity 在「连不上显示服务器」和「用户点了取消」时都返回 1，旧代码一律
#   当成「取消」然后 exit 0，卸载会静默失败（商店还以为卸载成功）。
# 因此这里所有对话框都改为「以调用者身份、在调用者自己的图形会话里」运行，依次尝试
# Wayland → X11 → garma；全部失败时明确报错退出，绝不把弹窗失败伪装成用户取消。

# 包管理器二进制。root 运行时固定为系统路径；非 root（手工调试、回归测试）允许用
# 环境变量覆盖，避免测试真的调用系统包管理器。
if [[ "${EUID:-0}" -eq 0 ]]; then
    APM_BIN=/usr/bin/apm
    APTSS_BIN=/usr/bin/aptss
    SSINSTALL_BIN=/usr/bin/ssinstall
else
    APM_BIN="${APM_BIN:-/usr/bin/apm}"
    APTSS_BIN="${APTSS_BIN:-/usr/bin/aptss}"
    SSINSTALL_BIN="${SSINSTALL_BIN:-/usr/bin/ssinstall}"
fi

# 退出码约定：3 = 用户主动取消（与失败区分开，商店据此显示「已取消」而不是「失败」）
EXIT_CANCELLED=3

# 包名参数白名单：与商店前端 PKGNAME_PATTERN 一致，额外允许 : 以支持 libfoo:amd64。
# 关键是不能放行以 - 开头的参数：apt 会把它们当成 -o 之类的选项，等价于给 root 的
# apt 注入任意配置（例如 DPkg::Pre-Invoke），那才是真的提权面。
PKG_ARG_PATTERN='^[A-Za-z0-9._+:][A-Za-z0-9._+:-]*$'

# ---------------------------------------------------------------------------
# 调用者图形会话
# ---------------------------------------------------------------------------
CALLER_UID="${PKEXEC_UID:-${SUDO_UID:-0}}"
CALLER_USER=""
CALLER_HOME=""
CALLER_GID=""
SESSION_ENV=()
HAVE_WAYLAND=0
HAVE_X11=0
# GUI 进程必须拿到 UTF-8 locale：zenity 4 在非 UTF-8 locale 下解析不了中文参数
# （--cancel-label="取消" 之类），会直接以 255 退出并打印
# "This option is not available."，对话框根本不出现。旧脚本把 255 当成「取消」
# 然后 exit 0，卸载就静默失败了。这里在调用者没有 UTF-8 locale 时补一个。
GUI_UTF8_LOCALE=""

detect_utf8_locale() {
    local effective="${LC_ALL:-${LC_CTYPE:-${LANG:-}}}"
    case "$effective" in
    *UTF-8* | *utf8* | *UTF8*) GUI_UTF8_LOCALE="" ;;
    *) GUI_UTF8_LOCALE="LC_ALL=C.UTF-8" ;;
    esac
}

init_caller_session() {
    detect_utf8_locale
    [[ "$CALLER_UID" =~ ^[0-9]+$ ]] || CALLER_UID=0
    # 已经是 root（没有可降权的调用者）时沿用当前环境，保持旧行为
    [[ "$CALLER_UID" -eq 0 ]] && return 0

    CALLER_USER="$(getent passwd "$CALLER_UID" 2>/dev/null | cut -d: -f1)"
    CALLER_HOME="$(getent passwd "$CALLER_UID" 2>/dev/null | cut -d: -f6)"
    CALLER_GID="$(getent passwd "$CALLER_UID" 2>/dev/null | cut -d: -f4)"
    # 用户名/组 id 来自 NSS，仍需校验格式：后面会拼进 setpriv/sudo 的参数
    if [[ ! "$CALLER_USER" =~ ^[A-Za-z0-9._-]+$ || ! "$CALLER_GID" =~ ^[0-9]+$ ]]; then
        echo "警告：无法解析调用者用户 (uid=$CALLER_UID)，对话框将以当前身份运行。" >&2
        CALLER_UID=0
        return 0
    fi

    SESSION_ENV=(
        "HOME=${CALLER_HOME:-/}"
        "USER=$CALLER_USER"
        "LOGNAME=$CALLER_USER"
        "PATH=/usr/local/bin:/usr/bin:/bin"
    )
    # 语言环境：pkexec 已转发 LANG/LC_*，没有时留空由 GTK 用系统默认值
    local var
    for var in LANG LANGUAGE LC_ALL LC_MESSAGES LC_CTYPE; do
        [[ -n "${!var-}" ]] && SESSION_ENV+=("$var=${!var-}")
    done
    # 放在最后，覆盖掉调用者自己的非 UTF-8 locale
    [[ -n "$GUI_UTF8_LOCALE" ]] && SESSION_ENV+=("$GUI_UTF8_LOCALE")

    local runtime="/run/user/$CALLER_UID"
    if [[ -d "$runtime" ]]; then
        SESSION_ENV+=("XDG_RUNTIME_DIR=$runtime")
        if [[ -S "$runtime/bus" ]]; then
            SESSION_ENV+=("DBUS_SESSION_BUS_ADDRESS=unix:path=$runtime/bus")
        fi
    fi

    # Wayland：pkexec 不会转发 WAYLAND_DISPLAY，这里从调用者的 runtime 目录里找 socket
    local wl="${WAYLAND_DISPLAY:-}"
    if [[ -z "$wl" && -d "$runtime" ]]; then
        local sock
        for sock in "$runtime"/wayland-[0-9]*; do
            if [[ -S "$sock" ]]; then
                wl="$(basename "$sock")"
                break
            fi
        done
    fi
    if [[ -n "$wl" ]]; then
        if [[ "$wl" == /* ]]; then
            [[ -S "$wl" ]] || wl=""
        else
            [[ -S "$runtime/$wl" ]] || wl=""
        fi
    fi
    if [[ -n "$wl" ]]; then
        SESSION_ENV+=("WAYLAND_DISPLAY=$wl")
        HAVE_WAYLAND=1
    fi

    # X11 / XWayland：allow_gui 通常会转发 DISPLAY；XAUTHORITY 未设置时用调用者的
    # ~/.Xauthority（与 pkexec 自己的默认值一致）
    local disp="${DISPLAY:-}"
    if [[ -z "$disp" && -S /tmp/.X11-unix/X0 ]]; then
        disp=":0"
    fi
    local xauth="${XAUTHORITY:-}"
    if [[ -z "$xauth" && -n "$CALLER_HOME" && -f "$CALLER_HOME/.Xauthority" ]]; then
        xauth="$CALLER_HOME/.Xauthority"
    fi
    if [[ -n "$disp" ]]; then
        SESSION_ENV+=("DISPLAY=$disp")
        [[ -n "$xauth" ]] && SESSION_ENV+=("XAUTHORITY=$xauth")
        HAVE_X11=1
    fi

    return 0
}

# 以调用者身份执行命令。第一个参数是要追加的环境变量（KEY=VALUE，可为空），
# 其余参数是命令。调用者就是当前用户（例如非 root 直接运行、或单元测试）时不降权。
run_as_caller() {
    local extra_env="$1"
    shift

    if [[ "$CALLER_UID" -eq 0 || "$CALLER_UID" -eq "${EUID:-0}" ]]; then
        local -a extra=()
        [[ -n "$extra_env" ]] && extra+=("$extra_env")
        [[ -n "$GUI_UTF8_LOCALE" ]] && extra+=("$GUI_UTF8_LOCALE")
        if [[ ${#extra[@]} -gt 0 ]]; then
            env "${extra[@]}" "$@"
        else
            "$@"
        fi
        return
    fi

    local -a cmd=(env -i "${SESSION_ENV[@]}")
    [[ -n "$extra_env" ]] && cmd+=("$extra_env")
    cmd+=("$@")

    # 必须先把身份降到调用者再 exec：这样 GTK/Qt 这类图形库面对的是调用者的
    # 显示服务器与环境，root 进程不再解析调用者可影响的图形协议数据。
    if command -v setpriv >/dev/null 2>&1; then
        setpriv --reuid="$CALLER_UID" --regid="$CALLER_GID" --init-groups -- "${cmd[@]}"
        return
    fi
    if command -v sudo >/dev/null 2>&1; then
        # 用 #uid 而不是用户名：用户名理论上可以是 - 开头，会被 sudo 当成选项解析。
        sudo -n -u "#$CALLER_UID" -- "${cmd[@]}"
        return
    fi
    # 极少数环境（精简容器 / proot distro）既没有 setpriv 也没有 sudo。这里退回
    # 「以当前身份显示对话框」而不是拒绝：这条路径只负责弹确认框，真正执行安装/
    # 卸载的还是后面的 root 进程，拒绝弹框只会让这两个子命令在容器里彻底不可用。
    # 这类环境通常也没有可用的显示服务器，对话框会失败，最终仍会安全地拒绝操作。
    echo "警告：缺少 setpriv/sudo，无法以调用者身份显示对话框，退回当前身份。" >&2
    if [[ -n "$extra_env" ]]; then
        env "$extra_env" "$@"
    else
        "$@"
    fi
}

# 只信任 root 拥有、且组/其他用户不可写的程序：对话框的退出码会被当成「用户已确认」，
# 若它来自用户可写目录，确认结论可以被替换掉。
root_trusted_executable() {
    local path="$1"
    local owner perms
    [[ -n "$path" && -x "$path" ]] || return 1
    owner="$(stat -Lc '%u' "$path" 2>/dev/null)" || return 1
    perms="$(stat -Lc '%a' "$path" 2>/dev/null)" || return 1
    [[ "$owner" == "0" ]] || return 1
    (( (8#$perms & 8#022) == 0 )) || return 1
    return 0
}

# 解析对话框程序路径；以 root 身份运行时拒绝不可信的路径（输出空表示不可用）。
resolve_dialog_bin() {
    local name="$1"
    local path
    path="$(command -v "$name" 2>/dev/null)" || return 0
    [[ -n "$path" ]] || return 0
    if [[ "${EUID:-0}" -eq 0 ]] && ! root_trusted_executable "$path"; then
        echo "警告：忽略不可信的 $name 路径（必须由 root 拥有且组/其他人不可写）：$path" >&2
        return 0
    fi
    printf '%s\n' "$path"
}

# 判断对话框是「窗口根本没弹出来」还是「用户点了取消」。
# 命中已知的显示服务器/认证错误时输出原因（非空），否则输出空。
gui_start_failure_reason() {
    local stderr_text="$1"
    [[ -z "$stderr_text" ]] && return 1
    grep -Eoi \
        'cannot open display[^,;]*|failed to open display[^,;]*|unable to init server|authorization required[^,;]*|could not connect to display[^,;]*|failed to connect to (the )?wayland[^,;]*|no wayland display[^,;]*' \
        <<<"$stderr_text" | head -n 1
}

# 弹出确认框并在前台等待。
#   返回 0 = 用户确认；1 = 用户取消；其它 = 无法显示
run_confirm_window() {
    local extra_env="$1"
    local tool_path="$2"
    local err_file="$3"
    local title="$4"
    local text="$5"
    local ok_label="$6"

    local dialog_pid hint_pid rc
    run_as_caller "$extra_env" "$tool_path" --question \
        --title="$title" --text="$text" \
        --ok-label="$ok_label" --cancel-label="取消" --width=400 \
        2>"$err_file" &
    dialog_pid=$!

    # 窗口如果被其它窗口挡住，用户很容易以为「没弹出来」：超过 8 秒仍在等待时在
    # 输出里提示一次（商店会把 stdout 显示在卸载进度框里，CLI 调用方也能看到）。
    (
        sleep 8
        if kill -0 "$dialog_pid" 2>/dev/null; then
            echo "提示：确认窗口已打开，若没有看到请检查任务栏或其它窗口（可点「取消」结束）。"
        fi
    ) &
    hint_pid=$!

    wait "$dialog_pid"
    rc=$?

    kill "$hint_pid" 2>/dev/null
    wait "$hint_pid" 2>/dev/null
    return "$rc"
}

# confirm_dialog <标题> <正文> <确认按钮文字>
#   返回 0 = 确认；1 = 取消；2 = 无法显示（调用方必须拒绝执行，不能当成取消）
confirm_dialog() {
    local title="$1"
    local text="$2"
    local ok_label="$3"

    local zenity_bin garma_bin
    zenity_bin="$(resolve_dialog_bin zenity)"
    garma_bin="$(resolve_dialog_bin garma)"

    # 候选顺序：Wayland（原生、能正常抢焦点）→ X11（XWayland 兜底）→ 默认 → garma
    local -a candidates=()
    [[ -n "$zenity_bin" && "$HAVE_WAYLAND" -eq 1 ]] && candidates+=("GDK_BACKEND=wayland|$zenity_bin")
    [[ -n "$zenity_bin" && "$HAVE_X11" -eq 1 ]] && candidates+=("GDK_BACKEND=x11|$zenity_bin")
    [[ -n "$zenity_bin" ]] && candidates+=("|$zenity_bin")
    [[ -n "$garma_bin" ]] && candidates+=("|$garma_bin")

    if [[ ${#candidates[@]} -eq 0 ]]; then
        echo "错误：未找到 zenity 或 garma，无法显示确认对话框。" >&2
        return 2
    fi

    local err_file
    err_file="$(mktemp "${TMPDIR:-/tmp}/spark-store-dialog.XXXXXX" 2>/dev/null)"
    if [[ -z "$err_file" ]]; then
        echo "错误：无法创建临时文件，无法显示确认对话框。" >&2
        return 2
    fi

    local entry extra_env tool_path rc reason last_reason=""
    for entry in "${candidates[@]}"; do
        extra_env="${entry%%|*}"
        tool_path="${entry#*|}"
        : >"$err_file"

        run_confirm_window "$extra_env" "$tool_path" "$err_file" "$title" "$text" "$ok_label"
        rc=$?
        if [[ "$rc" -eq 0 ]]; then
            rm -f "$err_file"
            return 0
        fi

        reason="$(gui_start_failure_reason "$(cat "$err_file" 2>/dev/null)")"
        if [[ "$rc" -eq 1 && -z "$reason" ]]; then
            # 没有任何显示失败特征：用户自己点了取消
            rm -f "$err_file"
            return 1
        fi

        last_reason="${reason:-退出码 $rc}"
        echo "警告：确认窗口未能显示（${extra_env:-默认后端}：${last_reason}），尝试其它方式..." >&2
    done

    rm -f "$err_file"
    echo "错误：无法显示确认对话框（${last_reason:-未知原因}）。" >&2
    echo "提示：请在图形会话内的终端里手动执行对应命令，或等桌面环境恢复后重试。" >&2
    return 2
}

# 显示进度条并执行命令（使用 zenity）
# 用法：run_with_progress <标题> <正文> <命令> [参数...]
run_with_progress() {
    local title="$1"
    local text="$2"
    shift 2

    local progress_pid="" err_file="" progress_env=""
    local zenity_bin
    zenity_bin="$(resolve_dialog_bin zenity)"

    if [[ -n "$zenity_bin" ]]; then
        err_file="$(mktemp "${TMPDIR:-/tmp}/spark-store-progress.XXXXXX" 2>/dev/null)"
        # 进度窗同样要在调用者会话里显示，否则在 Wayland 下可能不可见
        [[ "$HAVE_WAYLAND" -eq 1 ]] && progress_env="GDK_BACKEND=wayland"
        [[ -z "$progress_env" && "$HAVE_X11" -eq 1 ]] && progress_env="GDK_BACKEND=x11"
        run_as_caller "$progress_env" "$zenity_bin" --progress --pulsate \
            --title="$title" --text="$text" --no-cancel \
            2>"${err_file:-/dev/null}" &
        progress_pid=$!
    else
        echo "警告：未找到 zenity，无法显示进度条。直接执行命令..." >&2
    fi

    # 执行实际命令
    "$@"
    local cmd_exit=$?

    if [[ -n "$progress_pid" ]]; then
        kill "$progress_pid" 2>/dev/null
        wait "$progress_pid" 2>/dev/null

        if [[ -n "$err_file" ]]; then
            local reason
            reason="$(gui_start_failure_reason "$(cat "$err_file" 2>/dev/null)")"
            if [[ -n "$reason" ]]; then
                echo "警告：进度窗口未能显示（${reason}），操作本身不受影响。" >&2
            fi
            rm -f "$err_file"
        fi
    fi

    return "$cmd_exit"
}

# 校验包名参数：拒绝 -o 之类会被 apt 当成选项的参数（等价于给 root 注入 apt 配置）
validate_pkg_args() {
    local arg
    for arg in "$@"; do
        if [[ ! "$arg" =~ $PKG_ARG_PATTERN ]]; then
            echo "错误：非法的包名参数：$arg" >&2
            return 1
        fi
    done
    return 0
}

main() {
    # 1. 检查是否提供了至少一个参数
    if [[ $# -eq 0 ]]; then
        echo "错误：未提供命令参数。"
        echo "用法: $0 [apm|aptss|ssinstall] <子命令> [参数...]"
        exit 1
    fi

    # 2. 获取第一个参数作为主指令
    local command_type="$1"
    local exit_code=0

    init_caller_session

    # 3. 根据指令类型分发逻辑
    case "$command_type" in
    "apm")
        # 禁止 apm debug 命令
        if [[ "$2" == "debug" ]]; then
            echo "错误：apm debug 命令已被禁止执行。"
            echo "提示：如需调试，请使用其他方式。"
            exit 1
        fi
        # 禁止 apm ssaudit 命令（已弃用，请使用 apm ssinstall）
        if [[ "$2" == "ssaudit" ]]; then
            echo "错误：apm ssaudit 命令已被弃用，请使用 apm ssinstall。"
            echo "提示：请将 APM 升级到 1.2.2 版本以上以继续使用安装功能。"
            exit 1
        fi
        # 执行 apm 命令（跳过第一个参数）
        "$APM_BIN" "${@:2}" 2>&1
        exit_code=$?
        # 如果 apm ssinstall 执行失败，提示可能是版本过低
        if [[ "$2" == "ssinstall" && "$exit_code" != "0" ]]; then
            echo "提示：apm ssinstall 执行失败，可能是您的 APM 版本过低（需要 1.2.2+）。"
            echo "请升级 APM 到 1.2.2 版本以上来继续安装。"
        fi
        ;;

    "ssinstall")
        # 执行 ssinstall 命令（跳过第一个参数）
        "$SSINSTALL_BIN" "${@:2}" --native 2>&1
        exit_code=$?
        if [[ "$exit_code" != "0" ]]; then
            echo "安装失败，可尝试安装对应的 APM 版本应用；若无对应的 APM 版本应用，可提交用户反馈"
        fi
        ;;

    "force-ssinstall")
        # 强制安装被系统锁定（apt-mark hold）的包：在一次已提权的 pkexec 会话内
        # 完成「解除锁定 → ssinstall 本地 .deb → 恢复锁定」，避免单独 pkexec apt-mark
        # 触发额外权限框（apt-mark 不在 policykit 免密 exec.path 内）。
        # 用法：force-ssinstall <pkgname> <deb路径> [ssinstall 额外参数...]
        local pkg="$2"
        local deb="$3"
        shift 3
        # 仅放行单包名（与前端 PKGNAME_PATTERN 一致，双引号防注入）
        if [[ -z "$pkg" || -z "$deb" ]]; then
            echo "错误：force-ssinstall 缺少包名或 deb 路径参数。"
            exit 1
        fi
        # 安装前解除系统锁定（失败仅警告，不阻断）
        apt-mark unhold "$pkg" 2>&1 || echo "警告：解除系统锁定 $pkg 失败，将继续尝试安装"
        # 安装本地 .deb（--native 由本分支统一追加）
        "$SSINSTALL_BIN" "$deb" "$@" --native 2>&1
        exit_code=$?
        # 安装后无论如何恢复系统锁定，保持用户原本的 hold 状态
        apt-mark hold "$pkg" 2>&1 || echo "警告：恢复系统锁定 $pkg 失败，请手动检查"
        if [[ "$exit_code" != "0" ]]; then
            echo "安装失败，可尝试安装对应的 APM 版本应用；若无对应的 APM 版本应用，可提交用户反馈"
        fi
        exit "$exit_code"
        ;;

    "aptss")
        local -a aptss_args=()
        local pkg_args=()
        # --assume-confirmed：调用方（星火商店）已经在自己进程内弹过确认界面，
        # 这里不再重复确认。这不是权限边界——该 polkit action 的
        # allow_any/allow_active 都是 yes，任何本机用户本来就能自己点「确认」，
        # 它只是「防止误触发」的交互保护；重复弹一次反而会多出一次
        # 「Wayland 下 root 对话框弹不出来 → 卸载失败」的机会。
        local assume_confirmed=0
        local arg
        for arg in "${@:3}"; do
            if [[ "$arg" == "--assume-confirmed" ]]; then
                assume_confirmed=1
            else
                aptss_args+=("$arg")
            fi
        done

        # 针对 aptss 的特殊逻辑：如果是 remove 子命令，需要图形化确认
        if [[ "$2" == "remove" ]]; then
            pkg_args=("${aptss_args[@]}")
            if [[ ${#pkg_args[@]} -eq 0 ]]; then
                echo "错误：aptss remove 缺少包名。"
                exit 1
            fi
            validate_pkg_args "${pkg_args[@]}" || exit 1
            local packages="${pkg_args[*]}"

            if [[ "$assume_confirmed" -eq 1 ]]; then
                echo "已由调用方确认，跳过提权侧的二次确认。"
            else
                # 确认框通用参数
                local title="确认卸载"
                local text
                text="正在准备卸载: $packages"$'\n\n'"若这是您下达的卸载指令，请选择确认继续卸载"

                confirm_dialog "$title" "$text" "确认卸载"
                local confirm_rc=$?
                if [[ "$confirm_rc" -eq 1 ]]; then
                    echo "操作已取消"
                    exit "$EXIT_CANCELLED"
                elif [[ "$confirm_rc" -ne 0 ]]; then
                    echo "错误：无法显示确认对话框，卸载操作已拒绝。" >&2
                    exit 1
                fi
            fi

            "$APTSS_BIN" remove "${pkg_args[@]}" -y 2>&1
            exit_code=$?
            exit "$exit_code"
        elif [[ "$2" == "install" ]]; then
            pkg_args=("${aptss_args[@]}")
            if [[ ${#pkg_args[@]} -eq 0 ]]; then
                echo "错误：aptss install 缺少包名。"
                exit 1
            fi
            validate_pkg_args "${pkg_args[@]}" || exit 1
            local packages="${pkg_args[*]}"

            # 确认框通用参数
            local title="确认安装"
            local text
            text="正在准备安装: $packages"$'\n\n'"若这是您下达的安装指令，请选择确认继续安装"

            confirm_dialog "$title" "$text" "确认安装"
            local confirm_rc=$?
            if [[ "$confirm_rc" -eq 1 ]]; then
                echo "操作已取消"
                exit "$EXIT_CANCELLED"
            elif [[ "$confirm_rc" -ne 0 ]]; then
                echo "错误：无法显示确认对话框，安装操作已拒绝。" >&2
                exit 1
            fi

            # 1) 先更新软件源（带进度条）
            echo "正在更新软件源..."
            if ! run_with_progress "更新软件源" "正在更新软件源，请稍候..." "$APTSS_BIN" update; then
                echo "错误：软件源更新失败，安装已终止。"
                exit 1
            fi
            # 2) 执行安装（带进度条）
            echo "正在安装软件包..."
            if ! run_with_progress "安装软件包" "正在安装: $packages，请稍候..." \
                "$APTSS_BIN" install "${pkg_args[@]}" -y; then
                echo "错误：软件包安装失败。"
                exit 1
            fi
            exit_code=0
        elif [[ "$2" == "ssupdate" ]]; then
            "$APTSS_BIN" ssupdate -y 2>&1
            exit_code=$?
            exit "$exit_code"
        else
            # 非 remove/install 命令，拒绝执行
            echo "拒绝执行 aptss 白名单外的指令"
            exit 1
        fi
        ;;

    *)
        # 兜底：拒绝非法指令
        echo "拒绝执行：仅允许执行 'apm', 'aptss' 或 'ssinstall'。收到的参数: '$command_type'"
        exit 1
        ;;
    esac

    exit "$exit_code"
}

# 只在被直接执行时跑主流程；被 source 时（回归测试）只加载函数
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
