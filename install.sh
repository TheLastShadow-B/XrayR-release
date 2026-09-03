#!/bin/bash
#
# XrayR 一键安装 / 升级脚本 (TheLastShadow-B fork)
# 支持：Debian 12 (Bookworm) / 13 (Trixie)，x86_64
# 详细设计：docs/brainstorms/2026-04-24-install-script-refresh-requirements.md
#           docs/brainstorms/2026-09-04-stepwise-progress-ui-requirements.md

set -euo pipefail

red='\033[0;31m'
green='\033[0;32m'
yellow='\033[0;33m'
dim='\033[2m'
plain='\033[0m'

# ==== ui block · 与 XrayR.sh 中的同名代码块保持同步 ====
#
# 分步进度 UI：每步左侧一个转圈动画，结束后就地替换为 ✔ / ✘ / ·。
#
# 用法：
#   run_step "下载 XrayR" download_release      # 常规：成功打勾，失败打叉并吐日志
#   step_start "启动服务"; ...; step_ok "已运行" # 需要自定义收尾时手动分解
#
# 约定：
#   * 被 run_step 调用的函数，其 stdout/stderr 全部进 $STEP_LOG，屏幕上只留一行状态。
#   * 成功行右侧的备注：函数内设置 STEP_NOTE，或调用 step_ok "备注"。
#   * UI 自身的输出走 fd 3（ui_init 里 dup 自 stdout），因此不受命令重定向影响 ——
#     即使 die() 在 run_step 内部触发，✘ 那一行也会打在屏幕上而不是掉进日志里。
#   * 备注列用终端的 CHA 转义（\033[NG）对齐，由终端计算列宽，不需要自己算中文宽度；
#     代价是步骤标签的显示宽度必须小于 UI_NOTE_COL，否则备注会盖住标签尾部。

STEP_LOG=""
STEP_NOTE=""
UI_TTY=0
UI_ACTIVE=0
UI_PID=""
UI_MSG=""
UI_T0=0
UI_LOG_MARK=0
UI_NOTE_COL=26
UI_FRAMES=""
UI_OK=""
UI_FAIL=""
UI_SKIP=""
UI_RULE=""

# ui_init [日志路径]
ui_init() {
    exec 3>&1

    if [[ -t 1 && -z "${XRAYR_UI_PLAIN:-}" ]]; then
        UI_TTY=1
    else
        red=''; green=''; yellow=''; dim=''; plain=''
    fi

    if [[ "$(locale charmap 2>/dev/null)" == "UTF-8" && -z "${XRAYR_UI_ASCII:-}" ]]; then
        UI_FRAMES='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
        UI_OK='✔'; UI_FAIL='✘'; UI_SKIP='·'
        UI_RULE='────────────────────────────────────────'
    else
        UI_FRAMES='|/-\'
        UI_OK='+'; UI_FAIL='x'; UI_SKIP='-'
        UI_RULE='----------------------------------------'
    fi

    # 日志落在 /var/log（root 拥有，规避 /tmp 的符号链接攻击）；不可用时退回 mktemp
    local f="${1:-/var/log/xrayr.log}"
    if [[ -d /var/log && ! -L /var/log && ! -L "$f" ]] && { [[ ! -e "$f" ]] || [[ -f "$f" ]]; } \
        && : >>"$f" 2>/dev/null; then
        STEP_LOG="$f"
    else
        STEP_LOG=$(mktemp -t xrayr-log.XXXXXX)
    fi

    # 超过 1 MB 就截断，避免反复升级把日志养大
    if [[ -f "$STEP_LOG" ]] && [[ $(wc -c <"$STEP_LOG") -gt 1048576 ]]; then
        : >"$STEP_LOG"
    fi
    printf '\n===== %s · %s =====\n' "$(date '+%F %T')" "${0##*/}" >>"$STEP_LOG"
    return 0
}

# 恢复终端状态；注册到 EXIT / INT 上，保证异常退出不会留下隐藏的光标和活着的转圈进程
ui_cleanup() {
    if [[ -n "$UI_PID" ]]; then
        kill "$UI_PID" 2>/dev/null || true
        UI_PID=""
        if [[ $UI_TTY -eq 1 ]]; then
            printf '\r\033[K' >&3
        fi
    fi
    if [[ $UI_TTY -eq 1 ]]; then
        printf '\033[?25h' >&3
    fi
    return 0
}

