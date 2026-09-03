#!/bin/bash
#
# XrayR 管理脚本 (TheLastShadow-B fork)
# 详细设计：docs/brainstorms/2026-04-24-install-script-refresh-requirements.md
#           docs/brainstorms/2026-09-04-stepwise-progress-ui-requirements.md

red='\033[0;31m'
green='\033[0;32m'
yellow='\033[0;33m'
dim='\033[2m'
plain='\033[0m'

version="v1.2.0"

# ==== ui block · 与 install.sh 中的同名代码块保持同步 ====
#
# 分步进度 UI：每步左侧一个转圈动画，结束后就地替换为 ✔ / ✘ / ·。
#
# 用法：
#   run_step -n "已停止" "停止 XrayR 服务" systemctl stop XrayR   # 常规：成功打勾，失败吐日志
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

# check root
[[ $EUID -ne 0 ]] && echo -e "${red}错误: ${plain} 必须使用root用户运行此脚本！\n" && exit 1

# check os — Debian 12 / 13 only
if [[ ! -r /etc/os-release ]]; then
    echo -e "${red}无法读取 /etc/os-release，本脚本仅支持 Debian 12/13${plain}\n" && exit 1
fi
# shellcheck disable=SC1091
. /etc/os-release
if [[ "${ID:-}" != "debian" ]] || ! [[ "${VERSION_ID:-}" =~ ^(12|12\.[0-9]+|13|13\.[0-9]+)$ ]]; then
    echo -e "${red}本脚本仅支持 Debian 12 (Bookworm) 或 13 (Trixie)，检测到 ID=${ID:-unknown} VERSION_ID=${VERSION_ID:-unknown}${plain}\n"
    echo -e "其他系统请使用旧版 release tag: https://github.com/TheLastShadow-B/XrayR-release/releases\n"
    exit 1
fi
release="debian"
os_version="${VERSION_ID}"

ui_init
trap ui_cleanup EXIT
trap 'ui_cleanup; exit 130' INT

