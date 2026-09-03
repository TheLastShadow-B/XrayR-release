# Stepwise Progress UI — Requirements

**Date:** 2026-09-04
**Repo:** `TheLastShadow-B/XrayR-release`
**Scope:** Bounded brainstorm → direct edit
**Extends:** `docs/brainstorms/2026-04-24-install-script-refresh-requirements.md` (R4, R9, R13, R15, R22)

> **Terminology.** "步骤 / step" = one operator-visible unit of work rendered as a single line. "转圈 / spinner" = the animated frame drawn at the left of an in-flight step.

## Problem

`XrayR update` resolves to `XrayR.sh:update()` → `bash <(curl -Ls .../install.sh)`, so nearly everything the operator sees during an upgrade is `install.sh`'s raw output: `apt-get` package lists, `curl` progress meters, `unzip` chatter, interleaved with a handful of green `info` lines. Three consequences:

1. **No sense of position.** The operator cannot tell whether the run is at "downloading" or "restarting", nor how many stages remain. A long `apt-get update` on a slow VPS is indistinguishable from a hang.
2. **Failures are buried.** When a step fails, the reason is somewhere in a screen of scrollback that also contains hundreds of lines of successful package output.
3. **`XrayR.sh` is inconsistent with it.** `start` / `stop` / `restart` / `enable` / `disable` / `uninstall` / BBR each print an ad-hoc coloured sentence in a different shape, and the multi-command actions (`uninstall`, `install_bbr`) print nothing at all until they are finished.

A separate latent hazard surfaced while scoping this work: `install.sh:install_mgmt_script()` overwrote `/usr/bin/XrayR` in place with `curl -o`, and `XrayR.sh:update_shell()` did the same — while that very file is the script bash is currently reading. See U20 below.

## Goals

- Every unit of work in both scripts renders as one line: a spinner while running, `✔` / `✘` / `·` when settled, with a short right-hand note carrying the one fact worth keeping (resolved tag, download size, hash prefix, install path).
- Sub-command output is captured, not shown; on failure the failing step's own log slice is printed inline, and nothing else.
- Install and upgrade share one presentation, because they already share one code path.
- `XrayR.sh` actions use the same primitives, so the management script and the installer look like one product.
- Degrade correctly when stdout is not a terminal or the locale is not UTF-8; never leave a hidden cursor or an orphaned spinner process behind.

## Non-Goals

- A progress bar with byte counts for the release download. Considered and dropped — a spinner plus a final size note carries enough, and `curl`'s meter cannot coexist with a redrawn status line.
- Reworking `status` / `log` / `config` / `version`. These are streaming or interactive (`journalctl -f`, `vi`); a spinner would fight their output. They keep their current behavior (R15).
- Restructuring what the installer *does*. Step boundaries follow the existing functions; no install semantics change beyond U16.
- A shared, downloaded `ui.sh` sourced by both scripts. See "Alternative considered" below.
- Progress reporting inside the Go binary.

## Target User

The same node operator as the install-script refresh: running `XrayR update` over SSH on a Debian 12/13 x86_64 VPS, usually on a link where a release download takes tens of seconds, and usually deciding within one screen whether the upgrade worked.

## User Stories

1. **Ordinary upgrade.** Operator runs `XrayR update`, watches nine lines fill in top to bottom, and reads `✔ 升级完成 · v1.0.4 → v1.0.6` at the end. No package manager output is shown.
2. **Failed download.** The release asset 404s. The operator sees the first three steps ticked, `✘ 下载 XrayR` in red, and directly beneath it the `curl: (22) …` line plus the path of the full log. Nothing else.
3. **Piped run.** Operator runs `XrayR update > upgrade.log 2>&1` from cron. The log contains one `-> 步骤` and one `[ok] 步骤 (3s)` line per step, no escape sequences, no redrawn lines.
4. **Interrupted run.** Operator hits Ctrl-C during the download. The cursor is visible again, the spinner process is gone, and the staging directory is cleaned.
5. **Self-replacement.** `XrayR update` replaces `/usr/bin/XrayR` (the script currently executing) mid-run and the rest of the run completes normally.

## Chosen approach