_ui_spin() {
    local i=0 n=${#UI_FRAMES}
    while :; do
        printf '\r\033[K%b%s%b %s' "$yellow" "${UI_FRAMES:i % n:1}" "$plain" "$UI_MSG" >&3
        i=$(( i + 1 ))
        sleep 0.08
    done
}

_ui_stop() {
    if [[ -n "$UI_PID" ]]; then
        kill "$UI_PID" 2>/dev/null || true
        wait "$UI_PID" 2>/dev/null || true
        UI_PID=""
    fi
    if [[ $UI_TTY -eq 1 ]]; then
        printf '\r\033[K\033[?25h' >&3
    fi
    return 0
}

step_start() {
    UI_MSG="$1"
    UI_ACTIVE=1
    UI_T0=$SECONDS
    STEP_NOTE=""
    printf '\n### %s\n' "$UI_MSG" >>"$STEP_LOG"
    UI_LOG_MARK=$(( $(wc -c <"$STEP_LOG" 2>/dev/null || echo 0) ))
    if [[ $UI_TTY -eq 1 ]]; then
        printf '\033[?25l' >&3
        _ui_spin &
        UI_PID=$!
    else
        printf -- '-> %s\n' "$UI_MSG" >&3
    fi
    return 0
}

step_ok() {
    local note="${1:-$STEP_NOTE}"
    local secs=$(( SECONDS - UI_T0 ))
    _ui_stop
    UI_ACTIVE=0
    if [[ $UI_TTY -eq 1 ]]; then
        printf '%b%s%b %s\033[%dG%b%s%b\n' \
            "$green" "$UI_OK" "$plain" "$UI_MSG" "$UI_NOTE_COL" "$dim" "$note" "$plain" >&3
    else
        printf -- '[ok] %s (%ss)%s\n' "$UI_MSG" "$secs" "${note:+  $note}" >&3
    fi
    return 0
}

step_skip() {
    local note="${1:-已跳过}"
    _ui_stop
    UI_ACTIVE=0
    if [[ $UI_TTY -eq 1 ]]; then
        printf '%b%s %s\033[%dG%s%b\n' \
            "$dim" "$UI_SKIP" "$UI_MSG" "$UI_NOTE_COL" "$note" "$plain" >&3
    else
        printf -- '[--] %s  %s\n' "$UI_MSG" "$note" >&3
    fi
    return 0
}

step_fail() {
    local code="${1:-}"
    _ui_stop
    UI_ACTIVE=0
    if [[ $UI_TTY -eq 1 ]]; then
        printf '%b%s%b %s\033[%dG%b%s%b\n' \
            "$red" "$UI_FAIL" "$plain" "$UI_MSG" "$UI_NOTE_COL" \
            "$red" "失败${code:+ (exit ${code})}" "$plain" >&3
    else
        printf -- '[!!] %s 失败%s\n' "$UI_MSG" "${code:+ (exit ${code})}" >&3
    fi
    _ui_dump_log
    return 0
}

# 只打印当前步骤写入的那一段日志（UI_LOG_MARK 之后），最多 40 行
_ui_dump_log() {
    local body
    [[ -s "$STEP_LOG" ]] || return 0
    body=$(tail -c "+$(( UI_LOG_MARK + 1 ))" "$STEP_LOG" 2>/dev/null | tail -n 40)
    [[ -n "$body" ]] || return 0
    {
        printf '\n%b  %s 日志尾部 %s%b\n' "$dim" "${UI_RULE:0:8}" "${UI_RULE:0:22}" "$plain"
        printf '%s\n' "$body" | sed 's/^/  /'
        printf '%b  %s%b\n' "$dim" "$UI_RULE" "$plain"
        printf '%b  完整日志: %s%b\n\n' "$dim" "$STEP_LOG" "$plain"
    } >&3
    return 0
}

# run_step [-n 成功备注] "标签" 命令 [参数...]
# -n 用于 systemctl 这类无法自己设置 STEP_NOTE 的外部命令；函数内设的 STEP_NOTE 优先。
run_step() {
    local note=""
    if [[ "${1:-}" == "-n" ]]; then
        note="$2"; shift 2
    fi
    local msg="$1"; shift
    local rc=0
    step_start "$msg"
    "$@" >>"$STEP_LOG" 2>&1 || rc=$?
    if [[ $rc -eq 0 ]]; then
        step_ok "${STEP_NOTE:-$note}"
    else
        step_fail "$rc"
    fi
    return $rc
}

ui_title() {
    printf '\n%b%s%b\n\n' "$green" "$1" "$plain" >&3
}

ui_line() {
    printf '%s\n' "$1" >&3
}

ui_done() {
    printf '\n%b%s %s%b\n\n' "$green" "$UI_OK" "$1" "$plain" >&3
}

ui_warn() {
    printf '%b%s%b\n' "$yellow" "$1" "$plain" >&3
}
# ==== /ui block ====

# ---------- helpers ----------

die() {
    # 步骤内触发时先把该步标红并吐日志；UI 走 fd 3，不会被 run_step 的重定向吞掉
    if [[ $UI_ACTIVE -eq 1 ]]; then
        printf '错误：%s\n' "$*" >>"$STEP_LOG"
        step_fail
    else
        echo -e "${red}错误：${plain} $*" >&2
    fi
    exit 1
}

warn() {
    echo -e "${yellow}警告：${plain} $*" >&2
}

info() {
    echo -e "${green}$*${plain}"
}

# ---------- staging + ERR trap (R3) ----------

STAGING=""
MGMT_TMP=""
cleanup() {
    ui_cleanup
    if [[ -n "$STAGING" && -d "$STAGING" ]]; then
        rm -rf "$STAGING"
    fi
    if [[ -n "$MGMT_TMP" && -f "$MGMT_TMP" ]]; then
        rm -f "$MGMT_TMP"
    fi
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT

# ---------- R1: root + OS check ----------
#
# 这几项在 UI 初始化之前跑：它们是"直接劝退"型错误，需要原样打印多行说明，
# 塞进转圈步骤里反而看不清。

[[ $EUID -ne 0 ]] && die "必须使用 root 用户运行此脚本"

[[ -r /etc/os-release ]] || die "无法读取 /etc/os-release（需要 Debian 12 或 13）"
# shellcheck disable=SC1091
. /etc/os-release
if [[ "${ID:-}" != "debian" ]] || ! [[ "${VERSION_ID:-}" =~ ^(12|12\.[0-9]+|13|13\.[0-9]+)$ ]]; then
    cat >&2 <<EOF
${red}错误：${plain} 本脚本仅支持 Debian 12 (Bookworm) 或 13 (Trixie)，检测到 ID=${ID:-unknown} VERSION_ID=${VERSION_ID:-unknown}。
${red}Error:${plain} This installer supports Debian 12 / 13 only. Detected ID=${ID:-unknown} VERSION_ID=${VERSION_ID:-unknown}.

其他系统请使用旧版 release tag:
For other systems, pick an older release tag:
  https://github.com/TheLastShadow-B/XrayR-release/releases
EOF
    exit 1
fi

# ---------- R2: arch check ----------

arch=$(uname -m)
case "$arch" in
    x86_64|amd64) ARCH_SLUG="linux-64" ;;
    *) die "本脚本仅支持 x86_64 / amd64 架构，检测到: ${arch}" ;;
