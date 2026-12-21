#!/usr/bin/env bash
#
# ubuntu-server-setup.sh  v2.0.0 (2026-12-21)
#
# Ubuntu Server 22.04 / 24.04 / 26.04 LTS（それ以降のリリースも可）の
# 初期設定をまとめて行うスクリプト。バージョンを自動判定して差分を吸収する。
#   - 言語設定   : ロケール / 言語パック / フォント / IME / タイムゾーン / キーボード
#   - ネットワーク: 既存維持 / DHCP / 固定IP / Wi-Fi(DHCP・固定IP) を netplan で設定
#   - GUI設定    : LXQt / Xfce / KDE Plasma / GNOME の導入、表示マネージャ、
#                  自動ログイン、蓋閉じ・スリープ無効化
#
# 安全側の作り:
#   - 変更前に /var/backups/ubuntu-server-setup/<日時>/ へ対象ファイルを退避
#   - --dry-run で一切変更せず、実行予定のコマンドと書き込むファイル内容を表示
#   - ネットワーク適用は既定で `netplan try`（確認できなければ自動で巻き戻る）
#   - Wi-Fi パスワードはコマンドライン引数では受け取らない（対話入力 or 環境変数）
#   - GUI を入れてもネットワーク管理は networkd のまま（NetworkManager に奪わせない）
#
# 使い方:
#   sudo ./ubuntu-server-setup.sh                 # 対話ウィザード
#   sudo ./ubuntu-server-setup.sh --all --yes     # 推奨構成を一括適用
#   ./ubuntu-server-setup.sh --check              # 現在の状態だけ表示
#   ./ubuntu-server-setup.sh --all --dry-run      # 変更せず内容確認
#
set -Eeuo pipefail
umask 077

readonly SCRIPT_NAME="$(basename "$0")"
readonly SCRIPT_VERSION="2.0.0"
readonly BACKUP_BASE="/var/backups/ubuntu-server-setup"
readonly NETPLAN_FILE="/etc/netplan/99-ubuntu-server-setup.yaml"
readonly CONSOLE_LANG_FILE="/etc/profile.d/console-lang-c.sh"
readonly LID_CONF="/etc/systemd/logind.conf.d/10-server-lid.conf"
readonly WAIT_ONLINE_CONF="/etc/systemd/system/systemd-networkd-wait-online.service.d/override.conf"
readonly CLOUD_INIT_NET_CONF="/etc/cloud/cloud.cfg.d/99-disable-network-config.cfg"

# ---- 既定値（--all / ウィザードの推奨値） ---------------------------------
LANGUAGE="keep"            # keep | ja | en | <言語コード> | <locale 例: ja_JP.UTF-8>
LOCALE=""
TIMEZONE=""                # 空 = 変更しない
KEYBOARD="keep"            # keep | jp | us
CONSOLE_ENGLISH=0          # tty1-6 だけ LANG=C.UTF-8 にして文字化けを防ぐ
IME=1                      # 日本語 + GUI のとき ibus-mozc を入れる
NETWORK="keep"             # keep | dhcp | static | wifi-dhcp | wifi-static
IFACE=""
ADDRESS=""                 # 例: 192.168.1.50/24
GATEWAY=""
DNS_SERVERS=""             # カンマ区切り
WIFI_SSID=""
WIFI_PASSWORD="${WIFI_PASSWORD:-}"
IPV6_MODE=""               # dhcp | off（空 = モード既定）
NETPLAN_OPTIONAL=""        # 1 | 0（空 = モード既定）
NETWORK_APPLY=""           # try | apply | none（空 = 対話なら try、--yes なら apply）
KEEP_EXISTING_NETPLAN=0
KEEP_CLOUD_INIT_NETWORK=0
WAIT_ONLINE_TIMEOUT=0      # 秒。0 = 触らない
HOSTNAME_NEW=""
INSTALL_SSH=0
GUI="keep"                 # keep | none | lxqt | xfce | kde | gnome
AUTOLOGIN_USER=""
TARGET_USER=""
DISABLE_SLEEP=0
IGNORE_LID=0
START_GUI_NOW=0

DRY_RUN=0
ASSUME_YES=0
FORCE=0
CHECK_ONLY=0
NO_APT_UPDATE=0
NETWORK_FIRST=0
REBOOT_AFTER=0
ROLLBACK_DIR=""
WIZARD=0
ALL_PRESET=0

OS_ID=""
OS_VERSION=""
OS_CODENAME=""
BACKUP_DIR=""
TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
declare -A BACKED_UP=()
WARNINGS=()

