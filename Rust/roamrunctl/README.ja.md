# roamrunctl

<p align="center"><a href="README.md">English</a> | 日本語</p>

`roamrunctl` は、[RoamRun](https://github.com/mh-mobile/RoamRun) に含まれるコマンドラインツールです。Linux、Windows、macOS で動き、実行するマシンに RoamRun や Xcode は要りません。用途は 2 つあります。

1. **手元のマシンから iPhone や iPad を操作する**（0.7.0 以降）。デバイスとペアリングしておけば、Tailscale 経由でスクリーンショットを撮ったり、アプリをインストールして起動したりできます。MCP サーバーとして動かすと、AI エージェントからタップ、スワイプ、文字入力、画面要素の取得もできます。
2. **離れた場所にあるマシンとデバイスのペアリングを仲介する**（`pair introduce`）。デバイスと同じ Wi-Fi にあるマシンが、ペアリングの通信を一時的に中継します。中継先は、離れた場所の Mac（0.5.0 以降）か、`roamrunctl` のあるマシン（0.7.0 以降）です。ペアリングを作って保存するのは、離れた側のマシンです。仲介する側は、通信の中身を読まずに渡し、何も保存しません。ただし、デバイス操作のペアリングでは、入力するコードが仲介する側に表示されます。仲介には、信頼できるマシンを使ってください。

## 必要なもの

- 関係するマシンとデバイスに [Tailscale](https://tailscale.com) が入っていて、接続されていること。コマンドで指定する名前は、iOS の「設定」に出るデバイス名ではなく、`tailscale status` に表示される Tailscale 上の名前です。複数のマシンを使う手順では、tailnet のアクセス制御で互いの通信が許可されている必要があります。
- iOS / iPadOS 27 以降の iPhone または iPad。デベロッパモードを有効にして Wi-Fi に接続し、起動後に一度ロックを解除しておきます。モバイル通信だけでは、新しい接続を受け付けません。
- `install` を使うなら、そのデバイス向けにビルドと署名が済んだ `.ipa` か `.app`。`roamrunctl` 自体はビルドも署名もしません。

動作を確認したのは、iOS 27.0 の iPhone 15 Pro です。iPad での動作と、Mac を一度も使わない構成は試していません。Apple Vision Pro も、`roamrunctl` では試していません。Vision Pro を離れた Mac とペアリングする手順は、RoamRun を入れた Mac どうしで動作を確かめてあり、[離れた Mac の手順](https://github.com/mh-mobile/RoamRun/blob/main/docs/far-mac.ja.md#apple-vision-pro) にあります。ほかに試していない構成は、[リファレンス](../../docs/roamrunctl-reference.ja.md#試していない構成)にまとめてあります。

## インストール

Linux（x86_64 / aarch64）では、次のコマンドで `~/.local/bin` に入ります。

```sh
mkdir -p ~/.local/bin
curl -fsSL "https://github.com/mh-mobile/RoamRun/releases/latest/download/roamrunctl-linux-$(uname -m).tar.gz" \
  | tar -xz -C ~/.local/bin --strip-components 1 "roamrunctl-linux-$(uname -m)/roamrunctl"
~/.local/bin/roamrunctl --version
```

`roamrunctl` だけで実行できない場合は、`~/.local/bin` を `PATH` に追加するか、以降のコマンドをフルパスで実行してください。

Windows では、PowerShell で次のように実行します。x86_64 の例です。

```powershell
irm https://github.com/mh-mobile/RoamRun/releases/latest/download/roamrunctl-windows-x86_64.zip -OutFile roamrunctl.zip
Expand-Archive -Force roamrunctl.zip .
.\roamrunctl-windows-x86_64\roamrunctl.exe --version
```

ARM 版の Windows では、ダウンロードするファイル名と実行ファイルのパスの `x86_64` を、どちらも `aarch64` に変えてください。バイナリにコード署名はありません。以降のコマンドは、この実行ファイルのパスで実行するか、フォルダを `PATH` に追加して実行します。

macOS では、次のコマンドで `~/.local/bin` に入ります。Apple シリコンの例です。

```sh
mkdir -p ~/.local/bin && cd "$(mktemp -d)"
curl -fsSLO https://github.com/mh-mobile/RoamRun/releases/latest/download/roamrunctl-macos-aarch64.tar.gz
curl -fsSL https://github.com/mh-mobile/RoamRun/releases/latest/download/roamrunctl-SHA256SUMS \
  | shasum -a 256 -c --ignore-missing \
  && tar -xzf roamrunctl-macos-aarch64.tar.gz -C ~/.local/bin --strip-components 1 roamrunctl-macos-aarch64/roamrunctl
~/.local/bin/roamrunctl --version
```

`shasum` がアーカイブをリリースの `roamrunctl-SHA256SUMS` と照合し、一致したときだけ `tar` が取り出します。Intel の Mac では、3 か所の `aarch64` を `x86_64` に変えてください。Linux と同じく、`~/.local/bin` を `PATH` に追加するか、フルパスで実行します。バイナリには Developer ID の署名も公証もありません。`curl` でダウンロードした場合は、アーカイブと取り出したファイルのどちらにも `com.apple.quarantine` 属性は付かず、そのまま実行できます。この属性を手でアーカイブに付けて試したところ、`tar` で取り出したバイナリにも付きました。macOS 27 の Apple シリコンの Mac では、どちらのバイナリも起動したとたんに終了させられました（終了ステータス 137）。バイナリに `xattr -d com.apple.quarantine` を実行したあとは、実行できました。上の手順で入れた場合は、`xattr -d com.apple.quarantine ~/.local/bin/roamrunctl` です。ブラウザでのダウンロードは試していません。

Homebrew では、macOS でも Linux でも、次のコマンドでインストールできます。`roamrunctl` はソースからビルドされます。

```sh
brew install mh-mobile/tap/roamrunctl
```

Rust 1.89 以降があれば、リリースのタグからビルドできます。

```sh
cargo install --locked --git https://github.com/mh-mobile/RoamRun --tag vX.Y.Z roamrunctl
```

`vX.Y.Z` はリリースのタグに置き換えます。アーカイブとチェックサム（`roamrunctl-SHA256SUMS`）は[リリースページ](https://github.com/mh-mobile/RoamRun/releases)にあります。同じペアリングに関わるマシンでは、RoamRun と `roamrunctl` のバージョンをそろえてください。

## Xcode のないマシンからデバイスを使う

ペアリングすると、秘密鍵を含むペアリング情報が保存されます。この鍵を使えて、デバイスに接続できる環境なら、だれでも画面を見たり操作したりできます。鍵の置き場所は 2 通りあります。デバイスを操作するマシンに置くか（**A**）、別のマシンに置いて、接続のたびに署名だけしてもらうか（**B**）です。

以降では、マシンを次のように呼びます。

| 呼び方 | 役割 |
|---|---|
| 操作マシン | `look`、`install`、`launch`、`mcp` を実行するマシン |
| 署名マシン | 秘密鍵を持ち、接続時の署名を代行するマシン（アプリのコード署名とは別の話です）。A では操作マシン自身が鍵を持つので、B でだけ登場します |
| 仲介マシン | デバイスと同じ Wi-Fi にあり、離れた場所の操作マシンのペアリングを仲介するマシン |

```mermaid
flowchart LR
  subgraph b["B：鍵を別のマシンに置く"]
    direction LR
    ub["操作マシン<br/>秘密鍵は持たない"] -->|"スクリーンショット、入力、インストール"| db["デバイス"]
    ub -.->|"接続のたびに<br/>署名を依頼"| kb["署名マシン<br/>鍵を持ち、sign を実行"]
  end
  subgraph a["A：操作マシンが鍵を持つ"]
    direction LR
    ua["操作マシン<br/>鍵を持つ"] -->|"スクリーンショット、入力、インストール"| da["デバイス"]
  end
```

**まずは A で始めてください。** B は、操作マシンに鍵を置きたくない場合（使い捨てのクラウド VM など）のための構成です。B で変わるのは秘密鍵の置き場所だけで、**操作マシン上のソフトウェアがデバイスにできる操作は、A と変わりません。**

ペアリングでは、デバイスにコードを入力します。**ペアリングのコマンドは、AI エージェントに実行させず、自分のターミナルで実行してください。** 以下の例に出てくる名前は、次のものを表します。実際の名前に読み替えてください。

| 例での名前 | 表すもの |
|---|---|
| `my-iphone` | デバイスの Tailscale 上の名前 |
| `home-pc` | デバイスと同じ Wi-Fi にあるマシンの Tailscale 上の名前 |
| `cloud-pc` | 離れた場所にあるマシンの Tailscale 上の名前 |
| `phone` | ペアリングしたデバイスに、このマシン上で付ける名前（`--as` で指定） |

### A：デバイスと同じ Wi-Fi にあるマシンでペアリングする

マシンがデバイスと同じ Wi-Fi にあり、その Wi-Fi 上で Tailscale がデバイスに IPv4 で直接つながっている必要があります（リレー経由では不可）。先に `tailscale ping my-iphone` で確かめてください。最後の行が `via DERP` ではなく、`via` に続けてローカルのアドレスが出ていれば問題ありません。

```sh
roamrunctl pair control --to my-iphone --as phone
```

実行すると、Wi-Fi 上に公開する名前（このマシンの Tailscale 上の名前）が表示されます。デバイスで**設定 > プライバシーとセキュリティ > デベロッパモード**を開いてその名前を選び、ターミナルに表示されたコードを入力します。ペアリングが済むと、Tailscale 経由の接続を確認してから鍵が保存され、完了が表示されます。

ペアリング中は、デバイスからこのマシンへ TCP 接続が張られます。コマンドの出力に、ポート番号とデバイスの Wi-Fi 上のアドレスが表示されます。このマシンのファイアウォールが外からの接続を止めている場合は、そのアドレスからそのポートへの接続を許可してください。詳しくは[ポートとファイアウォール](../../docs/roamrunctl-reference.ja.md#ポートとファイアウォール)を参照してください。

### A：別のネットワークにあるマシンでペアリングする

操作マシン（`cloud-pc`）がデバイスと別の場所にある場合は、デバイスと同じ Wi-Fi にある仲介マシン（`home-pc`）に、一度だけ仲介してもらいます。

**前提条件：** この手順と、後述の Introducer アプリを使う手順では、デバイスが過去に一度は（Xcode を入れた Mac などと）ペアリングしている必要があります。一度ペアリングしたデバイスは、仲介で使うサービスを Wi-Fi 上で公開し始めるためです。一度もペアリングしていないデバイスは、まずデバイスと同じ Wi-Fi にあるマシンで一度ペアリングしてください。

```sh
# cloud-pc（離れた場所にある操作マシン）で
roamrunctl pair control --with home-pc --as phone

# home-pc（デバイスと同じ Wi-Fi にある仲介マシン）で
roamrunctl pair introduce --host cloud-pc --to my-iphone
```

`--host` には、デバイスとペアリングするマシン（ここでは操作マシン）を指定します。仲介マシン側の出力では、指定した操作マシンを「the host」と呼びます。2 つのコマンドはどちらを先に実行してもよく、それぞれ相手を最大 10 分待ちます。デバイスのデベロッパモードで `cloud-pc` を選び、コードを入力します。コードは両方のターミナルに表示されます。

```mermaid
sequenceDiagram
  participant U as 操作マシン（cloud-pc）
  participant N as 仲介マシン（home-pc）
  participant D as iPhone / iPad
  Note over N,D: どちらもデバイスの Wi-Fi にある
  N->>U: Tailscale 経由で、ペアリングに必要なデータを要求
  U->>N: データを返す
  N-->>D: cloud-pc をペアリング相手として公開（Bonjour）
  Note over D: デベロッパモードで cloud-pc を選ぶ
  D->>N: ペアリング用の TCP 接続を開く
  N->>U: その接続を Tailscale 経由で中継
  Note over U,N: 両方のターミナルにコードが出る
  Note over D: ここでコードを入力する
  U->>D: Tailscale 経由でペアリングを確かめる
  Note over U: 鍵を保存する
  Note over N: 何も保存しない。以後は不要
```

操作マシンでは、仲介マシンからの Tailscale 経由の TCP 接続を、ポート 41830 と、ペアリング中に表示されるもう 1 つのポートで受け付けられるようにしておきます。仲介マシン側は、自分が表示したポートでデバイスからの接続を受け付けます。仲介マシンから 2 つ目のポートに届かないときは、Wi-Fi 上に公開を始める前にそう表示されます。詳しくは[ポートとファイアウォール](../../docs/roamrunctl-reference.ja.md#ポートとファイアウォール)を参照してください。

仲介は、デバイス自身に任せることもできます。それには [Introducer アプリ](https://github.com/mh-mobile/RoamRun/tree/main/iOS)を使います（Xcode でソースからビルドするアプリで、App Store にはありません）。この場合、仲介マシンは要りません。操作マシンで `roamrunctl pair control --with my-iphone --as phone` を実行し、アプリに操作マシンの Tailscale 上の名前を入力します。

### ペアリングしたデバイスを使う

```sh
roamrunctl devices                    # ここで使えるデバイスの一覧
roamrunctl look phone shot.png        # スクリーンショットを PNG で保存（長辺は最大 1280 ピクセル）
roamrunctl install phone App.ipa      # 署名済みの .app フォルダも指定できる。--launch で続けて起動する
roamrunctl launch phone com.example.App
```

このマシンからデバイスの登録を削除するには、`roamrunctl devices remove phone` を実行します。ペアリングそのものを取り消すには、デバイスのデベロッパモードの一覧からも、このマシンを削除してください。

### AI エージェントから使う（MCP）

`roamrunctl mcp` は、標準入出力で通信する MCP サーバーです。`mcpServers` の形式で設定するクライアントでは、次のように登録します。

```json
{
  "mcpServers": {
    "roamrunctl": {
      "command": "roamrunctl",
      "args": ["mcp"]
    }
  }
}
```

クライアントが `PATH` から `roamrunctl` を見つけられない場合は、実行ファイルのフルパスを指定してください。使えるツールは `devices`、`look`、`tap`、`swipe`、`pinch`、`elements`、`type`、`paste`、`press`、`install`、`install_status`、`launch` です。`pinch` は 2 本指の操作です（0.13.0 以降）。2026-11-04 に、macOS の標準入出力の `mcp` から、開いた状態の iPhone Duo 1 台で、Google マップと写真で試しました。Linux と Windows、`mcp --http` では試していません。0.8.0 以降、`install` は、インストールを始めた時点で答えます。終わったかどうかは `install_status` が答え、それまでは、そのデバイスへのほかの呼び出しに「インストール中」と答えます。

`tap`、`swipe`、`pinch`、`type`、`paste` は、先に `look` を呼んでおかないと実行できません。そのとき、`look` が答えた id を渡します（`"look": 12`。0.8.0 以降）。`look` が使えるのは 60 秒の間で、そのデバイスの最新の `look` である間だけです。どのエージェントのものでも、あとにほかの `look` があれば（失敗したものも含む）、その `look` は使えなくなります。同じデバイスに `press`、`elements`、`install`、`launch` があった場合も同じです。`tap`、`swipe`、`pinch` に使えるのは 1 回だけです。`tap`、`swipe`、`pinch`、`type`、`paste` のどれかに使ったあとは、次の `tap`、`swipe`、`pinch` に新しい `look` が要ります。一方、`type` と `paste` には続けて使えるので、`look` → 入力欄を `tap` → `type` の流れは `look` 1 回で済みます。PNG の `look`（下記）のあとに向きが変わったとデバイスから通知された場合も、`tap`、`swipe`、`pinch` は拒否されます。デバイスに届いたかどうか分からない失敗があったときも、その `look` は使えなくなります。
macOS では（0.11.0 以降）、`look` はデバイスの画面のストリームから画面を取ります。iPhone Duo を LAN の中で使い、写真を表示した画面では、同じ画面の PNG に 10〜36 秒かかったところで、約 1.2 秒でした。その間、デバイスには画面共有として表示され、デバイスを使っている人にも見えます。最後の `look` か操作から約 5 秒たつまで続き、アプリによっては音が聞こえなくなります。電話や VoIP の通話中はデバイスがストリームを断り（VoIP の通話中に確認）、`look` はデバイスの PNG になります。`ROAMRUNCTL_LOOK=screenshot` を設定したときも PNG です。Linux と Windows では、いつも PNG で、画面共有のセッションは表示されません。詳しくは[リファレンス](../../docs/roamrunctl-reference.ja.md#mcp-のツール)にあります。

#### HTTP で、離れた場所のエージェントから使う（0.8.0 以降）

HTTP でしかこのマシンに届かないエージェント（Tailnet に入れたクラウド環境のものなど）は、`roamrunctl mcp --http` で同じツールを使えます。起動と停止は、あなたが行います。

```sh
roamrunctl mcp --http 9090 --allow tag:codex phone
```

- このマシンの Tailscale の IPv4 アドレスだけで、指定したポートを待ち受けます。Ctrl-C で止まるまで動きます。エンドポイントは `http://<そのアドレス>:9090/mcp` です。クラウド環境の多くは MagicDNS を使えないので、名前ではなくアドレスを渡してください。
- `--allow` で、呼び出せる相手を指定します。タグの付いたマシンなら `tag:<名前>` です。クラウド環境のマシンには、渡した認証キーのタグが付きます。人が使うマシンなら、そのログイン名（`someone@example.com`）で指定します。呼び出しのたびに、相手が誰かを Tailscale に尋ねます（`tailscale whois`）。マシンの名前では指定できません。このマシン自身からの呼び出しは、トークンがない限り断ります。
- `--token-file <ファイル>` を付けると、どの要求にも `Authorization: Bearer <トークン>` が必要になります。ファイルは、あなただけが読めるものにしてください。トークンは 32 文字以上です。
- 一覧に出し、操作できるのは、指定したデバイスだけです。root では起動しません（Windows では確かめません）。
- `--allow-install` を付けると、`install` も使えます。先に `.ipa` を `http://<そのアドレス>:9090/upload` に送ります（`curl -T App.ipa`）。その答えにある `upload` の id と `sha256` を、`install` に渡します。大きさの上限は 1024 MiB で、`--max-upload <MiB>` で変えられます。保持するアップロードは 1 つで、インストールできるのは送った呼び出し元だけです。インストールが終わったとき、30 分使われなかったとき、Ctrl-C で止めたときに消します。どの呼び出し元からでも、次のアップロードが届き始めたときにも消します。このフラグがなければ、HTTP でのインストールはできません。CI のランナーなど、roamrunctl のあるマシンからは、`roamrunctl install phone App.ipa --relay <そのアドレス>:9090` を使えます。`--launch` も付けられます。アップロードからインストールの完了までを、このコマンドが待ちます。トークンは `ROAMRUNCTL_TOKEN` か `--token-file` で渡します。起動だけなら `roamrunctl launch phone <bundle id> --relay <そのアドレス>:9090` です。
- 画像や、入力・貼り付けした文字、アップロードした `.ipa` は、途中にあるものを通ります。クラウド環境のプロキシには、画像も文字もアップロードもトークンも見えます。

RoamRun が動いている Mac には、OTA のページに載せるビルドも渡せます。テスターは、そのページからインストールします。`roamrunctl ota App.ipa --server <Mac のアドレス>:9091` を使います（0.12.0 以降）。受け取るのは Mac の OTA server（`roamrun mcp --http <port> --allow <who> --allow-ota`）です。これは relay ではなく、relay ではこの操作はできません（[docs/ota.ja.md](../../docs/ota.ja.md#ci-のジョブから)）。

GitHub Actions のジョブからインストールして起動する手順は、[docs/ci.ja.md](../../docs/ci.ja.md) にあります。ランナーで roamrunctl を動かすやり方と、デバイスのそばのマシンでこのサーバーを動かして頼むやり方を載せています。Bitrise では、Step の [mh-mobile/bitrise-step-roamrun](https://github.com/mh-mobile/bitrise-step-roamrun) が、tailnet への参加からインストールと起動までを行います。roamrunctl 0.10.0 以降を使います。手順は [docs/bitrise.ja.md](../../docs/bitrise.ja.md) にあります。

HTTP プロキシを通してしか tailnet に届かないマシンでは、`ROAMRUNCTL_PROXY` にプロキシを指定します（0.10.0 以降）。たとえば、userspace で Tailscale を動かす Xcode Cloud のビルドでは、次のようにします。

```sh
tailscaled --tun=userspace-networking --outbound-http-proxy-listen=127.0.0.1:1056
export ROAMRUNCTL_PROXY=http://127.0.0.1:1056
```

すると、デバイスへの接続と relay への接続が、そのプロキシの `CONNECT` を通ります。`HTTPS_PROXY` などは読みません。Xcode Cloud については [docs/xcode-cloud.ja.md](../../docs/xcode-cloud.ja.md) にあります。細かいことは、[リファレンス](../../docs/roamrunctl-reference.ja.md#http-プロキシを通すroamrunctl_proxy)にあります。

エージェントに使い方を教える[スキル](https://github.com/mh-mobile/RoamRun/tree/main/skills/roamrunctl)も用意しています。スキルは `SKILL.md` というテキストファイル 1 つで、[リリースページ](https://github.com/mh-mobile/RoamRun/releases)のアーカイブに入っています（上の `curl` を使う手順では、バイナリしか取り出しません）。中身を読んでから、エージェントのスキルフォルダに `roamrunctl/SKILL.md` としてコピーしてください。削除するときは、その `roamrunctl` フォルダを消します。

GitHub から入れることもできます。`<version>` には、`roamrunctl --version` で表示されるバージョンを指定します。`#v…` を付けないと、その時点の `main` の内容が入ります。

```sh
npx skills add "mh-mobile/RoamRun#v<version>" --skill roamrunctl
```

スキルを入れても、MCP サーバーの登録や起動は行われません。

### 鍵のファイル（A）

A では、鍵は Linux と macOS なら `~/.config/roamrunctl/devices/phone.json` に保存されます。`$XDG_CONFIG_HOME` が絶対パスで設定されていれば、その下になります。Windows では `%LOCALAPPDATA%\roamrunctl\devices` です。Linux と macOS では、所有者だけが読めるファイルとして作られます。それでも、**そのユーザーの権限で動くプログラムなら、エージェントも含めて、暗号化していない鍵を使ってデバイスを操作できます。**

`pair control` に `--passphrase` を付けると、age で暗号化した `phone.age` として保存されます。パスフレーズは、次の 3 つの環境変数のうち、最初に設定されているものから取得します。順に `ROAMRUNCTL_PASSPHRASE_FILE`、`ROAMRUNCTL_PASSPHRASE_COMMAND`、`ROAMRUNCTL_PASSPHRASE` です。どれも設定されていなければ、ターミナルで入力を求めます。`mcp` は入力を求められないので、いずれかの設定が必要です。`mcp --http` は、起動するときにターミナルで入力を求めます。ファイルを暗号化しても、パスフレーズ自体を読めるソフトウェアからは守れません。環境変数から取得するパスフレーズは 1 つで、同じ環境で開く、暗号化したすべてのデバイスに使われます。たとえば、1 つの `mcp` サーバーは、すべてのデバイスに同じパスフレーズを使います。

### B：鍵を別のマシンに置く

B では、操作マシンは秘密鍵を持ちません。デバイスへの接続のたびに必要な署名は、署名マシンが代わりに行います。スクリーンショット、入力、インストールの通信は、A と同じく、操作マシンとデバイスの間で直接やり取りされます。

```sh
# home-pc（署名マシン。ペアリングのときはデバイスと同じ Wi-Fi にある）で
roamrunctl pair control --to my-iphone --as phone --passphrase
roamrunctl sign phone --for cloud-pc  # パスフレーズを入力し、実行したままにする

# cloud-pc（操作マシン）で
# 両方のマシンが同じ Tailscale ユーザーに属し、タグが付いていなければ、追加の設定は不要
roamrunctl devices
roamrunctl look phone
```

```mermaid
sequenceDiagram
  participant U as 操作マシン
  participant K as 署名マシン
  participant D as デバイス
  Note over K: デバイスとペアリング済みで、鍵を持っている
  Note over K: 操作マシン向けの sign を実行中
  U->>D: Tailscale 経由で接続を開く
  D->>U: 自分を証明し、鍵の証明を待つ
  U->>K: 署名を依頼（TCP 41831）
  K->>U: 署名を返す（秘密鍵は渡さない）
  U->>D: その署名で検証を完了
  Note over U,D: スクリーンショット、入力、インストールは直接やり取り
```

署名マシンは、操作マシンからの TCP 41831 への接続を受け付ける必要があります。操作マシンが署名マシンを自動で見つけられるのは、両方がオンラインで、タグが付いておらず、同じ Tailscale ユーザーのものである場合だけです。それ以外の場合は、初めて使う前に署名マシンを指定してください。該当するのは、次の場合です。

- どちらかのマシンにタグが付いている場合（クラウドの VM によくあります）
- 2 台が別の Tailscale ユーザーに属する場合
- 同じデバイス名で `sign` を実行できるマシンがほかにもある場合

指定するには、操作マシンで `export ROAMRUNCTL_SIGNER=home-pc` を実行します。PowerShell では `$env:ROAMRUNCTL_SIGNER = 'home-pc'` です。MCP では、MCP サーバーの環境変数に設定します。自動で見つける方法は実機で動作を確かめていますが、`ROAMRUNCTL_SIGNER` で指定する方法はまだ実機で試していません。

`sign` が動いている間は、操作マシン上のどのプログラムでもデバイスを操作できます。`sign` を止めると新しい接続には署名されなくなりますが、すでに開いている接続（動作中の MCP セッションなど）は切れません。開いている接続を使って新しいペアリングを作れるかどうかは試していません。そのため、B の構成なら新しいペアリングの作成を防げる、とは言えません。詳しくは[リファレンスの「B：署名と信頼関係」](../../docs/roamrunctl-reference.ja.md#b署名と信頼関係)を参照してください。

操作マシンで `roamrunctl devices remove phone` を実行しても、署名マシンにある鍵は消えません。`sign` がそのデバイスを対象にしている間は、操作マシンの一覧にもまた表示されます。

## 離れた場所のマシンとデバイスのペアリングを仲介する

`pair introduce` は、[A：別のネットワークにあるマシンでペアリングする](#a別のネットワークにあるマシンでペアリングする)で仲介マシンが実行したコマンドです。デバイスと同じ Wi-Fi で実行すると、`--host` で指定したマシンがデバイスとペアリングできるようになります。仲介した側には何も残りません。`--host` には、RoamRun を入れた Mac も指定できます。

```sh
# 仲介マシンで
roamrunctl pair introduce --host <相手のマシンの Tailscale 上の名前> --to my-iphone
```

ペアリングの種類は、相手のマシンで実行するコマンドによって決まります。

| 相手のマシンで実行するコマンド | できるペアリング |
|---|---|
| `roamrunctl pair control --with home-pc` | roamrunctl のデバイス操作（上の A） |
| `roamrun pair control --with home-pc`（RoamRun のアプリを開いておく） | RoamRun のデバイス操作 |
| `roamrun pair xcode --with home-pc`（Xcode の Device Hub で待機しておく） | Xcode |

表の上 2 行（デバイス操作）では、ペアリングのコードは仲介マシンのコマンドに表示されます。相手が `roamrunctl` のときは、相手側にも表示されます。Xcode の場合は、相手のマシンの **Device Hub > Pair Nearby Device** に表示されるコードを使います。このとき仲介マシンが標準出力に何を表示するか、終了コードごとに何をすればよいかは、[リファレンス](../../docs/roamrunctl-reference.ja.md#pair-introduce-のオプションと結果)にあります。Ctrl-C を押すと、仲介マシンは Wi-Fi 上への公開をやめます。

## リファレンスとセキュリティ

細かい決まりは、[リファレンス](../../docs/roamrunctl-reference.ja.md)にまとめてあります。時間制限、ポートとファイアウォール、パスフレーズ、鍵の取り込み、各ツールの正確な動作などです。うまくいかないときの対処と、試していない構成も載せています。セキュリティについては [SECURITY.md](https://github.com/mh-mobile/RoamRun/blob/main/SECURITY.md) も参照してください。