confirm() {
    if [[ $# > 1 ]]; then
        echo && read -p "$1 [默认$2]: " temp
        if [[ x"${temp}" == x"" ]]; then
            temp=$2
        fi
    else
        read -p "$1 [y/n]: " temp
    fi
    if [[ x"${temp}" == x"y" || x"${temp}" == x"Y" ]]; then
        return 0
    else
        return 1
    fi
}

confirm_restart() {
    confirm "是否重启XrayR" "y"
    if [[ $? == 0 ]]; then
        restart
    else
        show_menu
    fi
}

before_show_menu() {
    echo && echo -n -e "${yellow}按回车返回主菜单: ${plain}" && read temp
    show_menu
}

install() {
    bash <(curl -Ls https://raw.githubusercontent.com/TheLastShadow-B/XrayR-release/master/install.sh)
    if [[ $? == 0 ]]; then
        if [[ $# == 0 ]]; then
            start
        else
            start 0
        fi
    fi
}

# 查询最新 release tag。主路径 GitHub API，回退解析 releases/latest 的 Location ——
# 与 install.sh:resolve_version() 同源。这里只是"先看一眼"用于引导菜单，解析失败
# 不阻断更新流程；真正的版本决定权仍在 install.sh 手上。
LATEST_TAG=""
fetch_latest_tag() {
    local body tag=""
    body=$(curl -sf --max-time 10 \
        "https://api.github.com/repos/TheLastShadow-B/XrayR/releases/latest" 2>>"$STEP_LOG" || true)
    if [[ -n "$body" ]]; then
        tag=$(echo "$body" | grep '"tag_name":' | head -1 \
            | sed -E 's/.*"tag_name":[[:space:]]*"([^"]+)".*/\1/')
    fi
    if ! [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+ ]]; then
        tag=$(curl -sI --max-time 10 "https://github.com/TheLastShadow-B/XrayR/releases/latest" 2>>"$STEP_LOG" \
            | awk 'tolower($1)=="location:"{print $2}' | tr -d '\r' \
            | sed -n 's|^https://github\.com/TheLastShadow-B/XrayR/releases/tag/\(v[0-9][^[:space:]]*\)$|\1|p' \
            | head -1)
    fi
    [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+ ]] || return 1
    LATEST_TAG="$tag"
    return 0
}

# 已安装的版本号（不带 v 前缀）；取不到就返回空
current_version() {
    local v=""
    if [[ -x /usr/local/XrayR/XrayR ]]; then
        v=$(timeout 5 /usr/local/XrayR/XrayR version 2>/dev/null | head -1 | awk '{print $2}' || true)
    fi
    [[ "$v" =~ ^[0-9]+\.[0-9]+ ]] || v=""
    printf '%s' "$v"
}

update() {
    # 注意：不要复用全局 $version（那是本脚本自身的版本号）
    local target=""
    if [[ $# == 0 ]]; then
        # 菜单入口：先比对版本，再按结果决定怎么问
        local cur newest state ans
        cur=$(current_version)

        step_start "检查更新"
        if ! fetch_latest_tag; then
            step_fail
            ui_warn "无法获取最新版本号（网络不通或 GitHub 限流），退回手动输入"
            echo && echo -n -e "输入指定版本(默认最新版): " && read target
        else
            # sort -V 做真正的版本比较：本地跑自编译版时不该谎报"发现新版本"
            newest=$(printf '%s\n%s\n' "$cur" "${LATEST_TAG#v}" | sort -V | tail -1)
            if [[ -z "$cur" ]]; then
                state=update
            elif [[ "v${cur}" == "$LATEST_TAG" ]]; then
                state=latest
            elif [[ "$newest" == "$cur" ]]; then
                state=ahead
            else
                state=update
            fi

            case "$state" in
                update)
                    step_ok "${cur:+v${cur} → }${LATEST_TAG}"
                    ui_line ""
                    ui_line "发现新版本。回车更新 / 输入版本号装指定版 / n 取消"
                    read -r -p "选择 [默认y]: " ans
                    case "${ans:-y}" in
                        [Yy]) target="" ;;
                        [Nn]) show_menu; return 0 ;;
                        *)    target="$ans" ;;
                    esac
                    ;;
                latest|ahead)
                    if [[ "$state" == latest ]]; then
                        step_skip "已是最新 ${LATEST_TAG}"
                    else
                        step_skip "本地 v${cur} 高于最新发行版 ${LATEST_TAG}"
                    fi
                    ui_line ""
                    ui_line "回车返回菜单 / y 强制重装 / 输入版本号装指定版"
                    read -r -p "选择 [默认n]: " ans
                    case "${ans:-n}" in
                        [Nn]) show_menu; return 0 ;;
                        [Yy]) target="" ;;
                        *)    target="$ans" ;;
                    esac
                    ;;
            esac
        fi
    else
        target="${2:-}"
    fi

    # install.sh 自带分步 UI，这里不再套一层转圈
    local rc=0
    if [[ -n "$target" ]]; then
        bash <(curl -Ls https://raw.githubusercontent.com/TheLastShadow-B/XrayR-release/master/install.sh) "$target" || rc=$?
    else
        bash <(curl -Ls https://raw.githubusercontent.com/TheLastShadow-B/XrayR-release/master/install.sh) || rc=$?
    fi

    if [[ $rc == 0 ]]; then
        # install.sh 刚刚覆盖了 /usr/bin/XrayR（也就是本脚本），必须立刻退出，
        # 否则 bash 会继续从已经被换掉的文件里读后续命令。
        ui_line "运行日志: XrayR log"
        exit 0
    fi

    ui_warn "更新未完成（install.sh 退出码 ${rc}），详情见上方日志"
    if [[ $# == 0 ]]; then
        before_show_menu
    fi
}

config() {
    echo "XrayR在修改配置后会自动尝试重启"
    vi /etc/XrayR/config.yml
    sleep 2
    check_status
    case $? in
        0)
            echo -e "XrayR状态: ${green}已运行${plain}"
            ;;
        1)
            echo -e "检测到您未启动XrayR或XrayR自动重启失败，是否查看日志？[Y/n]" && echo
            read -e -p "(默认: y):" yn
            [[ -z ${yn} ]] && yn="y"
            if [[ ${yn} == [Yy] ]]; then
               show_log
            fi
            ;;
        2)
            echo -e "XrayR状态: ${red}未安装${plain}"
    esac
}