# ---- 表示 -----------------------------------------------------------------
log()  { printf '%s\n' "$*"; }
info() { printf '==> %s\n' "$*"; }
warn() { printf '警告: %s\n' "$*" >&2; WARNINGS+=("$*"); }
die()  { printf 'エラー: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Ubuntu Server 初期設定スクリプト（言語 / ネットワーク / GUI）
対応: Ubuntu 22.04 / 24.04 / 26.04 LTS（24.04以降の通常リリースも可）

使い方:
  sudo ./ubuntu-server-setup.sh [オプション]
  引数なしで実行すると対話ウィザードになります。

全体:
  --wizard                 対話ウィザード（--dry-run と組み合わせ可）
  --all                    推奨構成（日本語・Asia/Tokyo・JPキーボード・tty英語化・
                           ネットワーク維持・LXQt+SDDM・IME）をまとめて適用
  --check                  現在の状態を表示して終了（変更なし）
  --dry-run                変更せず、実行予定と書き込む内容だけ表示
  --yes                    確認プロンプトを省略（ネットワークは netplan apply）
  --force                  対応外のOS/バージョンでも実行する
  --no-apt-update          apt-get update を省略
  --network-first          ネットワーク設定を先に適用してから他を行う
                           （既定はダウンロードを旧ネットワークで済ませ、最後に切替）
  --reboot                 完了後に再起動する
  --rollback <DIR>         バックアップDIRから設定ファイルを復元
                           （インストール済みパッケージは削除しない）
  --version                バージョン表示
  -h, --help               このヘルプ

言語:
  --language <keep|ja|en|コード|locale>
                           例: ja / en / ja_JP.UTF-8（既定: keep、--all では ja）
  --timezone <TZ>          例: Asia/Tokyo
  --keyboard <keep|jp|us>  キーボードレイアウト
  --console-english        tty1-6 だけ LANG=C.UTF-8 にする（コンソール文字化け対策）
  --no-console-english     上記を行わない
  --no-ime                 ibus-mozc を入れない

ネットワーク（netplan / renderer は networkd 固定）:
  --network <keep|dhcp|static|wifi-dhcp|wifi-static>
  --iface <IF>             対象インターフェース（省略時は自動検出）
  --address <IP/CIDR>      固定IP（static / wifi-static で必須）
  --gateway <IP>           デフォルトゲートウェイ（固定IPで必須）
  --dns <IP,IP,...>        DNSサーバー（固定IPでは推奨。省略時はゲートウェイ）
  --ssid <SSID>            Wi-Fi SSID（パスワードは対話入力か環境変数 WIFI_PASSWORD）
  --ipv6 <dhcp|off>        IPv6 の扱い（既定: DHCP系=dhcp、固定IP=off）
  --optional / --no-optional
                           netplan の optional（起動時にネットワーク待ちで止めないか）
  --network-apply <try|apply|none>
                           try=確認できなければ自動巻き戻し（対話時の既定）
                           apply=即時適用（--yes 時の既定） / none=ファイルだけ書く
  --keep-existing-netplan  既存の /etc/netplan/*.yaml を無効化しない（マージされる）
  --keep-cloud-init-network
                           cloud-init のネットワーク再生成を止めない
  --wait-online-timeout <秒>
                           systemd-networkd-wait-online の待ち時間を短縮（例: 5）
  --hostname <名前>        ホスト名を変更
  --install-ssh            openssh-server を入れて有効化

GUI:
  --gui <keep|none|lxqt|xfce|kde|gnome>
                           keep=触らない / none=GUIなし起動に切替（削除はしない）
                           lxqt=LXQt+SDDM（軽量・推奨）/ xfce=Xfce+LightDM
                           kde=KDE Plasma+SDDM / gnome=Ubuntu Desktop最小+GDM
                           ※ gnome は NetworkManager が入るため注意
                           ※ 26.04以降のGNOMEはWaylandのみ（Xorgセッションなし）
  --user <ユーザー>        GUI設定・自動ログインの対象（既定: sudo 実行ユーザー）
  --autologin              対象ユーザーを自動ログインにする（物理アクセス注意）
  --disable-sleep          sleep/suspend/hibernate を無効化
  --ignore-lid             ノートPCの蓋を閉じてもサスペンドしない
  --start-gui-now          完了後に graphical.target へ切り替える

例:
  sudo ./ubuntu-server-setup.sh
  sudo ./ubuntu-server-setup.sh --all --yes
  sudo ./ubuntu-server-setup.sh --language ja --timezone Asia/Tokyo \
       --keyboard jp --console-english --gui lxqt --ignore-lid --disable-sleep
  sudo ./ubuntu-server-setup.sh --network static --iface enp3s0 \
       --address 192.168.1.50/24 --gateway 192.168.1.1 --dns 192.168.1.1,1.1.1.1
  sudo ./ubuntu-server-setup.sh --network wifi-dhcp --ssid 'HomeWiFi'
  ./ubuntu-server-setup.sh --all --dry-run
EOF
}

# ---- 実行ヘルパー ----------------------------------------------------------
# コマンドを表示してから実行する。dry-run では表示のみ。
run() {
    printf '+ %s\n' "$*"
    [[ "$DRY_RUN" -eq 1 ]] && return 0
    "$@"
}
# 失敗しても警告で続行する版（systemd が居ない環境など）
run_warn() {
    printf '+ %s\n' "$*"
    [[ "$DRY_RUN" -eq 1 ]] && return 0
    "$@" || warn "失敗しました（続行します）: $*"
}

apt_install() {
    # $1 = recommends を付けるか (yes/no)、残り = パッケージ
    local recommends="$1"; shift
    if [[ "$DRY_RUN" -eq 0 ]]; then
        # バージョンでパッケージ名が変わっていたら、途中まで入れる前に止める
        local missing=() p cand
        for p in "$@"; do
            dpkg -s "$p" >/dev/null 2>&1 && continue
            cand="$(apt-cache policy "$p" 2>/dev/null | awk '/Candidate:/{print $2}')"
            [[ -z "$cand" || "$cand" == "(none)" ]] && missing+=("$p")
        done
        if [[ ${#missing[@]} -gt 0 ]]; then
            die "このUbuntu（${OS_VERSION:-不明}）で見つからないパッケージがあります: ${missing[*]}
apt-get update 済みか、universe リポジトリが有効かを確認してください。"
        fi
    fi
    local args=(apt-get install -y -o DPkg::Lock::Timeout=180)
    [[ "$recommends" == "no" ]] && args+=(--no-install-recommends)
    DEBIAN_FRONTEND=noninteractive run "${args[@]}" "$@" \
        || die "パッケージのインストールに失敗しました: $*
ネットワークが未設定なら、先に --network だけ実行するか --network-first を付けて再実行してください。"
}

# ---- バックアップ / ファイル書き込み ---------------------------------------
init_backup() {
    BACKUP_DIR="${BACKUP_BASE}/${TIMESTAMP}"
    if [[ "$DRY_RUN" -eq 1 ]]; then
        info "[dry-run] バックアップ先（予定）: ${BACKUP_DIR}"
        return 0
    fi
    install -d -m 700 "$BACKUP_DIR"
    {
        printf 'date: %s\n' "$(date -Is)"
        printf 'script: %s %s\n' "$SCRIPT_NAME" "$SCRIPT_VERSION"
        printf 'os: %s %s (%s)\n' "$OS_ID" "$OS_VERSION" "$OS_CODENAME"
        printf 'language=%s locale=%s timezone=%s keyboard=%s console_english=%s\n' \
            "$LANGUAGE" "$LOCALE" "$TIMEZONE" "$KEYBOARD" "$CONSOLE_ENGLISH"
        printf 'network=%s iface=%s address=%s gateway=%s dns=%s ssid=%s\n' \
            "$NETWORK" "$IFACE" "$ADDRESS" "$GATEWAY" "$DNS_SERVERS" "$WIFI_SSID"
        printf 'gui=%s user=%s autologin=%s hostname=%s\n' \
            "$GUI" "$TARGET_USER" "$AUTOLOGIN_USER" "$HOSTNAME_NEW"
        printf 'default-target-before: %s\n' "$(systemctl get-default 2>/dev/null || echo unknown)"
    } > "${BACKUP_DIR}/summary.txt"
    : > "${BACKUP_DIR}/created-files.txt"
    : > "${BACKUP_DIR}/disabled-netplan.txt"
    log "バックアップ先: ${BACKUP_DIR}"
}

backup_file() {
    local path="$1"
    [[ -e "$path" || -L "$path" ]] || return 0
    [[ -n "${BACKED_UP[$path]:-}" ]] && return 0
    BACKED_UP["$path"]=1
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log "[dry-run] 退避予定: ${path}"
        return 0
    fi
    mkdir -p "${BACKUP_DIR}$(dirname "$path")"
    cp -a "$path" "${BACKUP_DIR}${path}"
}

# write_file <path> <mode>  （標準入力から内容を受ける）
write_file() {
    local path="$1" mode="$2" content
    content="$(cat)"
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log "[dry-run] 書き込み予定: ${path} (mode ${mode})"
        if [[ -n "$WIFI_PASSWORD" ]] && command -v python3 >/dev/null 2>&1; then
            # パスワードを伏せ字にする（正規表現ではなく文字列置換）
            printf '%s\n' "$content" | WIFI_PASSWORD="$WIFI_PASSWORD" python3 -c '
import os, sys
pw = os.environ.get("WIFI_PASSWORD", "")
for line in sys.stdin:
    if pw:
        line = line.replace(pw, "********")
    sys.stdout.write("    | " + line)'
        elif [[ -n "$WIFI_PASSWORD" ]]; then
            log "    | (Wi-Fi パスワードを含むため内容表示を省略)"
        else
            printf '%s\n' "$content" | sed 's/^/    | /'
        fi
        return 0
    fi
    if [[ -e "$path" ]]; then
        backup_file "$path"
    else
        printf '%s\n' "$path" >> "${BACKUP_DIR}/created-files.txt"
    fi
    mkdir -p "$(dirname "$path")"
    printf '%s\n' "$content" > "$path"
    chmod "$mode" "$path"
    log "書き込み: ${path}"
}

# ---- 検証 ------------------------------------------------------------------
validate_ipv4() {
    local ip="$1" o1 o2 o3 o4 extra
    IFS=. read -r o1 o2 o3 o4 extra <<<"$ip"
    [[ -z "${extra:-}" ]] || return 1
    local o
    for o in "$o1" "$o2" "$o3" "$o4"; do
        [[ "$o" =~ ^(0|[1-9][0-9]{0,2})$ ]] || return 1
        (( o <= 255 )) || return 1
    done
}
validate_cidr() {
    local addr="$1" ip="${1%/*}" prefix="${1##*/}"
    [[ "$addr" == */* ]] || return 1
    validate_ipv4 "$ip" || return 1
    [[ "$prefix" =~ ^[0-9]{1,2}$ ]] && (( prefix <= 32 ))
}

detect_iface() {
    # デフォルトルートのデバイス → 最初の有線 → 最初の無線、の順
    local dev=""
    dev="$(ip -o route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
    if [[ -n "$dev" && -d "/sys/class/net/${dev}" ]]; then
        printf '%s\n' "$dev"; return 0
    fi
    local path name
    for path in /sys/class/net/*; do
        name="$(basename "$path")"
        [[ "$name" == "lo" ]] && continue
        [[ -d "${path}/wireless" ]] && continue
        printf '%s\n' "$name"; return 0
    done
    for path in /sys/class/net/*; do
        name="$(basename "$path")"
        [[ "$name" == "lo" ]] && continue
        printf '%s\n' "$name"; return 0
    done
    return 1
}

list_ifaces() {
    local path name kind state
    for path in /sys/class/net/*; do
        name="$(basename "$path")"
        [[ "$name" == "lo" ]] && continue
        kind="ethernet"; [[ -d "${path}/wireless" ]] && kind="wifi"
        state="$(cat "${path}/operstate" 2>/dev/null || echo unknown)"
        printf '  %-16s %-9s %s\n' "$name" "$kind" "$state"
    done
}

is_wifi_iface() { [[ -d "/sys/class/net/$1/wireless" ]]; }

yaml_quote() {
    # JSON 文字列は YAML の二重引用符文字列としてそのまま使える
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import json,sys; print(json.dumps(sys.argv[1], ensure_ascii=False))' "$1"
    else
        printf "'%s'\n" "${1//\'/\'\'}"
    fi
}

# ---- 対話 ------------------------------------------------------------------
prompt_default() {
    # $1=質問 $2=既定値 → 標準出力へ回答
    local q="$1" def="$2" ans=""
    printf '%s [%s]: ' "$q" "$def" >&2
    IFS= read -r ans || die "入力が終了しました"
    printf '%s\n' "${ans:-$def}"
}
prompt_choice() {
    # $1=質問 $2=既定値 $3..=選択肢
    local q="$1" def="$2"; shift 2
    local ans c
    while true; do
        ans="$(prompt_default "${q} (${*})" "$def")"
        for c in "$@"; do
            [[ "$ans" == "$c" ]] && { printf '%s\n' "$ans"; return 0; }
        done
        printf '選択肢の中から入力してください: %s\n' "$*" >&2
    done
}
prompt_yesno() {
    # $1=質問 $2=既定 (y/n) → 0=yes 1=no
    local ans
    ans="$(prompt_choice "$1" "$2" y n)"
    [[ "$ans" == "y" ]]
}

run_wizard() {
    WIZARD=1
    log "Ubuntu Server 初期設定ウィザード（Enter で既定値）"
    log ""
    info "現在の状態"
    show_current_state
    log ""

    LANGUAGE="$(prompt_choice "言語" "ja" ja en keep)"
    if [[ "$LANGUAGE" != "keep" ]]; then
        TIMEZONE="$(prompt_default "タイムゾーン" "Asia/Tokyo")"
        KEYBOARD="$(prompt_choice "キーボード" "jp" jp us keep)"
        if prompt_yesno "ttyコンソールだけ英語表示にして文字化けを防ぐ?" "y"; then
            CONSOLE_ENGLISH=1
        fi
    fi

    log ""
    log "ネットワークインターフェース:"
    list_ifaces
    NETWORK="$(prompt_choice "ネットワーク" "keep" keep dhcp static wifi-dhcp wifi-static)"
    if [[ "$NETWORK" != "keep" ]]; then
        local detected=""
        detected="$(detect_iface || true)"
        IFACE="$(prompt_default "インターフェース" "${detected:-eth0}")"
        if [[ "$NETWORK" == wifi-* ]]; then
            WIFI_SSID="$(prompt_default "Wi-Fi SSID" "")"
            [[ -n "$WIFI_SSID" ]] || die "SSID が空です"
        fi
        if [[ "$NETWORK" == *static ]]; then
            ADDRESS="$(prompt_default "固定IP (例 192.168.1.50/24)" "")"
            GATEWAY="$(prompt_default "ゲートウェイ" "")"
            DNS_SERVERS="$(prompt_default "DNS (カンマ区切り)" "$GATEWAY")"
        fi
        if prompt_yesno "起動時にネットワーク待ちで止まらないようにする (optional)?" "y"; then
            NETPLAN_OPTIONAL=1
        else
            NETPLAN_OPTIONAL=0
        fi
    fi
    if prompt_yesno "systemd-networkd-wait-online の待ちを5秒に短縮する?" "n"; then
        WAIT_ONLINE_TIMEOUT=5
    fi
    local cur_host
    cur_host="$(hostname 2>/dev/null || echo unknown)"
    HOSTNAME_NEW="$(prompt_default "ホスト名（変更しない場合はそのまま）" "$cur_host")"
    [[ "$HOSTNAME_NEW" == "$cur_host" ]] && HOSTNAME_NEW=""

    log ""
    GUI="$(prompt_choice "GUI" "lxqt" lxqt xfce kde gnome none keep)"
    if [[ "$GUI" != "keep" && "$GUI" != "none" ]]; then
        TARGET_USER="$(prompt_default "GUI対象ユーザー" "${SUDO_USER:-$(id -un)}")"
        if prompt_yesno "自動ログインにする?（電源を入れれば誰でもデスクトップに入れます）" "n"; then
            AUTOLOGIN_USER="$TARGET_USER"
        fi
    fi
    if prompt_yesno "スリープ/サスペンドを無効化する?" "y"; then DISABLE_SLEEP=1; fi
    if prompt_yesno "蓋を閉じてもサスペンドしない（ノートPCサーバー向け）?" "y"; then IGNORE_LID=1; fi
}

# ---- 現在の状態表示 ---------------------------------------------------------
show_current_state() {
    local pretty="unknown"
    [[ -r /etc/os-release ]] && pretty="$(. /etc/os-release; echo "${PRETTY_NAME:-unknown}")"
    log "OS            : ${pretty}"
    log "ホスト名      : $(hostname 2>/dev/null || echo unknown)"
    log "ロケール      : $(grep -E '^LANG=' /etc/default/locale 2>/dev/null || echo '未設定') (現在 LANG=${LANG:-未設定})"
    log "タイムゾーン  : $(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || echo unknown)"
    log "キーボード    : $(grep -E '^XKBLAYOUT=' /etc/default/keyboard 2>/dev/null || echo '未設定')"
    log "起動ターゲット: $(systemctl get-default 2>/dev/null || echo unknown)"
    local dm=""
    if [[ -L /etc/systemd/system/display-manager.service ]]; then
        dm="$(basename "$(readlink -f /etc/systemd/system/display-manager.service)")"
    fi
    log "表示マネージャ: ${dm:-なし}"
    log "SSH           : $(systemctl is-active ssh 2>/dev/null || true)"
    log "netplan       : $(ls /etc/netplan/*.yaml /etc/netplan/*.yml 2>/dev/null | tr '\n' ' ' || echo なし)"
    local nf perm
    shopt -s nullglob
    for nf in /etc/netplan/*.yaml /etc/netplan/*.yml; do
        perm="$(stat -c %a "$nf" 2>/dev/null || echo '?')"
        if [[ "$perm" != "600" && "$perm" != "640" ]]; then
            log "  注意: ${nf} の権限が ${perm} です（24.04以降 netplan が警告します。chmod 600 推奨）"
        fi
    done
    shopt -u nullglob
    log "インターフェース:"
    list_ifaces
    ip -brief address 2>/dev/null | sed 's/^/  /' || true
}

# ---- 計画の確定と検証 -------------------------------------------------------
finalize_plan() {
    # ロケール決定
    case "$LANGUAGE" in
        keep) LOCALE="" ;;
        ja)   LOCALE="ja_JP.UTF-8" ;;
        en)   LOCALE="en_US.UTF-8" ;;
        *_*.UTF-8) LOCALE="$LANGUAGE"; LANGUAGE="${LANGUAGE%%_*}" ;;
        [a-z][a-z]|[a-z][a-z][a-z])
            warn "言語コード '${LANGUAGE}' のロケール名が不明なため ${LANGUAGE}_${LANGUAGE^^}.UTF-8 と仮定します。うまくいかない場合は --language ja_JP.UTF-8 のように直接指定してください。"
            LOCALE="${LANGUAGE}_${LANGUAGE^^}.UTF-8" ;;
        *) die "--language の値が不正です: ${LANGUAGE}" ;;
    esac

    if [[ -n "$TIMEZONE" && ! -e "/usr/share/zoneinfo/${TIMEZONE}" ]]; then
        die "タイムゾーンが見つかりません: ${TIMEZONE}"
    fi
    case "$KEYBOARD" in keep|jp|us) ;; *) die "--keyboard は keep/jp/us のいずれかです" ;; esac
    case "$GUI" in keep|none|lxqt|xfce|kde|gnome) ;; *) die "--gui の値が不正です: ${GUI}" ;; esac
    case "$NETWORK" in keep|dhcp|static|wifi-dhcp|wifi-static) ;; *) die "--network の値が不正です: ${NETWORK}" ;; esac

    # 対象ユーザー
    if [[ -z "$TARGET_USER" ]]; then
        TARGET_USER="${SUDO_USER:-}"
        [[ -z "$TARGET_USER" || "$TARGET_USER" == "root" ]] && TARGET_USER="$(id -un)"
    fi
    if [[ -n "$AUTOLOGIN_USER" ]]; then
        TARGET_USER="$AUTOLOGIN_USER"
    fi
    if [[ "$GUI" != "keep" && "$GUI" != "none" ]] || [[ -n "$AUTOLOGIN_USER" ]]; then
        if ! getent passwd "$TARGET_USER" >/dev/null 2>&1; then
            if [[ "$DRY_RUN" -eq 1 ]]; then
                warn "ユーザー '${TARGET_USER}' がこのマシンに居ません（dry-run のため続行）"
            else
                die "ユーザー '${TARGET_USER}' が存在しません"
            fi
        fi
    fi

    # ネットワーク検証
    if [[ "$NETWORK" != "keep" ]]; then
        if [[ -z "$IFACE" ]]; then
            IFACE="$(detect_iface)" || die "インターフェースを自動検出できません。--iface で指定してください"
            log "インターフェース自動検出: ${IFACE}"
        fi
        if [[ ! -d "/sys/class/net/${IFACE}" ]]; then
            if [[ "$DRY_RUN" -eq 1 ]]; then
                warn "インターフェース '${IFACE}' がこのマシンにありません（dry-run のため続行）"
            else
                list_ifaces >&2
                die "インターフェース '${IFACE}' が存在しません"
            fi
        elif [[ "$NETWORK" == wifi-* ]] && ! is_wifi_iface "$IFACE"; then
            die "${IFACE} は Wi-Fi インターフェースではありません"
        elif [[ "$NETWORK" != wifi-* ]] && is_wifi_iface "$IFACE"; then
            die "${IFACE} は Wi-Fi です。--network wifi-dhcp / wifi-static を使ってください"
        fi
        if [[ "$NETWORK" == *static ]]; then
            validate_cidr "$ADDRESS" || die "--address は 192.168.1.50/24 の形式で指定してください: '${ADDRESS}'"
            validate_ipv4 "$GATEWAY" || die "--gateway が不正です: '${GATEWAY}'"
            [[ -z "$DNS_SERVERS" ]] && DNS_SERVERS="$GATEWAY"
        fi
        if [[ -n "$DNS_SERVERS" ]]; then
            local dns
            IFS=, read -ra dns_list <<<"$DNS_SERVERS"
            for dns in "${dns_list[@]}"; do
                validate_ipv4 "$dns" || die "--dns の値が不正です: '${dns}'"
            done
        fi
        if [[ "$NETWORK" == wifi-* ]]; then
            [[ -n "$WIFI_SSID" ]] || die "--ssid が必要です"
            if [[ -z "$WIFI_PASSWORD" ]]; then
                if [[ "$DRY_RUN" -eq 1 ]]; then
                    WIFI_PASSWORD="********"
                    warn "dry-run: Wi-Fi パスワードは未入力のため伏せ字で表示します"
                elif [[ -t 0 ]]; then
                    printf 'Wi-Fi パスワード (%s): ' "$WIFI_SSID" >&2
                    IFS= read -r -s WIFI_PASSWORD; printf '\n' >&2
                    [[ -n "$WIFI_PASSWORD" ]] || die "Wi-Fi パスワードが空です"
                else
                    die "Wi-Fi パスワードが必要です。環境変数 WIFI_PASSWORD で渡してください"
                fi
            fi
        fi
        [[ -z "$IPV6_MODE" ]] && { [[ "$NETWORK" == *static ]] && IPV6_MODE="off" || IPV6_MODE="dhcp"; }
        [[ -z "$NETPLAN_OPTIONAL" ]] && { [[ "$NETWORK" == wifi-* || "$NETWORK" == "dhcp" ]] && NETPLAN_OPTIONAL=1 || NETPLAN_OPTIONAL=0; }
        case "$IPV6_MODE" in dhcp|off) ;; *) die "--ipv6 は dhcp/off です" ;; esac
        if [[ -z "$NETWORK_APPLY" ]]; then
            if [[ "$ASSUME_YES" -eq 1 || ! -t 0 ]]; then NETWORK_APPLY="apply"; else NETWORK_APPLY="try"; fi
        fi
        case "$NETWORK_APPLY" in try|apply|none) ;; *) die "--network-apply は try/apply/none です" ;; esac
    fi

    if [[ -n "$HOSTNAME_NEW" ]]; then
        [[ "$HOSTNAME_NEW" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] \
            || die "ホスト名が不正です: ${HOSTNAME_NEW}"
    fi
    [[ "$WAIT_ONLINE_TIMEOUT" =~ ^[0-9]+$ ]] || die "--wait-online-timeout は秒数（整数）です"
}

show_plan() {
    info "実行計画"
    log "  言語          : ${LANGUAGE}${LOCALE:+ (${LOCALE})}"
    log "  タイムゾーン  : ${TIMEZONE:-変更しない}"
    log "  キーボード    : ${KEYBOARD}"
    log "  tty英語化     : $([[ $CONSOLE_ENGLISH -eq 1 ]] && echo する || echo しない)"
    log "  ネットワーク  : ${NETWORK}${IFACE:+ (${IFACE})}${ADDRESS:+ ${ADDRESS}}${GATEWAY:+ gw=${GATEWAY}}${WIFI_SSID:+ ssid=${WIFI_SSID}}"
    if [[ "$NETWORK" != "keep" ]]; then
        log "  netplan適用   : ${NETWORK_APPLY} / optional=$([[ $NETPLAN_OPTIONAL -eq 1 ]] && echo true || echo false) / IPv6=${IPV6_MODE}"
        if [[ "$KEEP_EXISTING_NETPLAN" -eq 0 ]]; then
            local existing
            existing="$(ls /etc/netplan/*.yaml /etc/netplan/*.yml 2>/dev/null | grep -v "^${NETPLAN_FILE}$" || true)"
            [[ -n "$existing" ]] && log "  既存netplan無効化: $(echo "$existing" | tr '\n' ' ')"
        fi
    fi
    log "  ホスト名      : ${HOSTNAME_NEW:-変更しない}"
    log "  GUI           : ${GUI}${TARGET_USER:+ (対象ユーザー: ${TARGET_USER})}"
    log "  自動ログイン  : ${AUTOLOGIN_USER:-しない}"
    log "  スリープ無効化: $([[ $DISABLE_SLEEP -eq 1 ]] && echo する || echo しない) / 蓋閉じ無視: $([[ $IGNORE_LID -eq 1 ]] && echo する || echo しない)"
    [[ "$WAIT_ONLINE_TIMEOUT" -gt 0 ]] && log "  wait-online   : ${WAIT_ONLINE_TIMEOUT}秒に短縮"
    [[ "$INSTALL_SSH" -eq 1 ]] && log "  SSH           : openssh-server を導入・有効化"
    [[ "$DRY_RUN" -eq 1 ]] && log "  ※ dry-run: 実際には何も変更しません"

    if [[ -n "$AUTOLOGIN_USER" ]]; then
        warn "自動ログインを有効にします。電源を入れれば誰でも ${AUTOLOGIN_USER} のデスクトップに入れます。"
    fi
    if [[ "$GUI" == "gnome" ]]; then
        warn "GNOME (ubuntu-desktop-minimal) は NetworkManager を連れてきます。netplan の renderer 指定と競合しないか、完了後の確認表示を見てください。"
        if version_ge "${OS_VERSION:-0}" "26.04"; then
            warn "Ubuntu 26.04以降のGNOMEはWaylandのみです（Xorgセッションはありません。X11アプリはXWayland経由）。"
        fi
    fi
    if [[ "$NETWORK" != "keep" && "$NETWORK_APPLY" != "none" ]]; then
        if [[ -n "${SSH_CONNECTION:-}" ]]; then
            warn "SSH 接続中です。IP が変わるとこの接続は切れます。${NETWORK_APPLY} モードの意味を確認してください（try は確認できなければ自動で戻ります）。"
        fi
        if ! systemctl is-active --quiet ssh 2>/dev/null && [[ "$INSTALL_SSH" -eq 0 ]]; then
            warn "SSH サービスが動いていないようです。ネットワーク変更後にリモートから入れなくなる可能性があります（--install-ssh も検討）。"
        fi
    fi
}

confirm_plan() {
    [[ "$DRY_RUN" -eq 1 || "$ASSUME_YES" -eq 1 ]] && return 0
    prompt_yesno "この内容で実行しますか?" "n" || die "中止しました"
}

# ---- 言語設定 ---------------------------------------------------------------
setup_language() {
    [[ "$LANGUAGE" == "keep" && -z "$TIMEZONE" && "$KEYBOARD" == "keep" && "$CONSOLE_ENGLISH" -eq 0 ]] && return 0
    info "言語・タイムゾーン・キーボード設定"

    local pkgs=(locales tzdata keyboard-configuration console-setup)
    if [[ "$LANGUAGE" != "keep" ]]; then
        pkgs+=("language-pack-${LANGUAGE}-base" "language-pack-${LANGUAGE}")
        if [[ "$LANGUAGE" == "ja" ]]; then
            pkgs+=(fonts-noto-cjk fonts-ipafont-gothic fonts-ipafont-mincho)
            if [[ "$IME" -eq 1 && "$GUI" != "none" && "$GUI" != "keep" ]]; then
                pkgs+=(ibus-mozc im-config)
            fi
        fi
    fi
    apt_install no "${pkgs[@]}"

    if [[ -n "$LOCALE" ]]; then
        run locale-gen "$LOCALE" en_US.UTF-8
        backup_file /etc/default/locale
        run update-locale "LANG=${LOCALE}" "LANGUAGE=${LANGUAGE}:en"
        log "システムロケール: LANG=${LOCALE}（再ログイン後に反映）"
    fi

    if [[ -n "$TIMEZONE" ]]; then
        if [[ "$DRY_RUN" -eq 0 ]] && command -v timedatectl >/dev/null 2>&1 \
           && timedatectl set-timezone "$TIMEZONE" 2>/dev/null; then
            printf '+ timedatectl set-timezone %s\n' "$TIMEZONE"
        else
            [[ "$DRY_RUN" -eq 1 ]] && log "+ timedatectl set-timezone ${TIMEZONE}（失敗時は /etc/localtime を直接設定）"
            if [[ "$DRY_RUN" -eq 0 ]]; then
                backup_file /etc/localtime
                backup_file /etc/timezone
                ln -sf "/usr/share/zoneinfo/${TIMEZONE}" /etc/localtime
                printf '%s\n' "$TIMEZONE" > /etc/timezone
            fi
        fi
        ensure_ntp
        log "タイムゾーン: ${TIMEZONE}"
    fi

    if [[ "$KEYBOARD" != "keep" ]]; then
        local layout model
        if [[ "$KEYBOARD" == "jp" ]]; then layout="jp"; model="jp106"; else layout="us"; model="pc105"; fi
        write_file /etc/default/keyboard 644 <<EOF
# Managed by ${SCRIPT_NAME}
XKBMODEL="${model}"
XKBLAYOUT="${layout}"
XKBVARIANT=""
XKBOPTIONS=""
BACKSPACE="guess"
EOF
        run_warn dpkg-reconfigure -f noninteractive keyboard-configuration
        run_warn setupcon --save-only
        if command -v localectl >/dev/null 2>&1; then
            run_warn localectl set-x11-keymap "$layout" "$model"
            # コンソール用キーマップ名は jp ではなく jp106
            local console_map="$layout"
            [[ "$layout" == "jp" ]] && console_map="jp106"
            run_warn localectl set-keymap "$console_map"
        fi
        log "キーボード: ${layout} (${model})"
    fi

    if [[ "$CONSOLE_ENGLISH" -eq 1 ]]; then
        write_file "$CONSOLE_LANG_FILE" 644 <<'EOF'
# 物理コンソール (tty1-6) は日本語フォントが無いため英語表示にする。
# SSH / GUI ターミナルではシステムロケールのまま。
case "$(tty 2>/dev/null)" in
    /dev/tty[1-6])
        export LANG=C.UTF-8
        export LANGUAGE=C
        ;;
esac
EOF
        # ~/.profile 等で LANG を直書きしていると profile.d が打ち消される
        local home_dir
        home_dir="$(getent passwd "$TARGET_USER" 2>/dev/null | cut -d: -f6 || true)"
        if [[ -n "$home_dir" && -f "${home_dir}/.profile" ]] \
           && grep -qE '^[[:space:]]*(export[[:space:]]+)?LANG=' "${home_dir}/.profile"; then
            warn "${home_dir}/.profile に LANG の直書きがあります。profile.d より後に読まれるため tty 英語化が効かない場合があります。その行を tty 条件分岐にするか削除してください。"
        fi
    fi
}

# NTP有効化: 26.04以降は chrony が既定、それ以前は systemd-timesyncd
ensure_ntp() {
    if [[ "$DRY_RUN" -eq 1 ]]; then
        if version_ge "${OS_VERSION:-0}" "26.04"; then
            log "+ systemctl enable --now chrony（chrony が無ければ timedatectl set-ntp true）"
        else
            log "+ timedatectl set-ntp true"
        fi
        return 0
    fi
    if systemctl list-unit-files chrony.service >/dev/null 2>&1 \
       && systemctl cat chrony.service >/dev/null 2>&1; then
        run_warn systemctl enable --now chrony
    else
        run_warn timedatectl set-ntp true
    fi
}

# ---- ホスト名 / SSH ---------------------------------------------------------
setup_hostname() {
    [[ -z "$HOSTNAME_NEW" ]] && return 0
    info "ホスト名変更: ${HOSTNAME_NEW}"
    backup_file /etc/hostname
    backup_file /etc/hosts
    run_warn hostnamectl set-hostname "$HOSTNAME_NEW"
    if [[ "$DRY_RUN" -eq 0 ]]; then
        printf '%s\n' "$HOSTNAME_NEW" > /etc/hostname
        if grep -qE '^127\.0\.1\.1[[:space:]]' /etc/hosts; then
            sed -i -E "s/^127\.0\.1\.1[[:space:]].*/127.0.1.1\t${HOSTNAME_NEW}/" /etc/hosts
        else
            printf '127.0.1.1\t%s\n' "$HOSTNAME_NEW" >> /etc/hosts
        fi
    else
        log "[dry-run] /etc/hostname と /etc/hosts の 127.0.1.1 行を ${HOSTNAME_NEW} に更新予定"
    fi
}

setup_ssh() {
    [[ "$INSTALL_SSH" -eq 0 ]] && return 0
    info "openssh-server 導入"
    apt_install no openssh-server
    run_warn systemctl enable --now ssh
}

# ---- GUI 設定 ---------------------------------------------------------------
display_manager_for() {
    case "$1" in
        lxqt|kde) echo sddm ;;
        xfce)     echo lightdm ;;
        gnome)    echo gdm3 ;;
        *)        echo "" ;;
    esac
}
session_for() {
    case "$1" in
        lxqt) echo lxqt ;;
        kde)  echo plasma ;;
        xfce) echo xfce ;;
        gnome) echo ubuntu ;;
        *)    echo "" ;;
    esac
}