esac

# ---------- 步骤 1: 环境自检 (R11) ----------

check_environment() {
    # R11: systemd 目录必须是真目录，否则会写出一个孤儿 unit
    if [[ ! -d /etc/systemd/system || -L /etc/systemd/system ]]; then
        die "/etc/systemd/system 不存在或是符号链接，无法安装 systemd 单元"
    fi
    STEP_NOTE="Debian ${VERSION_ID} · ${arch}"
}

# ---------- 步骤 2: install_base (R4 prerequisite) ----------

BASE_PKGS=(curl ca-certificates unzip tar cron socat)

install_base() {
    # 输出被收进日志，交互式提问会变成"转圈转到天荒地老"，必须强制非交互
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y "${BASE_PKGS[@]}"
    command -v curl >/dev/null 2>&1 || die "install_base 完成后仍找不到 curl；请检查 apt 源"
    STEP_NOTE="${#BASE_PKGS[@]} 个包已就绪"
}

# ---------- 步骤 3: R6 resolve version ----------

RESOLVED_TAG=""

resolve_version() {
    local requested="${1:-}"
    local tag=""

    if [[ -n "$requested" ]]; then
        # 用户指定版本
        [[ "$requested" == v* ]] && tag="$requested" || tag="v${requested}"
        if ! [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+ ]]; then
            die "版本格式无效: ${requested}（期望 vX.Y.Z）"
        fi
        RESOLVED_TAG="$tag"
        STEP_NOTE="$tag （指定）"
        return
    fi

    # 主路径：GitHub API
    local api_body
    api_body=$(curl -sf --max-time 10 "https://api.github.com/repos/TheLastShadow-B/XrayR/releases/latest" 2>/dev/null || true)
    if [[ -n "$api_body" ]]; then
        tag=$(echo "$api_body" | grep '"tag_name":' | head -1 | sed -E 's/.*"tag_name":[[:space:]]*"([^"]+)".*/\1/')
        if [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+ ]]; then
            RESOLVED_TAG="$tag"
            STEP_NOTE="$tag"
            return
        fi
    fi

    # 回退：解析 releases/latest 重定向 Location 头（HEAD 请求，不跟随）
    warn "GitHub API 未返回有效版本，回退解析 releases/latest 重定向..."
    tag=$(curl -sI --max-time 10 "https://github.com/TheLastShadow-B/XrayR/releases/latest" \
        | awk 'tolower($1)=="location:"{print $2}' | tr -d '\r' \
        | sed -n 's|^https://github\.com/TheLastShadow-B/XrayR/releases/tag/\(v[0-9][^[:space:]]*\)$|\1|p' \
        | head -1)
    if [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+ ]]; then
        RESOLVED_TAG="$tag"
        STEP_NOTE="$tag （API 回退）"
        return
    fi

    die "无法解析 XrayR 最新版本（API + Location 回退均失败）"
}

