# =============================================================================
# spark-apm-compat.sh —— 星火商店对 APM 的兼容查询层
#
# 优先使用 `apm cli ...` 的 JSON 接口；APM 版本较旧、没有 cli 接口、jq 不可用
# 或单条命令失败时，自动降级到旧的人类可读输出解析/旧目录扫描。
# 设置 SPARK_APM_DISABLE_CLI=1 可强制降级（用于测试）。
# =============================================================================

spark_apm_cli_ready() {
    if [ "${SPARK_APM_DISABLE_CLI:-0}" = "1" ]; then
        return 1
    fi
    case "${_SPARK_APM_CLI_READY:-}" in
        1) return 0 ;;
        0) return 1 ;;
    esac
    if command -v apm >/dev/null 2>&1 &&
        command -v jq >/dev/null 2>&1 &&
        apm cli capabilities >/dev/null 2>&1; then
        _SPARK_APM_CLI_READY=1
        return 0
    fi
    _SPARK_APM_CLI_READY=0
    return 1
}

_spark_apm_cli_list_json() {
    local mode="$1" json=""
    spark_apm_cli_ready || return 1
    case "$mode" in
        installed) json="$(apm cli list --installed 2>/dev/null)" || return 1 ;;
        upgradable) json="$(apm cli list --upgradable 2>/dev/null)" || return 1 ;;
        manual) json="$(apm cli list --manual-installed 2>/dev/null)" || return 1 ;;
        all) json="$(apm cli list --all 2>/dev/null)" || return 1 ;;
        *) return 1 ;;
    esac
    [ -n "$json" ] || return 1
    printf '%s' "$json" |
        jq -e '.schema == 1 and (.packages | type == "array")' >/dev/null 2>&1 || return 1
    printf '%s' "$json"
}

spark_apm_installed_names() {
    local json=""
    if spark_apm_cli_ready &&
        json="$(_spark_apm_cli_list_json installed 2>/dev/null)" && [ -n "$json" ]; then
        printf '%s' "$json" |
            jq -r '.packages[] | select(.installed == true) | .name' | sort -u
        return 0
    fi
    command -v apm >/dev/null 2>&1 || return 0
    apm list --installed 2>/dev/null |
        sed 's/\x1b\[[0-9;]*m//g' |
        grep -vE "^Listing|^$|^\[INFO\]|^警告" |
        grep "/" |
        awk '{split($1,a,"/"); if (a[1] != "") print a[1]}' |
        sort -u
}

spark_apm_is_installed() { # package
    local pkg="$1" json=""
    if spark_apm_cli_ready &&
        json="$(_spark_apm_cli_list_json installed 2>/dev/null)" && [ -n "$json" ]; then
        printf '%s' "$json" |
            jq -e --arg p "$pkg" '.packages[]? | select(.name == $p and .installed == true)' \
                >/dev/null 2>&1
        return $?
    fi
    command -v apm >/dev/null 2>&1 || return 1
    apm list --installed 2>/dev/null |
        sed 's/\x1b\[[0-9;]*m//g' |
        cut -d/ -f1 |
        grep -Fxq -- "$pkg"
}