setup_gui() {
    if [[ "$GUI" == "keep" ]]; then
        : # 触らない
    elif [[ "$GUI" == "none" ]]; then
        info "GUIなし起動に切り替え（パッケージは削除しません）"
        run_warn systemctl set-default multi-user.target
    else
        info "GUI 導入: ${GUI}"
        local dm pkgs=() recommends="no"
        dm="$(display_manager_for "$GUI")"
        case "$GUI" in
            lxqt)  pkgs=(lxqt sddm papirus-icon-theme qterminal) ;;
            xfce)  pkgs=(xfce4 xfce4-terminal lightdm lightdm-gtk-greeter) ;;
            kde)   pkgs=(kde-plasma-desktop sddm konsole) ;;
            gnome) pkgs=(ubuntu-desktop-minimal gdm3); recommends="yes" ;;
        esac
        # インストール中の表示マネージャ選択プロンプトを止める
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log "+ echo '${dm} shared/default-x-display-manager select ${dm}' | debconf-set-selections"
        else
            printf '%s shared/default-x-display-manager select %s\n' "$dm" "$dm" \
                | debconf-set-selections || true
        fi
        apt_install "$recommends" "${pkgs[@]}"
        run_warn systemctl enable --force "$dm"
        run_warn systemctl set-default graphical.target

        # LXQt 最小構成はアイコンテーマ未指定だとアイコンが出ない
        if [[ "$GUI" == "lxqt" && "$TARGET_USER" != "root" ]]; then
            setup_lxqt_icon_theme
        fi
        # IME を対象ユーザーに紐付け
        if [[ "$LANGUAGE" == "ja" && "$IME" -eq 1 && "$TARGET_USER" != "root" ]]; then
            if [[ "$DRY_RUN" -eq 1 ]] || command -v im-config >/dev/null 2>&1; then
                run_warn sudo -u "$TARGET_USER" im-config -n ibus
            fi
        fi
        if [[ -n "$AUTOLOGIN_USER" ]]; then
            setup_autologin "$dm"
        fi
    fi

    if [[ "$DISABLE_SLEEP" -eq 1 ]]; then
        info "スリープ/サスペンド無効化"
        run_warn systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target
    fi
    if [[ "$IGNORE_LID" -eq 1 ]]; then
        info "蓋閉じサスペンド無効化"
        write_file "$LID_CONF" 644 <<EOF