# ---------- 步骤 4 + 5: R4 download / R5 integrity ----------

download_release() {
    local tag="$1"
    local url="https://github.com/TheLastShadow-B/XrayR/releases/download/${tag}/XrayR-${ARCH_SLUG}.zip"
    local zip_path="${STAGING}/XrayR-${ARCH_SLUG}.zip"

    curl -sS --fail --location --retry 3 --retry-delay 2 --connect-timeout 10 \
        -o "$zip_path" "$url" \
        || die "下载 XrayR ${tag} 失败: ${url}"

    curl -sS --fail --location --retry 3 --retry-delay 2 --connect-timeout 10 \
        -o "${zip_path}.dgst" "${url}.dgst" \
        || die "下载校验文件失败（${url}.dgst 不存在）；无法校验完整性，终止安装"

    STEP_NOTE=$(awk -v b="$(wc -c <"$zip_path")" 'BEGIN{printf "%.1f MB", b / 1048576}')
}

verify_release() {
    local zip_path="${STAGING}/XrayR-${ARCH_SLUG}.zip"
    local dgst_path="${zip_path}.dgst"

    # 提取 SHA-256 行。release.yml 用 `openssl dgst -sha256` + sed 剥掉 (filename)，
    # 现代 OpenSSL 输出行头为 "SHA2-256=" (旧版为 "SHA256=")，两种都接受。
    local expected actual
    expected=$(awk '/^(SHA2-256|SHA256)=/{print $NF}' "$dgst_path" | head -1)
    [[ -n "$expected" ]] || die "校验文件中未找到 SHA256 行"

    actual=$(sha256sum "$zip_path" | awk '{print $1}')

    if [[ "$expected" != "$actual" ]]; then
        die "SHA256 校验失败（文件可能被篡改或下载损坏）
  expected: $expected
  actual:   $actual"
    fi
    STEP_NOTE="${actual:0:16}…"
}

# ---------- 步骤 6: R7 install / upgrade with deny-list preservation ----------

install_xrayr() {
    local zip_path="${STAGING}/XrayR-${ARCH_SLUG}.zip"

    # 清空 /usr/local/XrayR（无操作者状态）并解压
    rm -rf /usr/local/XrayR
    mkdir -p /usr/local/XrayR
    (cd /usr/local/XrayR && unzip -q "$zip_path")

    chmod +x /usr/local/XrayR/XrayR
    [[ -f /usr/local/XrayR/XrayR ]] || die "解压后找不到 XrayR 二进制"

    # 确保 /etc/XrayR 存在
    mkdir -p /etc/XrayR

    # 总是覆盖 geoip / geosite
    cp -f /usr/local/XrayR/geoip.dat   /etc/XrayR/geoip.dat
    cp -f /usr/local/XrayR/geosite.dat /etc/XrayR/geosite.dat

    # 仅在缺失时写入默认配置文件（保留既有）
    local f
    for f in config.yml dns.json route.json custom_outbound.json custom_inbound.json rulelist; do
        if [[ ! -f "/etc/XrayR/$f" && -f "/usr/local/XrayR/$f" ]]; then
            cp "/usr/local/XrayR/$f" "/etc/XrayR/$f"
        fi
    done

    # systemd unit：首次安装写入；已存在则保留（R7 / R21）
    if [[ ! -f /etc/systemd/system/XrayR.service ]]; then
        curl -sS --fail --location --retry 3 --retry-delay 2 --connect-timeout 10 \
            -o /etc/systemd/system/XrayR.service \
            "https://raw.githubusercontent.com/TheLastShadow-B/XrayR-release/master/XrayR.service" \
            || die "下载 XrayR.service 失败"
        systemctl daemon-reload
        systemctl enable XrayR >/dev/null 2>&1 || true
        STEP_NOTE="/usr/local/XrayR · 已注册 systemd"
    else
        STEP_NOTE="/usr/local/XrayR"
    fi
}