One ~215-line UI block, inlined verbatim in both scripts (`install.sh:16-228`, `XrayR.sh:15-227`), marked `# ==== ui block · 与 <other>.sh 中的同名代码块保持同步 ====`. Call sites are rewritten to `run_step` / `step_start` + `step_ok`.

## Functional Requirements

### Shared UI block (identical in both files)

- **U1** Primitives: `step_start "标签"` starts a step and its spinner; `step_ok [备注]`, `step_skip [原因]`, `step_fail [退出码]` settle it. `run_step [-n 备注] "标签" 命令 [参数...]` wraps the common case: start, run with `stdout`/`stderr` appended to `$STEP_LOG`, settle by exit code, return that code.
- **U2** A step function reports its right-hand note by assigning `STEP_NOTE`; `step_start` clears it. `run_step -n` supplies a fallback note for external commands (`systemctl`, `rm`) that cannot assign it. `STEP_NOTE` wins over `-n`.
- **U3** Spinner: frames `⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏` redrawn every 0.08 s by a background subshell using `\r\033[K`. `step_start` records its PID; every settle path kills **and** `wait`s it. Both `kill` and `wait` must be `|| true` — under `set -e` a `wait` on a killed job returns 143 and would otherwise abort the script.
- **U4** All UI output goes to fd 3, duplicated from stdout in `ui_init` (`exec 3>&1`). This is what lets `die()` render its `✘` line on screen even when it fires inside `run_step`, where fd 1 and fd 2 point at the log.
- **U5** The note column is placed with the CHA escape `\033[26G`; the terminal computes display width, so no CJK width arithmetic exists in the scripts. **Constraint:** every step label must be narrower than 26 display columns or the note overwrites its tail. Current widest label is `重启 XrayR 服务` at 17.
- **U6** Non-TTY (`[[ -t 1 ]]` false, or `XRAYR_UI_PLAIN` set): no background process, no escape sequences, colours blanked. Each step prints `-> 标签` on start and `[ok] 标签 (Ns)  备注` / `[!!] 标签 失败 (exit N)` / `[--] 标签  原因` on settle.
- **U7** Non-UTF-8 locale (`locale charmap` ≠ `UTF-8`, or `XRAYR_UI_ASCII` set): frames degrade to `|/-\`, marks to `+` / `x` / `-`, rules to `-`.
- **U8** The cursor is hidden by `step_start` and restored by `_ui_stop` — **not** for the lifetime of the script. `XrayR.sh` prompts with `read` between actions and must not do so with an invisible cursor.
- **U9** `ui_cleanup` kills any live spinner and restores the cursor; both scripts register it on `EXIT` and on `INT` (`trap 'ui_cleanup; exit 130' INT`).
- **U10** Log file `/var/log/xrayr.log`, appended across the whole run, one `### 标签` header per step, one `===== <时间戳> · <脚本名> =====` header per invocation. `/var/log` is root-owned, which `/tmp` is not — a predictable `/tmp` path invites the symlink attack the repo already guards against elsewhere (R11, R13). Falls back to `mktemp` if `/var/log` is missing or a symlink. Truncated when it exceeds 1 MB.
- **U11** `step_fail` prints only the failing step's slice of the log (`tail -c "+$((UI_LOG_MARK + 1))" | tail -n 40`), fenced by rules, followed by the full log path.
- **U12** `die()` checks `UI_ACTIVE`: inside a step it appends its message to the log and calls `step_fail`; outside one it keeps the original `echo -e … >&2` form.

### `install.sh`