# Managed by ${SCRIPT_NAME}: ノートPCをサーバーとして使うため蓋閉じで止めない
[Login]
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
EOF
        log "反映には再起動（または systemd-logind の再起動）が必要です。セッションを落とさないため自動再起動はしません。"
    fi
}

setup_lxqt_icon_theme() {
    local home_dir conf
    home_dir="$(getent passwd "$TARGET_USER" 2>/dev/null | cut -d: -f6 || true)"
    [[ -n "$home_dir" ]] || home_dir="/home/${TARGET_USER}"
    conf="${home_dir}/.config/lxqt/lxqt.conf"
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log "[dry-run] ${conf} の [General] icon_theme=Papirus を設定予定"
        return 0
    fi
    backup_file "$conf"
    TARGET_CONF="$conf" python3 - <<'PYEOF'
import os, re
path = os.environ["TARGET_CONF"]
os.makedirs(os.path.dirname(path), exist_ok=True)
text = ""
if os.path.exists(path):
    with open(path, encoding="utf-8", errors="replace") as f:
        text = f.read()
if re.search(r"^icon_theme\s*=", text, re.M):
    text = re.sub(r"^icon_theme\s*=.*$", "icon_theme=Papirus", text, flags=re.M)
elif "[General]" in text:
    text = text.replace("[General]", "[General]\nicon_theme=Papirus", 1)
else:
    text = "[General]\nicon_theme=Papirus\n" + text
with open(path, "w", encoding="utf-8") as f:
    f.write(text)
PYEOF
    chown -R "${TARGET_USER}:" "${home_dir}/.config/lxqt"
    log "LXQt アイコンテーマ: Papirus (${conf})"
}

