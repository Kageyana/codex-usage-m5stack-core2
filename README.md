# M5Stack Core2 用 Codex・Claude Code 利用枠・PC センサーモニター

USB で接続した M5Stack Core2（320 × 240）に、Codex と Claude Code の利用枠、Windows PC のセンサー値を表示します。Windows 側の PowerShell ブリッジがローカルの `codex app-server`、Claude Code のサインイン情報、HWiNFO64 から値を取得し、表示に必要なデータを USB シリアルで送ります。Codex・Claude Code の認証は Windows PC 上で行います。

## 画面と操作

Core2 下部の **右（C）** で次の画面、**左（A）** で前の画面に切り替わります。画面は `CODEX USAGE` → `CLAUDE USAGE` → `PC SENSORS` の順に循環し、画面下部に A・C で移る先の画面名が表示されます。

| 画面 | 表示内容 |
| --- | --- |
| `CODEX USAGE` | 5時間枠と週間枠の残り割合、リセット時刻・残り時間、クレジット残高、プラン、更新時刻 |
| `CLAUDE USAGE` | Claude Code の5時間枠と週間枠の残り割合、リセット時刻・残り時間、モデル別の週間枠（Sonnet または Opus）、プラン、更新時刻 |
| `PC SENSORS` | CPU と GPU の温度・消費電力、電源ユニットの出力 |

どちらの画面にも USB の接続状態が表示され、ブリッジからの受信を確認すると `USB OK` に切り替わります。

`PC SENSORS` のタイル配置は次のとおりです。

| 段 | 左 | 右 |
| --- | --- | --- |
| 上段 | GPU 0 | GPU 1 |
| 下段 | CPU | PSU OUTPUT（電源出力） |

CPU・GPU のタイルには現在の温度（°C）と消費電力（W）、起動後に記録した最低・最高温度（`MIN` / `MAX`）を表示します。現在の温度に応じて、最低付近の青から中央付近の黄、最高付近の赤へ、背景色が約0.6秒かけて滑らかに変わります。現在の温度が取得できない場合や最低・最高温度が同じ場合は灰色です。電源出力タイルは固定色で、電源ユニットが PC に供給する電力を W で表示します。

GPU 名の `MEM` はメモリジャンクション温度、`CORE` はコア温度です。温度の種類が切り替わると、その GPU の最低・最高温度を記録し直します。取得できないセンサー値は `--` と表示します。

## 動作環境

- Windows 11 と Windows PowerShell 5.1 または PowerShell 7
- サインイン済みの Codex CLI または Windows 版 Codex デスクトップアプリ
- Claude の利用枠を表示する場合は、Claude.ai アカウント（Pro / Max）でサインイン済みの Claude Code
- M5Stack Core2 とデータ通信対応の USB ケーブル
- Python install manager が管理する Python 3.14 と PlatformIO Core（`python -m pip install platformio`）
- CPU・電源出力などを計測する場合は HWiNFO64

PlatformIO は [firmware/platformio.ini](firmware/platformio.ini) の設定に従い、M5Unified と ArduinoJson を取得します。ブリッジは PowerShell と .NET のシリアル通信機能を使います。

## セットアップ

以下のコマンドはリポジトリのルートで実行します。`COM3` は例です。ポートを指定する場合は、Windows のデバイス マネージャーで Core2 の USB シリアルポートを確認してください。

### 1. ファームウェアを書き込む

VS Code の PlatformIO で `firmware` フォルダーを開いて **Upload** を実行するか、次のコマンドを実行します。新しい端末で `python -m platformio --version` を実行して起動を確認できます。

```powershell
python -m platformio run -d firmware -t upload --upload-port COM3
```

ブリッジが COM ポートを使用中の場合は、先にそのブリッジを停止します。USB シリアルの既定速度は 115200 bps です。初期設定では PC からの受信を待つ間は液晶が消灯し、ブリッジからのデータを受信すると点灯します。

### 2. デモで表示を確認する

```powershell
.\bridge\run_bridge.ps1 -Demo
```

デモでは Codex・Claude Code とセンサーのサンプル値を表示します。A または C を押して、3つの画面を確認できます。自動検出で接続できない場合は `-Port COM3` のように USB シリアルポートを指定します。

### 3. 通常運転を開始する

```powershell
.\bridge\run_bridge.ps1
```

ブリッジは Core2 のポートを自動検出します。ポートを固定し、Codex の更新間隔を60秒にする場合は次のように実行します。

```powershell
.\bridge\run_bridge.ps1 -Port COM3 -Interval 60
```

Codex CLI を使う場合は `codex --version` で確認できます。`PATH` 上に `codex` がない場合、ブリッジはユーザー単位の Codex インストール先と Windows に登録された Codex デスクトップのパッケージも検索します。使用する実行ファイルを明示する場合は `-CodexBin` にパスを渡します。