- **U13** Nine steps, in order: 检查运行环境 · 安装依赖 · 解析目标版本 · 下载 XrayR · 校验完整性 · 安装程序文件 · 更新管理脚本 · 启动/重启 XrayR 服务 · 检查配置模板.
- **U14** The root / `/etc/os-release` / OS-version / architecture gates stay at top level, before `ui_init`, and keep their plain multi-line bilingual output. They are refuse-to-proceed errors whose whole value is the printed explanation; compressing them into a red step line and a log excerpt loses that. Only the R11 systemd-directory check moves into step 1.
- **U15** `resolve_version()` assigns the global `RESOLVED_TAG` instead of `echo`-ing the tag. Under `run_step` its stdout is the log, so the previous `TAG=$(resolve_version …)` capture could no longer work. Its note records which path resolved the tag: bare tag, `（指定）`, or `（API 回退）`.
- **U16** `install_base()` exports `DEBIAN_FRONTEND=noninteractive`. This is mandatory once apt's output is hidden: an interactive prompt behind a spinner is an unexplained hang.
- **U17** `download_and_verify()` splits into `download_release()` (note: zip size, one decimal, MB) and `verify_release()` (note: first 16 hex of the verified digest), so a `.dgst` mismatch and a transport failure land on different lines.
- **U18** Install vs upgrade is decided before any write, by `[[ -x /usr/local/XrayR/XrayR ]]`, and the prior version is read with `timeout 5 /usr/local/XrayR/XrayR version` (field 2, discarded unless it matches `^[0-9]+\.[0-9]+`). Drives the title (`XrayR 安装` / `XrayR 升级 · 当前 vX.Y.Z`) and the closing `ui_done` line.
- **U19** Service handling produces exactly one step: restart when the unit is active; on upgrade with an inactive unit, `step_skip "升级前本就未运行，未自动启动"`; on first install, `step_skip "待配置后执行 XrayR start"`. The previous code printed the first-install hint in the upgrade-with-stopped-service case, which was wrong.
- **U20** `install_mgmt_script()` must not overwrite `/usr/bin/XrayR` in place. It downloads to `mktemp /usr/bin/.XrayR.XXXXXX`, verifies the first line matches `#!`…`bash`, `chmod 755`s it, then `mv -f`s it into place. The staging file must live inside `/usr/bin`: `mv` within one filesystem is a `rename(2)` and stays atomic, whereas a `/tmp` staging path would cross filesystems and degrade to copy+unlink. The temp path is tracked in `MGMT_TMP` and removed by the `EXIT` trap. Rationale: `XrayR update` executes `install.sh` *from* `/usr/bin/XrayR`; bash reads a script incrementally by byte offset, so an in-place rewrite makes it resume inside different content. `rename(2)` only swaps the directory entry, and the running process keeps the old inode.
- **U21** `check_config_drift()` (R22) becomes step 9 and reports `无差异` or `N 个模板有更新`; its banner still prints after the summary line.

### `XrayR.sh`

- **U22** `version` → `v1.2.0`, shown in the menu header.
- **U23** `start` / `stop` / `restart` / `enable` / `disable` / `uninstall` / `install_bbr` / `update_shell` use the step primitives. `uninstall` becomes five steps; `install_bbr` becomes three (write / reload / verify).
- **U24** `update()` does not wrap `install.sh` in a step — `install.sh` renders its own steps. It captures the child's exit code, and on success exits immediately (U20's rationale applies: the script it is running from has just been replaced). On failure it reports the exit code. It also stops assigning to the global `version`, which previously clobbered the script's own version string with the requested tag.
- **U25** `update_shell()` uses the same staging-plus-`mv` sequence as U20, and switches from `wget` to `curl`: `install.sh` guarantees `curl` (R4), `wget` is not in `BASE_PKGS` and is absent from a minimal Debian.
- **U26** Where a step wraps a redirection that can itself fail (`install_bbr` writing `/etc/sysctl.d/99-bbr.conf`), the redirection is enclosed in a command group — `{ printf …> "$conf"; } 2>>"$STEP_LOG"` — so bash's own "Permission denied" reaches the log rather than the screen mid-spinner.
- **U27** Steps report real status: the sysctl write and the systemd-unit removal in `uninstall` check exit codes rather than unconditionally calling `step_ok`.
- **U28** Menu item 2 (`更新 XrayR`) compares versions before prompting, instead of going straight to "输入指定版本". `fetch_latest_tag()` mirrors `install.sh:resolve_version()` (GitHub API, then the `releases/latest` `Location` fallback); `current_version()` reads `/usr/local/XrayR/XrayR version`. Three outcomes, each with its own prompt and default:
  - a newer release exists → `✔ 检查更新  vA → vB`, default **y**;
  - already newest → `· 检查更新  已是最新 vB`, default **n**;
  - local build ahead of the newest release → `· 检查更新  本地 vA 高于最新发行版 vB`, default **n**.

  All three accept a version string typed at the prompt, so "install a specific version" and "force reinstall" both survive. The latter matters: it is the only menu route to repairing a damaged install, and must not disappear merely because the version numbers match. The third outcome compares with `sort -V` rather than string equality, so a self-built binary is not mis-reported as out of date.