setup_autologin() {
    local dm="$1" session
    session="$(session_for "$GUI")"
    info "自動ログイン設定: ${AUTOLOGIN_USER} (${dm})"
    case "$dm" in
        sddm)
            write_file /etc/sddm.conf.d/10-autologin.conf 644 <<EOF
# Managed by ${SCRIPT_NAME}
[Autologin]
User=${AUTOLOGIN_USER}
Session=${session}.desktop
EOF
            ;;
        lightdm)
            write_file /etc/lightdm/lightdm.conf.d/10-autologin.conf 644 <<EOF
# Managed by ${SCRIPT_NAME}
[Seat:*]
autologin-user=${AUTOLOGIN_USER}
autologin-user-timeout=0
user-session=${session}
EOF
            ;;
        gdm3)
            backup_file /etc/gdm3/custom.conf
            if [[ "$DRY_RUN" -eq 1 ]]; then
                log "[dry-run] /etc/gdm3/custom.conf の [daemon] に AutomaticLoginEnable=true / AutomaticLogin=${AUTOLOGIN_USER} を設定予定"
            else
                mkdir -p /etc/gdm3
                [[ -f /etc/gdm3/custom.conf ]] || printf '[daemon]\n' > /etc/gdm3/custom.conf
                sed -i -E '/^#?[[:space:]]*AutomaticLoginEnable[[:space:]]*=/d; /^#?[[:space:]]*AutomaticLogin[[:space:]]*=/d' /etc/gdm3/custom.conf
                if grep -q '^\[daemon\]' /etc/gdm3/custom.conf; then
                    sed -i -E "s/^\[daemon\]/[daemon]\nAutomaticLoginEnable=true\nAutomaticLogin=${AUTOLOGIN_USER}/" /etc/gdm3/custom.conf
                else
                    printf '\n[daemon]\nAutomaticLoginEnable=true\nAutomaticLogin=%s\n' "$AUTOLOGIN_USER" >> /etc/gdm3/custom.conf
                fi
                log "書き込み: /etc/gdm3/custom.conf"
            fi
            ;;
    esac
}

