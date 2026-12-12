#!/bin/bash
# aptss 的项目级 User-Agent。
#
# spark-store 和 aptss 是互斥包，脚本可能由其中一个包安装：
#   - aptss 包：aptss/<aptss 版本>
#   - spark-store 包：Spark-Store/<spark-store 版本>
# 不能假定 aptss 包一定存在，所以按“脚本所属的包”取版本。

aptss_user_agent() {
    if [ -n "${APTSS_USER_AGENT:-}" ]; then
        printf '%s' "$APTSS_USER_AGENT"
        return 0
    fi

    local self owner version p

    self="${1:-${BASH_SOURCE[1]:-${BASH_SOURCE[0]:-$0}}}"
    self="$(readlink -f -- "$self" 2>/dev/null || printf '%s' "$self")"

    # 1) 按文件归属判断。dpkg-query -S 可能因为同路径被多个包登记而给出多行，
    #    这里只接受 aptss / spark-store 这两个候选，避免取到无关的包。
    if command -v dpkg-query >/dev/null 2>&1; then
        owner="$(dpkg-query -S "$self" 2>/dev/null | cut -d: -f1 \
            | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' \
            | grep -x -e aptss -e spark-store | head -n 1)"
    fi

    # 2) 归属查不到（源码直跑、ACE 容器、非 Debian 系）时，退化为"哪个包装着就用哪个"。
    #    两个包互斥，所以结果依然唯一。
    if [ -z "$owner" ] && command -v dpkg-query >/dev/null 2>&1; then
        for p in spark-store aptss; do
            if dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'install ok installed'; then
                owner="$p"
                break
            fi
        done
    fi

    if [ -n "$owner" ]; then
        version="$(dpkg-query -W -f='${Version}' "$owner" 2>/dev/null || true)"
        if [ -n "$version" ]; then
            case "$owner" in
                aptss) printf 'aptss/%s' "$version" ;;
                spark-store) printf 'Spark-Store/%s' "$version" ;;
            esac
            return 0
        fi
    fi

    # 源码直跑 / 非 Debian 环境；调用方可用 APTSS_USER_AGENT 覆盖。
    printf 'aptss/unknown'
}
