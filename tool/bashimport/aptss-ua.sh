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

    local self owner version
    self="${1:-${BASH_SOURCE[1]:-${BASH_SOURCE[0]:-$0}}}"
    self="$(readlink -f -- "$self" 2>/dev/null || printf '%s' "$self")"

    if command -v dpkg-query >/dev/null 2>&1; then
        owner="$(dpkg-query -S "$self" 2>/dev/null | head -n 1 | cut -d: -f1)"
        case "$owner" in
            aptss | spark-store)
                version="$(dpkg-query -W -f='${Version}' "$owner" 2>/dev/null || true)"
                if [ -n "$version" ]; then
                    case "$owner" in
                        aptss) printf 'aptss/%s' "$version" ;;
                        spark-store) printf 'Spark-Store/%s' "$version" ;;
                    esac
                    return 0
                fi
                ;;
        esac
    fi

    # 源码直跑 / 非 Debian 环境；调用方可用 APTSS_USER_AGENT 覆盖。
    printf 'aptss/unknown'
}