# ---- ネットワーク設定 -------------------------------------------------------
generate_netplan_yaml() {
    local section="ethernets"
    [[ "$NETWORK" == wifi-* ]] && section="wifis"
    local dhcp4="true" dhcp6="true"
    [[ "$NETWORK" == *static ]] && dhcp4="false"
    [[ "$IPV6_MODE" == "off" ]] && dhcp6="false"
    local optional="false"
    [[ "$NETPLAN_OPTIONAL" -eq 1 ]] && optional="true"

    printf '# Managed by %s (%s)\n' "$SCRIPT_NAME" "$TIMESTAMP"
    printf 'network:\n'
    printf '  version: 2\n'
    printf '  renderer: networkd\n'
    printf '  %s:\n' "$section"
    printf '    %s:\n' "$IFACE"
    printf '      dhcp4: %s\n' "$dhcp4"
    printf '      dhcp6: %s\n' "$dhcp6"
    if [[ "$NETWORK" == *static ]]; then
        printf '      addresses:\n'
        printf '        - %s\n' "$ADDRESS"
        printf '      routes:\n'
        printf '        - to: default\n'
        printf '          via: %s\n' "$GATEWAY"
    fi
    if [[ -n "$DNS_SERVERS" ]]; then
        printf '      nameservers:\n'
        printf '        addresses: [%s]\n' "$(echo "$DNS_SERVERS" | sed 's/,/, /g')"
    fi
    printf '      optional: %s\n' "$optional"
    if [[ "$NETWORK" == wifi-* ]]; then
        printf '      access-points:\n'
        printf '        %s:\n' "$(yaml_quote "$WIFI_SSID")"
        printf '          password: %s\n' "$(yaml_quote "$WIFI_PASSWORD")"
    fi
}