# ---------- 步骤 7: R9 management script ----------

install_mgmt_script() {
    # /usr/bin/XrayR 很可能正是当前运行中的脚本（`XrayR update` 就是从它调进来的）。
    # bash 边读边执行，原地覆盖会让它读到写了一半的内容，因此先下载到同一文件系统上的
    # 临时文件再 mv —— rename(2) 只换目录项，运行中的进程仍持有旧 inode。
    # 临时文件必须落在 /usr/bin 内：跨文件系统的 mv 会退化成 copy+unlink，不再原子。
    local first
    MGMT_TMP=$(mktemp /usr/bin/.XrayR.XXXXXX) || die "无法在 /usr/bin 下创建临时文件"

    curl -sS --fail --location --retry 3 --retry-delay 2 --connect-timeout 10 \
        -o "$MGMT_TMP" \
        "https://raw.githubusercontent.com/TheLastShadow-B/XrayR-release/master/XrayR.sh" \
        || die "下载 XrayR 管理脚本失败"

    # 截断的下载 curl 未必报错；替换前先确认拿到的确实是脚本
    first=$(head -n 1 "$MGMT_TMP" 2>/dev/null || true)
    [[ "$first" == '#!'*bash* ]] || die "下载到的管理脚本内容异常（首行不是 #!...bash），已放弃替换"

    chmod 755 "$MGMT_TMP"
    mv -f "$MGMT_TMP" /usr/bin/XrayR || die "替换 /usr/bin/XrayR 失败"
    MGMT_TMP=""
    ln -sf /usr/bin/XrayR /usr/bin/xrayr
    STEP_NOTE="/usr/bin/XrayR"
}

# ---------- 步骤 9: R22 config drift detection ----------