spark_apm_installed_records() {
    local json=""
    if spark_apm_cli_ready &&
        json="$(_spark_apm_cli_list_json installed 2>/dev/null)" && [ -n "$json" ]; then
        printf '%s' "$json" |
            jq -r '.packages[] | select(.installed == true) |
                [ .name,
                  (.installed_version // ""),
                  (.architecture // ""),
                  ("installed"
                   + (if .automatic then ",automatic" else "" end)
                   + (if .local then ",local" else "" end))
                ] | @tsv' |
            sort
        return 0
    fi
    command -v apm >/dev/null 2>&1 || return 0
    apm list --installed 2>/dev/null |
        sed 's/\x1b\[[0-9;]*m//g' |
        grep -vE "^Listing|^$|^\[INFO\]|^警告" |
        grep "/" |
        awk '{
            pkg = $1
            sub(/\/.*/, "", pkg)
            version = $2
            sub(/,.*/, "", version)
            arch = $3
            flags = $0
            sub(/^.*\[/, "", flags)
            sub(/\].*$/, "", flags)
            printf "%s\t%s\t%s\t%s\n", pkg, version, arch, flags
        }' | sort
}

spark_apm_upgradable_tsv() {
    local json="" output line pkg_name pkg_new_ver pkg_cur_ver
    if spark_apm_cli_ready &&
        json="$(_spark_apm_cli_list_json upgradable 2>/dev/null)" && [ -n "$json" ]; then
        printf '%s' "$json" |
            jq -r '.packages[] | select(.upgradable == true) |
                "\(.name) \(.candidate_version // "") \(.installed_version // "")"'
        return 0
    fi
    command -v apm >/dev/null 2>&1 || return 0
    output="$(env LANGUAGE=en_US apm list --upgradable 2>/dev/null | awk 'NR>1')"
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        pkg_name="${line%%/*}"
        pkg_new_ver="$(printf '%s\n' "$line" | awk '{print $2}')"
        pkg_cur_ver="$(printf '%s\n' "$line" |
            sed -n 's/.*\[\(upgradable from\|from\):[[:space:]]*\([^]]*\)\].*/\2/p')"
        if [ -n "$pkg_name" ] && [ -n "$pkg_new_ver" ] && [ -n "$pkg_cur_ver" ]; then
            printf '%s %s %s\n' "$pkg_name" "$pkg_new_ver" "$pkg_cur_ver"
        fi
    done <<< "$output"
}

spark_apm_show_summary() { # package -> version<TAB>arch<TAB>description
    local pkg="$1" json="" info version arch description
    if spark_apm_cli_ready &&
        json="$(apm cli show "$pkg" 2>/dev/null)" && [ -n "$json" ] &&
        printf '%s' "$json" |
            jq -e --arg p "$pkg" '.schema == 1 and (.packages | type == "array") and
                ([.packages[]? | select(.name == $p)] | length > 0)' >/dev/null 2>&1; then
        printf '%s' "$json" |
            jq -r --arg p "$pkg" '.packages[] | select(.name == $p) |
                [ (.installed_version // .version // ""),
                  (.architecture // ""),
                  ((.description // "") | gsub("\n"; " ") | gsub("\t"; " "))
                ] | @tsv'
        return 0
    fi
    command -v apm >/dev/null 2>&1 || return 0
    info="$(apm show "$pkg" 2>/dev/null)"
    version="$(printf '%s\n' "$info" | grep '^Version:' | head -n1 | cut -d: -f2- | xargs)"
    arch="$(printf '%s\n' "$info" | grep '^Architecture:' | head -n1 | cut -d: -f2- | xargs)"
    description="$(printf '%s\n' "$info" | grep '^Description:' | head -n1 | cut -d: -f2- | xargs)"
    printf '%s\t%s\t%s\n' "$version" "$arch" "$description"
}

spark_apm_desktop_entries() { # package -> file<TAB>name<TAB>icon
    local pkg="$1" json="" root dir f name icon
    if spark_apm_cli_ready &&
        json="$(apm cli entries "$pkg" 2>/dev/null)" && [ -n "$json" ] &&
        printf '%s' "$json" |
            jq -e --arg p "$pkg" '.schema == 1 and (.packages | type == "array") and
                ([.packages[]? | select(.package == $p)] | length > 0)' >/dev/null 2>&1; then
        printf '%s' "$json" |
            jq -r --arg p "$pkg" '.packages[] | select(.package == $p) |
                .applications[]? |
                select((.no_display // false) != true and (.hidden // false) != true) |
                [ .file, (.name // ""), (.icon // "") ] | @tsv'
        return 0
    fi
    for root in /var/lib/apm /var/lib/apm/apm/files/ace-env/var/lib/apm; do
        dir="$root/$pkg/entries/applications"
        [ -d "$dir" ] || continue
        while IFS= read -r f; do
            grep -qi '^NoDisplay=true' "$f" 2>/dev/null && continue
            grep -qi '^Hidden=true' "$f" 2>/dev/null && continue
            name="$(grep -m1 '^Name=' "$f" 2>/dev/null | cut -d= -f2-)"
            icon="$(grep -m1 '^Icon=' "$f" 2>/dev/null | cut -d= -f2-)"
            printf '%s\t%s\t%s\n' "$f" "$name" "$icon"
        done < <(find "$dir" -maxdepth 1 -type f -name '*.desktop' 2>/dev/null | sort)
        return 0
    done
    return 0
}
