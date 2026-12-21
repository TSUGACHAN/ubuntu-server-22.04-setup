# Ubuntu Server 初期設定スクリプト

Ubuntu Server の言語設定・ネットワーク設定・GUI設定をまとめて行うスクリプトです。

- `ubuntu-server-setup.sh`（v2.0.0）: Ubuntu 22.04 / 24.04 / 26.04 LTS 対応
  （24.04以降の通常リリースも可）。バージョンを自動判定します。**推奨**
- `ubuntu-server-setup.sh`（v1.0.0）: 22.04専用の旧版

- 日本語化（ロケール / 言語パック / フォント / ibus-mozc）、タイムゾーン、キーボード
- 物理コンソール（tty1-6）だけ英語表示にして文字化けを回避
- ネットワーク：既存維持 / DHCP / 固定IP / Wi-Fi（netplan、renderer は networkd）
- GUI：LXQt / Xfce / KDE Plasma / GNOME / なし、自動ログイン、蓋閉じ・スリープ無効化
- 変更前バックアップと `--rollback`、`--dry-run`、`--check` 付き

## 取得と実行

`curl ... | sudo bash` のような直接実行はせず、ダウンロードして
チェックサムを確認してから実行してください。

```bash
curl -fsSL -o ubuntu-server-setup.sh https://raw.githubusercontent.com/TSUGACHAN/ubuntu-server-22.04-setup/main/ubuntu-server-setup.sh
curl -fsSL -o SHA256SUMS https://raw.githubusercontent.com/TSUGACHAN/ubuntu-server-22.04-setup/main/SHA256SUMS
sha256sum -c SHA256SUMS --ignore-missing
chmod +x ubuntu-server-setup.sh

# 現在の状態だけ確認
./ubuntu-server-setup.sh --check

# 対話ウィザード
sudo ./ubuntu-server-setup.sh

# 推奨構成を一括適用
# （日本語・Asia/Tokyo・JPキーボード・tty英語化・ネットワーク維持・LXQt+SDDM）
sudo ./ubuntu-server-setup.sh --all --yes
```

## ネットワーク変更の例

```bash
# 固定IP
sudo ./ubuntu-server-setup.sh --all \
  --network static --iface enp3s0 \
  --address 192.168.1.50/24 \
  --gateway 192.168.1.1 \
  --dns 192.168.1.1,1.1.1.1

# Wi-Fi DHCP（パスワードは対話入力）
sudo ./ubuntu-server-setup.sh --all \
  --network wifi-dhcp --ssid 'HomeWiFi'
```

ネットワーク適用は対話時 `netplan try` が既定で、確認できなければ
120秒後に自動で元の設定へ戻ります。

## 注意

- 対象は Ubuntu Server 22.04 / 24.04 / 26.04 LTS です
  （それ以降も動く想定ですが、28.04以降は未検証の警告が出ます。
  20.04以前や他ディストリビューションは `--force` が必要）。
- 26.04以降は NTP が chrony 既定のため、そちらを有効化します。
  GNOME は Wayland のみです（Xorgセッションなし）。
- 変更前の設定は `/var/backups/ubuntu-server-setup/<日時>/` に退避され、
  `sudo ./ubuntu-server-setup.sh --rollback <DIR>` で戻せます
  （インストール済みパッケージは削除しません）。
- Wi-Fi パスワードは生成される netplan ファイル内に平文で入ります
  （ファイル権限 600）。
- 自動ログインを有効にすると、電源を入れれば誰でもそのユーザーの
  デスクトップに入れます。

詳しいオプションは `./ubuntu-server-setup.sh --help` を参照してください。