# 比对本地 /etc/XrayR/ 下的模板文件与发行包中的新模板，内容不同则写 .new 并提示
# 用户手动合并。本函数从不修改既有配置本身（与 R7 一致）。
#
# 比较时忽略纯注释行（`^\s*#`）和空行：YAML/rulelist 的注释 typo 或空行调整
# 不再触发 banner；JSON 文件没有 # 注释，效果退化为仅忽略空行。
DRIFTED_FILES=()
check_config_drift() {
    local f src dst
    for f in config.yml dns.json route.json custom_outbound.json custom_inbound.json rulelist; do
        src="/usr/local/XrayR/$f"
        dst="/etc/XrayR/$f"
        [[ -f "$src" && -f "$dst" ]] || continue
        if ! diff -q -B -I '^[[:space:]]*#' "$src" "$dst" >/dev/null 2>&1; then
            cp -f "$src" "${dst}.new"
            DRIFTED_FILES+=("$f")
        else
            # 上次升级留下的 .new 若内容现已与本地一致，顺手清理
            rm -f "${dst}.new"
        fi
    done
    if [[ ${#DRIFTED_FILES[@]} -eq 0 ]]; then
        STEP_NOTE="无差异"
    else
        STEP_NOTE="${#DRIFTED_FILES[@]} 个模板有更新"
    fi
}

print_drift_banner() {
    [[ ${#DRIFTED_FILES[@]} -eq 0 ]] && return 0
    local f
    ui_warn "⚠️  检测到新版模板与本地配置存在差异："
    for f in "${DRIFTED_FILES[@]}"; do
        ui_warn "    /etc/XrayR/${f}.new"
    done
    ui_warn ""
    ui_warn "    查看差异:  diff /etc/XrayR/${DRIFTED_FILES[0]}{,.new}"
    ui_warn "    按需手动合并；合并后可删除对应 .new 文件"
    ui_warn ""
}

# ---------- R10: Hy2 pre-flight banner ----------

hy2_preflight_check() {
    # 匹配：行首空白（非 #）+ NodeType: + 可选引号 + Hysteria2 + 可选引号 + 可选尾部注释
    local pat='^[[:space:]]*NodeType:[[:space:]]*["'\'']?Hysteria2["'\'']?[[:space:]]*(#.*)?$'
    if [[ -f /etc/XrayR/config.yml ]] && grep -Eq "$pat" /etc/XrayR/config.yml; then
        ui_warn "⚠️  Hysteria 2 节点检测到。请确认："
        ui_warn "   1. CertConfig.CertMode 必须是 file / http / dns（none 会启动失败）"
        ui_warn "   2. 对应监听端口（UDP）必须在防火墙与安全组放行"
        ui_warn ""
    fi
}

# ---------- main ----------

# 升级还是首装？先于任何写操作判定，用于标题与收尾提示
IS_UPGRADE=0
CURRENT_VER=""
if [[ -x /usr/local/XrayR/XrayR ]]; then
    IS_UPGRADE=1
    CURRENT_VER=$(timeout 5 /usr/local/XrayR/XrayR version 2>/dev/null | head -1 | awk '{print $2}' || true)
    [[ "$CURRENT_VER" =~ ^[0-9]+\.[0-9]+ ]] || CURRENT_VER=""
fi

ui_init
if [[ $IS_UPGRADE -eq 1 ]]; then
    ui_title "XrayR 升级${CURRENT_VER:+ · 当前 v${CURRENT_VER}}"
else
    ui_title "XrayR 安装"
fi

run_step "检查运行环境" check_environment
run_step "安装依赖"     install_base
run_step "解析目标版本" resolve_version "${1:-}"

STAGING=$(mktemp -d -t xrayr-install.XXXXXX)

run_step "下载 XrayR"   download_release "$RESOLVED_TAG"
run_step "校验完整性"   verify_release
run_step "安装程序文件" install_xrayr
run_step "更新管理脚本" install_mgmt_script

# 启动或重启服务
if systemctl is-active --quiet XrayR; then
    step_start "重启 XrayR 服务"
    systemctl restart XrayR >>"$STEP_LOG" 2>&1 || true
    sleep 2
    if systemctl is-active --quiet XrayR; then
        step_ok "已运行"
    else
        step_fail
        ui_warn "XrayR 重启失败，请使用 XrayR log 查看日志"
    fi
elif [[ $IS_UPGRADE -eq 1 ]]; then
    step_start "重启 XrayR 服务"
    step_skip "升级前本就未运行，未自动启动"
else
    step_start "启动 XrayR 服务"
    step_skip "待配置后执行 XrayR start"
fi

run_step "检查配置模板" check_config_drift

if [[ $IS_UPGRADE -eq 1 && -n "$CURRENT_VER" && "v${CURRENT_VER}" != "$RESOLVED_TAG" ]]; then
    ui_done "升级完成 · v${CURRENT_VER} → ${RESOLVED_TAG}"
elif [[ $IS_UPGRADE -eq 1 ]]; then
    ui_done "升级完成 · ${RESOLVED_TAG}"
else
    ui_done "安装完成 · ${RESOLVED_TAG}"
fi

print_drift_banner
hy2_preflight_check

if [[ $IS_UPGRADE -eq 0 ]]; then
    info "请先编辑 /etc/XrayR/config.yml 配置面板/节点，然后执行："
    info "  XrayR start"
    info ""
    info "详细文档: https://github.com/TheLastShadow-B/XrayR"
    info ""
fi

cat <<'EOF'
XrayR 管理脚本使用方法 (兼容 xrayr，大小写不敏感):
------------------------------------------
XrayR                    - 显示管理菜单 (功能更多)
XrayR start              - 启动 XrayR
XrayR stop               - 停止 XrayR
XrayR restart            - 重启 XrayR
XrayR status             - 查看 XrayR 状态
XrayR enable             - 设置 XrayR 开机自启
XrayR disable            - 取消 XrayR 开机自启
XrayR log                - 查看 XrayR 日志
XrayR update             - 更新 XrayR
XrayR update x.x.x       - 更新 XrayR 指定版本
XrayR config             - 显示配置文件内容
XrayR install            - 安装 XrayR
XrayR uninstall          - 卸载 XrayR
XrayR version            - 查看 XrayR 版本
------------------------------------------
EOF