コンソールから実行したブリッジは `Ctrl+C` で停止できます。タスク スケジューラから起動中の場合は、タスクを終了してから手動で起動すると COM ポートの競合を避けられます。

### 4. Windows ログオン時の自動起動

初回の通常起動で、現在の Windows ユーザー用に **Codex Usage M5Stack Core2** がタスク スケジューラへ登録されます。次回以降はログオンの30秒後に、初回の引数を使ってブリッジが起動します。タスクは実行時間の上限なしで動作し、失敗時は1分間隔で最大3回再起動します。

- 自動起動を止めるには、タスク スケジューラで該当タスクを無効にします。
- 登録を省いて手動で実行するには `-NoStartupRegistration` を付けます。`-Demo` でも登録処理は省かれます。
- ログオン後にセンサー値も自動で表示するには、HWiNFO64 の自動起動も同じ Windows ユーザーで設定します。

## Claude Code の利用枠

ブリッジは Claude Code がこの PC に保存したサインイン情報（`%USERPROFILE%\.claude\.credentials.json`、`CLAUDE_CONFIG_DIR` を設定している場合はその中の `.credentials.json`）からアクセストークンを読み、Claude Code の `/usage` と同じ利用枠エンドポイント（`https://api.anthropic.com/api/oauth/usage`）に問い合わせます。環境変数 `CLAUDE_CODE_OAUTH_TOKEN` があればそちらを優先します。トークンは Anthropic への問い合わせだけに使い、Core2 には送りません。

- このエンドポイントは公開ドキュメントのない API のため、将来の Claude Code の変更で取得できなくなる場合があります。
- 取得間隔は `-ClaudeInterval`（既定60秒、最小30秒）で変えられます。
- トークンの期限が5分以内に迫ると、ブリッジは裏で `claude -p /usage` を実行し、Claude Code 自身にトークンを更新させます。モデルへの問い合わせは行わないので、利用枠は消費しません。資格情報ファイルを書き換えるのは Claude Code だけなので、ふだん使う Claude Code のサインインには影響しません。
- 実行する Claude Code は `-ClaudeBin` で指定できます。省略時は PATH 上の `claude`、見つからなければ `%USERPROFILE%\.local\bin\claude.exe` を使います。
- 更新に失敗した場合は5分後に再試行します。サインイン自体の有効期限が切れた場合などは `Claude sign-in expired` と表示されるので、`claude` を起動して `/login` してください。
- `CLAUDE_CODE_OAUTH_TOKEN` を使っている場合は自動更新しません。
- サインインしていない場合や API キーだけで使っている場合は `Claude Code not signed in` と表示されます。

`seven_day_sonnet` が返されればその値を `SONNET WEEK` として、なければ `seven_day_opus` を `OPUS WEEK` として下段に表示します。

## HWiNFO64 の設定

HWiNFO64 を起動し、センサー設定の **HWiNFO Gadget** タブでガジェットへの出力を有効にします。表示したい項目を一つずつ選び、**Report value in Gadget** をオンにします。

| 表示したい値 | HWiNFO64 で選ぶ項目の例 |
| --- | --- |
| CPU 温度 | `CPU (Tctl/Tdie)`（AMD）、`CPU Package`（Intel） |
| CPU 消費電力 | `CPU パッケージ電力`、`CPU Package Power`、`CPU Package Power (SMU)` |
| GPU 温度 | `GPU メモリ ジャンクション温度`、`GPU Memory Junction Temperature`、`GPU 温度` |
| GPU 消費電力 | `GPU 電力`、`GPU Power` |
| 電源出力 | Corsair などの `PSU 電力 Out`、`PSU Power Out`、`PSU Power` |

ブリッジは起動中の HWiNFO64 がガジェットに公開した値を直接読み取ります。GPU のメモリジャンクション温度とコア温度の両方がある場合は、メモリジャンクション温度を優先します。CPU 温度だけが表示される場合は、CPU の電力項目も個別にガジェットへ登録してください。

ガジェットから取得できない GPU の項目は、NVIDIA ドライバーの `nvidia-smi` でコア温度や消費電力を補います。

## 起動オプション

| オプション | 動作 |
| --- | --- |
| `-Port COM3` | USB シリアルポートを指定。省略時は自動検出 |
| `-Baud 115200` | USB シリアルの通信速度。Core2 側の設定と合わせる |
| `-Interval 30` | Codex 利用枠の更新間隔（秒）。既定は30秒 |
| `-ReconnectInterval 2` | USB や Codex app-server の再接続間隔（秒）。既定は2秒 |
| `-CodexBin <パス>` | 使用する Codex 実行ファイルを指定 |
| `-ClaudeInterval 60` | Claude Code 利用枠の更新間隔（秒）。既定は60秒、最小30秒 |
| `-ClaudeBin <パス>` | サインイン情報の更新に使う Claude Code 実行ファイルを指定 |
| `-Demo` | サンプル値を表示 |
| `-NoStartupRegistration` | ログオンタスクの自動登録を省略 |