uninstall() {
    confirm "确定要卸载 XrayR 吗?" "n"
    if [[ $? != 0 ]]; then
        if [[ $# == 0 ]]; then
            show_menu
        fi
        return 0
    fi

    ui_title "卸载 XrayR"
    run_step -n "已停止"           "停止 XrayR 服务"  systemctl stop XrayR
    run_step -n "已取消"           "取消开机自启"     systemctl disable XrayR

    step_start "移除 systemd 单元"
    local unit_rc=0
    rm -f /etc/systemd/system/XrayR.service >>"$STEP_LOG" 2>&1 || unit_rc=$?
    systemctl daemon-reload >>"$STEP_LOG" 2>&1 || unit_rc=$?
    # 没有 failed 单元时 reset-failed 会返回非零，不算错误
    systemctl reset-failed >>"$STEP_LOG" 2>&1 || true
    if [[ $unit_rc -eq 0 ]]; then
        step_ok "XrayR.service"
    else
        step_fail "$unit_rc"
    fi

    run_step -n "/etc/XrayR"       "删除配置目录"     rm -rf /etc/XrayR
    run_step -n "/usr/local/XrayR" "删除程序目录"     rm -rf /usr/local/XrayR

    ui_done "卸载完成"
    ui_line "如需删除管理脚本，退出后执行: rm /usr/bin/XrayR /usr/bin/xrayr -f"
    ui_line ""

    if [[ $# == 0 ]]; then
        before_show_menu
    fi
}

start() {
    check_status
    if [[ $? == 0 ]]; then
        ui_line ""
        ui_warn "XrayR 已运行，无需再次启动；如需重启请选择重启"
    else
        step_start "启动 XrayR"
        systemctl start XrayR >>"$STEP_LOG" 2>&1 || true
        sleep 2
        check_status
        if [[ $? == 0 ]]; then
            step_ok "已运行"
        else
            step_fail
            ui_warn "XrayR 可能启动失败，请稍后使用 XrayR log 查看日志信息"
        fi
    fi

    if [[ $# == 0 ]]; then
        before_show_menu
    fi
}

stop() {
    step_start "停止 XrayR"
    systemctl stop XrayR >>"$STEP_LOG" 2>&1 || true
    sleep 2
    check_status
    if [[ $? == 1 ]]; then
        step_ok "已停止"
    else
        step_fail
        ui_warn "XrayR 停止失败，可能是因为停止时间超过了两秒，请稍后查看日志信息"
    fi

    if [[ $# == 0 ]]; then
        before_show_menu
    fi
}

restart() {
    step_start "重启 XrayR"
    systemctl restart XrayR >>"$STEP_LOG" 2>&1 || true
    sleep 2
    check_status
    if [[ $? == 0 ]]; then
        step_ok "已运行"
        ui_line "运行日志: XrayR log"
    else
        step_fail
        ui_warn "XrayR 可能启动失败，请稍后使用 XrayR log 查看日志信息"
    fi

    if [[ $# == 0 ]]; then
        before_show_menu
    fi
}

status() {
    systemctl status XrayR --no-pager -l
    if [[ $# == 0 ]]; then
        before_show_menu
    fi
}

enable() {
    run_step -n "已启用" "设置开机自启" systemctl enable XrayR \
        || ui_warn "XrayR 设置开机自启失败"

    if [[ $# == 0 ]]; then
        before_show_menu
    fi
}

disable() {
    run_step -n "已取消" "取消开机自启" systemctl disable XrayR \
        || ui_warn "XrayR 取消开机自启失败"

    if [[ $# == 0 ]]; then
        before_show_menu
    fi
}

show_log() {
    journalctl -u XrayR.service -e --no-pager -f
    if [[ $# == 0 ]]; then
        before_show_menu
    fi
}

install_bbr() {
    # R13: 内联 sysctl 启用 BBR；不再依赖外部 curl | bash 脚本
    local conf=/etc/sysctl.d/99-bbr.conf

    # 符号链接攻击防护
    if [[ ! -d /etc/sysctl.d || -L /etc/sysctl.d ]]; then
        ui_warn "/etc/sysctl.d 不是实际目录（可能是符号链接），拒绝写入"
        before_show_menu
        return 1
    fi

    ui_title "启用 BBR"

    step_start "写入 sysctl 配置"
    # 用命令组包住：重定向本身失败时 bash 会往组的 stderr 报错，这样也能进日志
    if { printf '%s\n' 'net.core.default_qdisc = fq' 'net.ipv4.tcp_congestion_control = bbr' \
        > "$conf"; } 2>>"$STEP_LOG"; then
        step_ok "$conf"
    else
        step_fail
        ui_warn "无法写入 ${conf}"
        before_show_menu
        return 1
    fi

    if ! run_step -n "已重载" "重载 sysctl" sysctl --system; then
        ui_warn "sysctl --system 执行失败（可能是受限虚拟化方案如 OpenVZ / 非特权 LXC 禁止修改 sysctl）"
        ui_warn "BBR 需要在宿主机启用，容器内无法生效"
        before_show_menu
        return 1
    fi

    local cc qd
    step_start "校验 BBR 生效"
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>>"$STEP_LOG" || echo "")
    qd=$(sysctl -n net.core.default_qdisc 2>>"$STEP_LOG" || echo "")
    if [[ "$cc" == "bbr" && "$qd" == "fq" ]]; then
        step_ok "bbr / fq"
    else
        printf 'tcp_congestion_control=%s default_qdisc=%s\n' "${cc:-<empty>}" "${qd:-<empty>}" >>"$STEP_LOG"
        step_fail
        ui_warn "sysctl 写入成功但未生效：tcp_congestion_control=${cc:-<empty>} default_qdisc=${qd:-<empty>}"
        ui_warn "可能内核不支持 BBR（Debian 12/13 默认支持），或被容器方案限制"
    fi

    before_show_menu
}

update_shell() {
    # 两点：
    #  1) 用 curl 而非 wget —— install.sh 保证安装 curl，wget 在精简 Debian 上未必存在。
    #  2) /usr/bin/XrayR 正是当前运行中的这个文件，bash 边读边执行，不能原地覆盖。
    #     先下到同一文件系统（/usr/bin 内）的临时文件，再 mv 原子替换：rename(2) 只换
    #     目录项，本进程后续仍从旧 inode 读取，不会读到写了一半的脚本。
    local tmp first
    step_start "升级管理脚本"

    if ! tmp=$(mktemp /usr/bin/.XrayR.XXXXXX 2>>"$STEP_LOG"); then
        step_fail
        ui_warn "无法在 /usr/bin 下创建临时文件"
        before_show_menu
        return 1
    fi

    if ! curl -sS --fail --location --retry 3 --retry-delay 2 --connect-timeout 10 \
        -o "$tmp" \
        "https://raw.githubusercontent.com/TheLastShadow-B/XrayR-release/master/XrayR.sh" \
        >>"$STEP_LOG" 2>&1; then
        rm -f "$tmp"
        step_fail
        ui_warn "下载脚本失败，请检查本机能否连接 Github"
        before_show_menu
        return 1
    fi

    # 截断的下载 curl 未必报错；替换前先确认拿到的确实是脚本
    first=$(head -n 1 "$tmp" 2>/dev/null || true)
    if [[ "$first" != '#!'*bash* ]]; then
        rm -f "$tmp"
        step_fail
        ui_warn "下载到的脚本内容异常（首行不是 #!...bash），已放弃替换"
        before_show_menu
        return 1
    fi

    chmod 755 "$tmp"
    if ! mv -f "$tmp" /usr/bin/XrayR 2>>"$STEP_LOG"; then
        rm -f "$tmp"
        step_fail
        ui_warn "替换 /usr/bin/XrayR 失败"
        before_show_menu
        return 1
    fi
    ln -sf /usr/bin/XrayR /usr/bin/xrayr

    step_ok "当前 ${version}"
    ui_line "升级成功，请重新运行脚本"
    exit 0
}

# 0: running, 1: not running, 2: not installed
check_status() {
    if [[ ! -f /etc/systemd/system/XrayR.service ]]; then
        return 2
    fi
    temp=$(systemctl status XrayR | grep Active | awk '{print $3}' | cut -d "(" -f2 | cut -d ")" -f1)
    if [[ x"${temp}" == x"running" ]]; then
        return 0
    else
        return 1
    fi
}

check_enabled() {
    temp=$(systemctl is-enabled XrayR)
    if [[ x"${temp}" == x"enabled" ]]; then
        return 0
    else
        return 1;
    fi
}

check_uninstall() {
    check_status
    if [[ $? != 2 ]]; then
        echo ""
        echo -e "${red}XrayR已安装，请不要重复安装${plain}"
        if [[ $# == 0 ]]; then
            before_show_menu
        fi
        return 1
    else
        return 0
    fi
}

check_install() {
    check_status
    if [[ $? == 2 ]]; then
        echo ""
        echo -e "${red}请先安装XrayR${plain}"
        if [[ $# == 0 ]]; then
            before_show_menu
        fi
        return 1
    else
        return 0
    fi
}

show_status() {
    check_status
    case $? in
        0)
            echo -e "XrayR状态: ${green}已运行${plain}"
            show_enable_status
            ;;
        1)
            echo -e "XrayR状态: ${yellow}未运行${plain}"
            show_enable_status
            ;;
        2)
            echo -e "XrayR状态: ${red}未安装${plain}"
    esac
}

show_enable_status() {
    check_enabled
    if [[ $? == 0 ]]; then
        echo -e "是否开机自启: ${green}是${plain}"
    else
        echo -e "是否开机自启: ${red}否${plain}"
    fi
}

show_XrayR_version() {
    echo -n "XrayR 版本："
    /usr/local/XrayR/XrayR version
    echo ""
    if [[ $# == 0 ]]; then
        before_show_menu
    fi
}

show_usage() {
    echo "XrayR 管理脚本使用方法: "
    echo "------------------------------------------"
    echo "XrayR              - 显示管理菜单 (功能更多)"
    echo "XrayR start        - 启动 XrayR"
    echo "XrayR stop         - 停止 XrayR"
    echo "XrayR restart      - 重启 XrayR"
    echo "XrayR status       - 查看 XrayR 状态"
    echo "XrayR enable       - 设置 XrayR 开机自启"
    echo "XrayR disable      - 取消 XrayR 开机自启"
    echo "XrayR log          - 查看 XrayR 日志"
    echo "XrayR update       - 更新 XrayR"
    echo "XrayR update x.x.x - 更新 XrayR 指定版本"
    echo "XrayR install      - 安装 XrayR"
    echo "XrayR uninstall    - 卸载 XrayR"
    echo "XrayR version      - 查看 XrayR 版本"
    echo "------------------------------------------"
}

show_menu() {
    echo -e "
  ${green}XrayR 后端管理脚本 ${version}，${plain}${red}不适用于docker${plain}
--- https://github.com/TheLastShadow-B/XrayR ---
  ${green}0.${plain} 修改配置
————————————————
  ${green}1.${plain} 安装 XrayR
  ${green}2.${plain} 更新 XrayR
  ${green}3.${plain} 卸载 XrayR
————————————————
  ${green}4.${plain} 启动 XrayR
  ${green}5.${plain} 停止 XrayR
  ${green}6.${plain} 重启 XrayR
  ${green}7.${plain} 查看 XrayR 状态
  ${green}8.${plain} 查看 XrayR 日志
————————————————
  ${green}9.${plain} 设置 XrayR 开机自启
 ${green}10.${plain} 取消 XrayR 开机自启
————————————————
 ${green}11.${plain} 一键安装 bbr (最新内核)
 ${green}12.${plain} 查看 XrayR 版本
 ${green}13.${plain} 升级维护脚本
 "
 #后续更新可加入上方字符串中
    show_status
    echo && read -p "请输入选择 [0-13]: " num

    case "${num}" in
        0) config
        ;;
        1) check_uninstall && install
        ;;
        2) check_install && update
        ;;
        3) check_install && uninstall
        ;;
        4) check_install && start
        ;;
        5) check_install && stop
        ;;
        6) check_install && restart
        ;;
        7) check_install && status
        ;;
        8) check_install && show_log
        ;;
        9) check_install && enable
        ;;
        10) check_install && disable
        ;;
        11) install_bbr
        ;;
        12) check_install && show_XrayR_version
        ;;
        13) update_shell
        ;;
        *) echo -e "${red}请输入正确的数字 [0-13]${plain}"
        ;;
    esac
}


if [[ $# > 0 ]]; then
    case $1 in
        "start") check_install 0 && start 0
        ;;
        "stop") check_install 0 && stop 0
        ;;
        "restart") check_install 0 && restart 0
        ;;
        "status") check_install 0 && status 0
        ;;
        "enable") check_install 0 && enable 0
        ;;
        "disable") check_install 0 && disable 0
        ;;
        "log") check_install 0 && show_log 0
        ;;
        "update") check_install 0 && update 0 $2
        ;;
        "config") config $*
        ;;
        "install") check_uninstall 0 && install 0
        ;;
        "uninstall") check_install 0 && uninstall 0
        ;;
        "version") check_install 0 && show_XrayR_version 0
        ;;
        "update_shell") update_shell
        ;;
        *) show_usage
    esac
else
    show_menu
fi