- **U29** The check never gates the update. When `fetch_latest_tag()` fails, the step goes red and the flow falls back to the original free-text version prompt; `install.sh` stays the authority on which version gets installed. The `Location` fallback is load-bearing rather than defensive padding — see Verification.
- **U30** `XrayR update` from the CLI does not run the check. It is the automation entry point, and `install.sh` already reports the version transition in its own steps.
- **U31** Every `curl` invoked inside a step carries `-sS`. Without it the transfer progress meter is captured into `$STEP_LOG`, and since `step_fail` prints only the last 40 lines, a failed large download can push the real error out of the printed window — exactly when it is needed. The two `curl -sf` calls in `resolve_version()` were already silent.

## Success Criteria

- `XrayR update` on a working box prints nine settled lines and `✔ 升级完成 · vA → vB`, with no apt/curl/unzip output.
- A 404 on the release asset stops at `✘ 下载 XrayR`, prints the `curl: (22)` line and the log path, and exits 1.
- A `.dgst` mismatch stops at `✘ 校验完整性` and prints both digests.
- `XrayR update > log 2>&1` produces plain `->` / `[ok]` lines and no escape bytes.
- `XRAYR_UI_ASCII=1` produces `+` / `x` marks and `|/-\` frames.
- Ctrl-C mid-download leaves a visible cursor, no `sleep` process, and no staging directory.
- A truncated or HTML response for `XrayR.sh` leaves the existing `/usr/bin/XrayR` byte-identical and leaves no `.XrayR.*` temp file.
- `XrayR update_shell` replaces the running script and still executes its remaining lines.
- Menu item 2 on an up-to-date box reports `已是最新` and returns to the menu on a bare Enter, without downloading anything.
- Menu item 2 still resolves a tag when the GitHub API is rate-limited.

## Verification

No Debian, systemd, apt, docker or shellcheck was available on the authoring machine, so verification was by sandbox rather than by real install:

- Absolute paths (`/usr/local/XrayR`, `/etc/XrayR`, `/etc/systemd/system`, `/usr/bin/XrayR`, `/usr/bin/.XrayR`, `/etc/os-release`, `/etc/sysctl.d`, `/var/log/xrayr.log`) rewritten into a sandbox directory; `apt-get`, `curl`, `systemctl`, `sysctl`, `uname`, `sha256sum`, `timeout` replaced by PATH stubs; a real release zip plus matching `.dgst` built from `config/`. The scripts' own logic runs unmodified.
- Output captured through a Python `pty.fork()` and re-rendered by a small interpreter for `\r`, `\033[K` and `\033[NG`, so column alignment and spinner frame advance are checked as the terminal would show them.
- Scenarios exercised: fresh install; upgrade; download 404; digest mismatch; corrupt management-script download; `start` (including already-running); `stop`; `restart`; `enable`; `disable`; `uninstall`; BBR success, BBR-not-in-effect, and BBR write-permission failure; `update_shell` success, download failure, and self-replacement; `update` with and without a pinned version and with a non-zero child exit; TTY and non-TTY; `XRAYR_UI_ASCII`.
- U20 was validated against a standalone reproduction: a script that `cat`s a longer file over `$0` dies with `unexpected EOF while looking for matching '"'` at the next line, while the `cp` + `mv` form runs to completion.

Two defects were found this way and fixed: the `wait`-under-`set -e` abort in U3, and the escaping-the-log redirection error in U26.

### Real-machine run (2026-09-04)

A full upgrade was then run on a live Debian 12 (bookworm) x86_64 node over SSH — bash 5.2.15, `locale charmap` = UTF-8, XrayR 1.0.5 already installed — closing the three items the sandbox could not reach:

- **`apt-get` under `DEBIAN_FRONTEND=noninteractive`**: `✔ 安装依赖  6 个包已就绪`, no prompt, no hang (U16 holds).
- **Real download and digest**: `✔ 下载 XrayR  39.0 MB`, `✔ 校验完整性  dd60425106a8d222…` against the release's own `.dgst`.
- **Real `systemctl`**: `✔ 重启 XrayR 服务  已运行` after the two-second settle.
- **Terminal rendering**: braille frames and the `\033[26G` note column render correctly through an SSH pty.
- **U20 aftermath**: `/usr/bin/XrayR` ends up mode 755 with the `xrayr` symlink intact and **no `.XrayR.*` temp file left** in `/usr/bin`.
- **U21 on real config**: `✔ 检查配置模板  2 个模板有更新`, writing `config.yml.new` and `custom_inbound.json.new`.

Two findings came out of that run:

1. **The GitHub API was HTTP 403 (`API rate limit exceeded`) from that host.** The upgrade completed anyway, via the `Location` fallback, and the step's note said so: `✔ 解析目标版本  v1.0.5 （API 回退）`. R6's fallback and U29's reuse of it are load-bearing on real networks, not theoretical.
2. **`curl`'s progress meter was landing in the log** — the defect fixed as U31.

**Still unverified:** Debian 13 (trixie) specifically — the run above was Debian 12; and terminal rendering in PuTTY / Windows Terminal, where `XRAYR_UI_ASCII=1` is the escape hatch (U7).

### Known limitation

`start` / `restart` judge success by `systemctl is-active` two seconds after the command, which is what the pre-refresh script did as well. On a crash-looping unit — the test node was one, panicking on `Panel Start failed` from its panel — the check can catch the process during its brief `active` window and report `✔ 已运行` for a service that dies moments later. The step line reflects the state at the two-second mark, not stability; `XrayR log` remains the way to confirm the latter.

## Open Questions

- **OQ1** Should `step_ok` show elapsed seconds on a TTY for steps over some threshold? Currently only the non-TTY form carries `(Ns)`. Deferred until an operator asks.
- **OQ2** `/var/log/xrayr.log` is written on *every* `XrayR.sh` invocation, including `status` and `log`, each adding an invocation header. Harmless with the 1 MB cap, but a lazy `ui_init` on first `step_start` would be tidier.
- **OQ3** `XrayR update` still exits 0 when `install.sh` fails and a version argument was supplied — unchanged from before this pass, but arguably wrong for cron use.

## Deferred (explicitly out of scope this pass)

- A `tools/sync-ui.sh` (or CI check) asserting the two inlined UI blocks are identical. Currently enforced only by the header comment and by a manual diff.
- Byte-level download progress.
- Applying the step UI to a future `XrayR doctor`.

## Alternative considered — a shared, downloaded `ui.sh`

Rejected. `install.sh` is executed as `bash <(curl -Ls …)` and `XrayR.sh` lives at `/usr/bin/XrayR`; there is no file both can `source`. Fetching a third file would add a network dependency to every management action (including `XrayR stop`), and would introduce a version-skew failure mode where a new `XrayR.sh` meets an old cached `ui.sh`. Duplicating ~215 lines that change rarely is the cheaper trade, given the two copies are byte-identical and marked as such.

## References

- `install.sh:16-228` — UI block; `install.sh:448` — `install_mgmt_script` (U20)
- `XrayR.sh:15-227` — UI block; `XrayR.sh:601` — `update_shell` (U25); `XrayR.sh:295` — `fetch_latest_tag` (U28)
- `docs/brainstorms/2026-04-24-install-script-refresh-requirements.md` — R4 (curl), R9 (`/usr/bin/XrayR`), R11 (systemd dir), R13 (BBR), R15 (subcommand behavior), R22 (config drift)
- `docs/brainstorms/2026-04-24-config-schema-version-requirements.md` — C1, the `diff -q -B -I` drift primitive now reported by U21

## Review history

- 2026-09-04 — initial requirements, written after implementation and sandbox verification; U20/U25 (atomic self-replacement) added on operator request after the hazard was reported.
- 2026-09-04 — U28-U30 (version check before the update prompt) added on operator request; U31 (`curl -sS`) and the Verification "Real-machine run" section added after the Debian 12 run.