PC センサー値は約5秒ごとに取得します。HWiNFO 側の計測周期と、`-Interval` で設定する Codex 利用枠の周期は、それぞれ独立しています。

## 接続状態と再接続

ブリッジは接続中に約1秒ごとに生存確認を送ります。USB ケーブルを抜くと、ブリッジはポートを閉じて再接続を試みます。Core2 は30秒間データを受信できないとオフラインになり、既定では液晶が消灯します。次の受信で画面が点灯します。受信が途絶えたときは、Core2 側でも UART を再初期化します。

オフライン中も画面を点灯させるには、[firmware/src/main.cpp](firmware/src/main.cpp) の `SLEEP_DISPLAY_ON_DISCONNECT` を `false` にします。オフライン時に Core2 の電源を切る場合は `POWER_OFF_ON_DISCONNECT` を `true` にします。後者の既定値は `false` です。

Codex app-server の停止や利用枠取得エラーが発生すると、ブリッジは実行ファイルを探し直して app-server に再接続します。初期化は `initialize`、`initialized` の順に行い、利用枠は `account/rateLimits/read` で取得します。

ブリッジは `windowDurationMins` が300分の枠を5時間枠、10080分の枠を週間枠として識別します。利用枠が報告されない場合は `Not reported by Codex` と表示します。クレジット残高は最も近い整数に丸め、無制限の場合は `UNLIMITED`、残高が取得できない場合は `--` と表示します。

## シリアル通信の形式

1行に1個の JSON オブジェクトを送ります。以下の利用枠メッセージは読みやすく整形しています。

```json
{
  "type": "codex_usage",
  "ok": true,
  "updated": "14:27:12",
  "plan": "plus",
  "fiveHour": {
    "available": true,
    "remainingPercent": 82,
    "usedPercent": 18,
    "resetAt": 1789288920,
    "resetText": "18:34",
    "resetInText": "4h 6m"
  },
  "weekly": {
    "available": true,
    "remainingPercent": 63,
    "usedPercent": 37,
    "resetAt": 1789728000,
    "resetText": "09/21 05:00",
    "resetInText": "2d 14h"
  },
  "credits": {
    "available": true,
    "unlimited": false,
    "balance": "1240"
  }
}
```

Claude Code の利用枠は `claude_usage` で送ります。`fiveHour`・`weekly`・`modelWeekly` の形式は Codex と同じで、取得に失敗した場合は `ok: false` と `error` を送ります。

```json
{"type":"claude_usage","ok":true,"updated":"14:27:12","plan":"max","fiveHour":{"available":true,"remainingPercent":73,"usedPercent":27,"resetAt":1789281660,"resetText":"16:41","resetInText":"2h 41m"},"weekly":{"available":true,"remainingPercent":56,"usedPercent":44,"resetAt":1789560000,"resetText":"09/14 19:00","resetInText":"3d 5h"},"modelLabel":"SONNET WEEK","modelWeekly":{"available":true,"remainingPercent":88,"usedPercent":12,"resetAt":1789560000,"resetText":"09/14 19:00","resetInText":"3d 5h"}}
```

センサー値は `pc_sensors` で送ります。取得できない値は `null` です。GPU の `temperatureKind` が付く場合、その値は `memory` または `core` です。

```json
{"type":"pc_sensors","cpu":{"temperatureC":52,"powerW":47.6},"gpu0":{"temperatureC":76,"temperatureKind":"memory","powerW":39.2},"gpu1":null,"psuOutputW":158.9}
```

生存確認は `{"type":"codex_heartbeat"}` を送ります。

## リポジトリ構成と検証

| ファイル | 役割 |
| --- | --- |
| [bridge/run_bridge.ps1](bridge/run_bridge.ps1) | ブリッジの起動とログオンタスクの登録 |
| [bridge/codex_usage_bridge.ps1](bridge/codex_usage_bridge.ps1) | Codex 利用枠の取得、シリアル送信、再接続 |
| [bridge/claude_usage.ps1](bridge/claude_usage.ps1) | Claude Code 利用枠の取得 |
| [bridge/pc_sensors.ps1](bridge/pc_sensors.ps1) | HWiNFO・NVIDIA からのセンサー値の取得 |
| [firmware/src/main.cpp](firmware/src/main.cpp) | Core2 の画面表示とボタン操作 |
| [tests/test_bridge.ps1](tests/test_bridge.ps1) | ブリッジのセルフテスト |

```powershell
powershell -NoProfile -File .\tests\test_bridge.ps1
python -m platformio run -d firmware
```