setup_network() {
    if [[ "$WAIT_ONLINE_TIMEOUT" -gt 0 ]]; then
        info "systemd-networkd-wait-online を ${WAIT_ONLINE_TIMEOUT} 秒に短縮"
        local wait_online_bin="/usr/lib/systemd/systemd-networkd-wait-online"
        [[ -x "$wait_online_bin" ]] || wait_online_bin="/lib/systemd/systemd-networkd-wait-online"
        write_file "$WAIT_ONLINE_CONF" 644 <<EOF
# Managed by ${SCRIPT_NAME}
[Service]
ExecStart=
ExecStart=${wait_online_bin} --timeout=${WAIT_ONLINE_TIMEOUT}
EOF
        run_warn systemctl daemon-reload
    fi

    [[ "$NETWORK" == "keep" ]] && return 0
    info "ネットワーク設定: ${NETWORK} (${IFACE})"

    if [[ "$NETWORK" == wifi-* ]]; then
        apt_install no wpasupplicant
        if command -v rfkill >/dev/null 2>&1; then
            run_warn rfkill unblock wifi
        fi
    fi

    # 既存 netplan を無効化（マージで古い固定IP等が残るのを防ぐ）
    if [[ "$KEEP_EXISTING_NETPLAN" -eq 0 ]]; then
        local f
        shopt -s nullglob
        for f in /etc/netplan/*.yaml /etc/netplan/*.yml; do
            [[ "$f" == "$NETPLAN_FILE" ]] && continue
            backup_file "$f"
            if [[ "$DRY_RUN" -eq 1 ]]; then
                log "[dry-run] 無効化予定: ${f} -> ${f}.disabled-${TIMESTAMP}"
            else
                mv "$f" "${f}.disabled-${TIMESTAMP}"
                printf '%s\t%s\n' "$f" "${f}.disabled-${TIMESTAMP}" >> "${BACKUP_DIR}/disabled-netplan.txt"
                log "無効化: ${f} -> ${f}.disabled-${TIMESTAMP}"
            fi
        done
        shopt -u nullglob
    else
        warn "既存 netplan を残します。設定がマージされるため、古いアドレス等が残る場合があります。"
    fi

    # cloud-init が再起動時にネットワーク設定を書き戻すのを止める
    if [[ "$KEEP_CLOUD_INIT_NETWORK" -eq 0 && -d /etc/cloud ]]; then
        if ls /etc/netplan/50-cloud-init.yaml >/dev/null 2>&1 \
           || [[ -e "${BACKUP_DIR}/etc/netplan/50-cloud-init.yaml" ]] \
           || compgen -G "/etc/netplan/50-cloud-init.yaml.disabled-*" >/dev/null; then
            write_file "$CLOUD_INIT_NET_CONF" 644 <<EOF
# Managed by ${SCRIPT_NAME}: ネットワークは netplan (${NETPLAN_FILE}) で管理する
network: {config: disabled}
EOF
        fi
    fi

    generate_netplan_yaml | write_file "$NETPLAN_FILE" 600

    run netplan generate || die "netplan generate に失敗しました。${NETPLAN_FILE} を確認してください（旧設定は ${BACKUP_DIR} にあります）"

    case "$NETWORK_APPLY" in
        try)
            log ""
            log "netplan try を実行します。新しい設定で接続できたら Enter で確定、"
            log "何もしないと 120 秒後に自動で元の設定へ戻ります。"
            log "IP が変わる場合は、新しい IP で SSH し直してから Enter を押してください。"
            if [[ "$DRY_RUN" -eq 1 ]]; then
                log "+ netplan try --timeout=120"
            else
                netplan try --timeout=120 || die "netplan try が確定されませんでした（元の設定に戻っています）"
            fi
            ;;
        apply)
            run netplan apply || die "netplan apply に失敗しました。旧設定は ${BACKUP_DIR} にあります"
            ;;
        none)
            log "適用はしていません。'sudo netplan apply' または再起動で反映されます。"
            ;;
    esac
}

# ---- 完了確認 ---------------------------------------------------------------
verify_result() {
    info "完了確認"
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log "[dry-run] 実行後はロケール / タイムゾーン / IP / ルート / 起動ターゲット / 表示マネージャを表示します。"
        return 0
    fi
    show_current_state
    log "デフォルトルート:"
    ip route show default 2>/dev/null | sed 's/^/  /' || true
    local failed
    failed="$(systemctl --failed --no-legend 2>/dev/null | head -n 10 || true)"
    if [[ -n "$failed" ]]; then
        warn "失敗している systemd ユニットがあります:"
        printf '%s\n' "$failed" >&2
    fi
    if [[ "$GUI" == "gnome" ]]; then
        local nm_yaml
        nm_yaml="$(grep -l 'renderer: NetworkManager' /etc/netplan/*.yaml 2>/dev/null || true)"
        [[ -n "$nm_yaml" ]] && warn "NetworkManager を renderer にする netplan があります: ${nm_yaml}（意図と違う場合は中身を確認してください）"
    fi
    log ""
    log "バックアップ: ${BACKUP_DIR}"
    log "戻す場合    : sudo ./${SCRIPT_NAME} --rollback ${BACKUP_DIR}"
    if [[ "$GUI" != "keep" && "$GUI" != "none" && "$START_GUI_NOW" -eq 0 ]]; then
        log "GUI は再起動後に表示されます（今すぐ切り替えるなら --start-gui-now で再実行）。"
    fi
    if [[ "$LANGUAGE" != "keep" ]]; then
        log "言語設定は再ログイン後に反映されます。"
    fi
}

# ---- ロールバック -----------------------------------------------------------
do_rollback() {
    local dir="$ROLLBACK_DIR"
    [[ -d "$dir" ]] || die "バックアップDIRがありません: ${dir}"
    info "ロールバック: ${dir}"
    log "※ 設定ファイルのみ戻します。インストール済みパッケージは削除しません。"

    # このスクリプトが新規作成したファイルを削除
    if [[ -f "${dir}/created-files.txt" ]]; then
        local f
        while IFS= read -r f; do
            [[ -n "$f" ]] || continue
            if [[ "$DRY_RUN" -eq 1 ]]; then
                log "[dry-run] 削除予定: ${f}"
            else
                rm -f "$f" && log "削除: ${f}"
            fi
        done < "${dir}/created-files.txt"
    fi
    # 無効化した netplan を戻す
    if [[ -f "${dir}/disabled-netplan.txt" ]]; then
        local orig disabled
        while IFS=$'\t' read -r orig disabled; do
            [[ -n "$orig" ]] || continue
            if [[ "$DRY_RUN" -eq 1 ]]; then
                log "[dry-run] 復元予定: ${disabled} -> ${orig}"
            elif [[ -e "$disabled" ]]; then
                mv "$disabled" "$orig" && log "復元: ${orig}"
            fi
        done < "${dir}/disabled-netplan.txt"
    fi
    # バックアップコピーから復元（netplan 無効化分は上で処理済み）
    local src rel
    while IFS= read -r src; do
        rel="${src#"$dir"}"
        case "$rel" in
            /summary.txt|/created-files.txt|/disabled-netplan.txt) continue ;;
        esac
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log "[dry-run] 復元予定: ${src} -> ${rel}"
        else
            mkdir -p "$(dirname "$rel")"
            cp -a "$src" "$rel" && log "復元: ${rel}"
        fi
    done < <(find "$dir" -type f | sort)

    run_warn systemctl daemon-reload
    if compgen -G "/etc/netplan/*.yaml" >/dev/null; then
        run_warn netplan generate
        run_warn netplan apply
    fi
    local prev_target=""
    prev_target="$(grep -E '^default-target-before:' "${dir}/summary.txt" 2>/dev/null | awk '{print $2}' || true)"
    if [[ -n "$prev_target" && "$prev_target" != "unknown" ]]; then
        run_warn systemctl set-default "$prev_target"
    fi
    log "ロールバック完了。再起動で全て反映されます。"
}

# ---- 引数解析 ---------------------------------------------------------------
parse_args() {
    if [[ $# -eq 0 ]]; then
        if [[ -t 0 ]]; then
            WIZARD=1
        else
            usage >&2
            die "引数がありません（対話できない環境です）。--help を参照してください"
        fi
        return 0
    fi
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --wizard) WIZARD=1; shift ;;
            --all)
                ALL_PRESET=1
                LANGUAGE="ja"; TIMEZONE="Asia/Tokyo"; KEYBOARD="jp"
                CONSOLE_ENGLISH=1; GUI="lxqt"
                shift ;;
            --check) CHECK_ONLY=1; shift ;;
            --dry-run) DRY_RUN=1; shift ;;
            --yes) ASSUME_YES=1; shift ;;
            --force) FORCE=1; shift ;;
            --no-apt-update) NO_APT_UPDATE=1; shift ;;
            --network-first) NETWORK_FIRST=1; shift ;;
            --reboot) REBOOT_AFTER=1; shift ;;
            --rollback) ROLLBACK_DIR="${2:?--rollback にはDIRが必要です}"; shift 2 ;;
            --language) LANGUAGE="${2:?--language には値が必要です}"; shift 2 ;;
            --timezone) TIMEZONE="${2:?--timezone には値が必要です}"; shift 2 ;;
            --keyboard) KEYBOARD="${2:?--keyboard には値が必要です}"; shift 2 ;;
            --console-english) CONSOLE_ENGLISH=1; shift ;;
            --no-console-english) CONSOLE_ENGLISH=0; shift ;;
            --no-ime) IME=0; shift ;;
            --network) NETWORK="${2:?--network には値が必要です}"; shift 2 ;;
            --iface) IFACE="${2:?--iface には値が必要です}"; shift 2 ;;
            --address) ADDRESS="${2:?--address には値が必要です}"; shift 2 ;;
            --gateway) GATEWAY="${2:?--gateway には値が必要です}"; shift 2 ;;
            --dns) DNS_SERVERS="${2:?--dns には値が必要です}"; shift 2 ;;
            --ssid) WIFI_SSID="${2:?--ssid には値が必要です}"; shift 2 ;;
            --ipv6) IPV6_MODE="${2:?--ipv6 には値が必要です}"; shift 2 ;;
            --optional) NETPLAN_OPTIONAL=1; shift ;;
            --no-optional) NETPLAN_OPTIONAL=0; shift ;;
            --network-apply) NETWORK_APPLY="${2:?--network-apply には値が必要です}"; shift 2 ;;
            --keep-existing-netplan) KEEP_EXISTING_NETPLAN=1; shift ;;
            --keep-cloud-init-network) KEEP_CLOUD_INIT_NETWORK=1; shift ;;
            --wait-online-timeout) WAIT_ONLINE_TIMEOUT="${2:?--wait-online-timeout には秒数が必要です}"; shift 2 ;;
            --hostname) HOSTNAME_NEW="${2:?--hostname には値が必要です}"; shift 2 ;;
            --install-ssh) INSTALL_SSH=1; shift ;;
            --gui) GUI="${2:?--gui には値が必要です}"; shift 2 ;;
            --user) TARGET_USER="${2:?--user には値が必要です}"; shift 2 ;;
            --autologin) AUTOLOGIN_USER="__TARGET__"; shift ;;
            --disable-sleep) DISABLE_SLEEP=1; shift ;;
            --ignore-lid) IGNORE_LID=1; shift ;;
            --start-gui-now) START_GUI_NOW=1; shift ;;
            --version) echo "${SCRIPT_NAME} ${SCRIPT_VERSION}"; exit 0 ;;
            -h|--help) usage; exit 0 ;;
            *) usage >&2; die "不明なオプション: $1" ;;
        esac
    done
    if [[ "$AUTOLOGIN_USER" == "__TARGET__" ]]; then
        AUTOLOGIN_USER="${TARGET_USER:-${SUDO_USER:-$(id -un)}}"
    fi
}

# バージョン比較: $1 >= $2 なら 0（例: version_ge 24.04 22.04）
version_ge() {
    local a_major="${1%%.*}" a_minor="${1##*.}" b_major="${2%%.*}" b_minor="${2##*.}"
    a_minor="${a_minor%%[^0-9]*}"; b_minor="${b_minor%%[^0-9]*}"
    [[ "$a_major" =~ ^[0-9]+$ && "$b_major" =~ ^[0-9]+$ ]] || return 1
    a_minor="${a_minor:-0}"; b_minor="${b_minor:-0}"
    if [[ "$a_major" -ne "$b_major" ]]; then
        [[ "$a_major" -gt "$b_major" ]]
    else
        [[ "$((10#$a_minor))" -ge "$((10#$b_minor))" ]]
    fi
}

detect_os() {
    if [[ -r /etc/os-release ]]; then
        OS_ID="$(. /etc/os-release; echo "${ID:-}")"
        OS_VERSION="$(. /etc/os-release; echo "${VERSION_ID:-}")"
        OS_CODENAME="$(. /etc/os-release; echo "${VERSION_CODENAME:-}")"
    fi
}

check_os() {
    detect_os
    local supported=0
    if [[ "$OS_ID" == "ubuntu" ]] && version_ge "${OS_VERSION:-0}" "22.04"; then
        supported=1
    fi
    if [[ "$supported" -eq 0 ]]; then
        local msg="このスクリプトは Ubuntu 22.04 以降（24.04 / 26.04 LTS 推奨）向けです（検出: ${OS_ID:-unknown} ${OS_VERSION:-unknown}）"
        if [[ "$CHECK_ONLY" -eq 1 || "$DRY_RUN" -eq 1 ]]; then
            warn "${msg}。表示のみ続行します。"
        elif [[ "$FORCE" -eq 1 ]]; then
            warn "${msg}。--force のため続行します。"
        else
            die "${msg}。実行する場合は --force を付けてください"
        fi
        return 0
    fi
    # LTS（偶数年.04）以外・未検証の将来版は注意だけ出す
    local major="${OS_VERSION%%.*}" minor="${OS_VERSION##*.}"
    if [[ "$minor" != "04" || $((major % 2)) -ne 0 ]]; then
        warn "Ubuntu ${OS_VERSION} はLTSではありません。パッケージ名などが変わっている可能性があります。"
    elif version_ge "$OS_VERSION" "28.04"; then
        warn "Ubuntu ${OS_VERSION} は未検証の将来版です。--dry-run で内容を確認してから実行してください。"
    fi
}

main() {
    parse_args "$@"

    # root へ昇格（dry-run / check は不要）。ウィザード前に行い、入力を失わない。
    if [[ "$DRY_RUN" -eq 0 && "$CHECK_ONLY" -eq 0 && "$(id -u)" -ne 0 ]]; then
        command -v sudo >/dev/null 2>&1 || die "root 権限が必要です。sudo で実行してください"
        log "sudo で再実行します..."
        exec sudo "$0" "$@"
    fi

    check_os

    if [[ "$CHECK_ONLY" -eq 1 ]]; then
        info "現在の状態（変更なし）"
        show_current_state
        exit 0
    fi

    if [[ -n "$ROLLBACK_DIR" ]]; then
        if [[ "$ASSUME_YES" -eq 0 && "$DRY_RUN" -eq 0 ]]; then
            prompt_yesno "${ROLLBACK_DIR} から設定を復元しますか?" "n" || die "中止しました"
        fi
        do_rollback
        exit 0
    fi

    [[ "$WIZARD" -eq 1 ]] && run_wizard

    finalize_plan
    show_plan
    confirm_plan
    init_backup

    # apt 更新は一度だけ（何かインストールする場合のみ）
    local needs_apt=0
    [[ "$LANGUAGE" != "keep" || -n "$TIMEZONE" || "$KEYBOARD" != "keep" ]] && needs_apt=1
    [[ "$GUI" != "keep" && "$GUI" != "none" ]] && needs_apt=1
    [[ "$NETWORK" == wifi-* ]] && needs_apt=1
    [[ "$INSTALL_SSH" -eq 1 ]] && needs_apt=1
    if [[ "$needs_apt" -eq 1 && "$NO_APT_UPDATE" -eq 0 ]]; then
        info "パッケージリスト更新"
        DEBIAN_FRONTEND=noninteractive run apt-get update -o DPkg::Lock::Timeout=180 \
            || die "apt-get update に失敗しました。ネットワーク/DNS を確認してください（先にネットワークだけ設定する場合は --network ... を単独実行）"
    fi

    if [[ "$NETWORK_FIRST" -eq 1 ]]; then
        setup_network
        setup_language
        setup_hostname
        setup_ssh
        setup_gui
    else
        # ダウンロードを旧ネットワークで済ませ、切替は最後
        setup_language
        setup_hostname
        setup_ssh
        setup_gui
        setup_network
    fi

    if [[ "$START_GUI_NOW" -eq 1 && "$GUI" != "keep" && "$GUI" != "none" ]]; then
        info "graphical.target へ切り替え"
        run_warn systemctl isolate graphical.target
    fi

    verify_result

    if [[ ${#WARNINGS[@]} -gt 0 ]]; then
        log ""
        log "警告の再掲:"
        printf '  - %s\n' "${WARNINGS[@]}"
    fi

    if [[ "$REBOOT_AFTER" -eq 1 && "$DRY_RUN" -eq 0 ]]; then
        info "再起動します"
        run systemctl reboot
    elif [[ "$DRY_RUN" -eq 0 && "$ASSUME_YES" -eq 0 && -t 0 ]]; then
        if prompt_yesno "今すぐ再起動しますか?" "n"; then
            run systemctl reboot
        fi
    fi
}

main "$@"
