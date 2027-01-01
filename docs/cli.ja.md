# `roamrun` コマンド

<p align="center"><a href="cli.md">English</a> | 日本語</p>

ブリッジと Xcode に使う `roamrun` コマンドの細かい動作です。デバイス操作のコマンドは [device-control.ja.md](device-control.ja.md) にあります。よく使うものだけなら、[README](../README.ja.md#コマンド)で足ります。

RoamRun の実行ファイルは、`roamrun` コマンドとしても使えます。SSH 越しの操作や、スクリプトで使うためのものです。

```sh
roamrun devices               # 保存したデバイス（名前、UDID、id）と状態
roamrun up <name>             # ブリッジを始めて、進み具合を表示する。Ctrl-C で止めるまで動く
roamrun up <name> -d          # バックグラウンドで始める。ターミナルを閉じても動き続ける
roamrun status <name>         # Xcode からデバイスを使える状態なら、終了コード 0
roamrun down <name>           # ブリッジを止める。アプリが始めたものも、別のターミナルが始めたものも止められる
roamrun share <udid> --allow <Mac>         # ケーブルをつないだ Mac で実行する。USB のデバイスを 1 台の Mac に共有する
roamrun up <name> --via <Mac>              # その Mac の USB 共有を通してブリッジを始める
roamrun doctor                # Mac → Tailscale → デバイスの順に確かめ、直し方を表示する
roamrun run <name> [--scheme S] [--logs]   # プロジェクトのフォルダで実行する。ビルド、インストール、起動まで行う
roamrun install <name> <App.ipa|App.app>   # そのデバイス向けに署名したビルドをインストールする
roamrun logs <name> <bundle-id>            # アプリを起動し直して、print / os_log の出力を流す
roamrun screenshot <name> [file.png]       # デバイスの画面を PNG で保存し、パスを表示する
roamrun ota [<name>] <App.ipa> [--replace] # デバイスが自分でインストールできるように、ビルドを公開する
roamrun version --check                    # 新しいリリースが出ているか、GitHub に問い合わせる
```

`<name>` は、RoamRun でデバイスに付けた名前です。大文字と小文字は区別せず、同じ名前は付けられません。名前は `roamrun devices` で確かめられ、デバイスのページの鉛筆のアイコンで変えられます。iOS の「設定」に出るデバイス名は使いません。その名前のデバイスが保存されていなければ、Tailscale 上の名前（`roamrunctl` に渡すのと同じ `iphone-15-pro` など）でも指定できます。`iphone-15-pro.tail1234.ts.net` のような完全な名前は使えません。デバイスの id か、その先頭 8 文字以上でも指定できます。

デバイスは、アプリから追加するほかに、次のコマンドでも追加できます。使い方は、[デバイス操作](device-control.ja.md)と[離れた Mac のペアリング](far-mac.ja.md)にあります。

- `roamrun devices add <line>`（別の Mac が出力した行を渡す）
- `roamrun key import <file>`
- `roamrun pair xcode --with <Tailscale name>`
- `roamrun pair control --with <Tailscale name>`

各コマンドの細かい動作は、次のとおりです。

- `up -d` は、Ready（または On this Wi‑Fi）になるまで最大 60 秒待ち、ならなければ終了コード 1 で終わります。その場合も、ブリッジはバックグラウンドで試み続けます。やり直しても直らないエラーのときだけ止まります。ログは `~/Library/Logs/RoamRun/` に出ます。
- `share <udid> --allow <Mac>` は、デバイスを USB でつないだ Mac で実行します。Ctrl-C で止めるまで動きます。`<udid>` にはデバイスの UDID を、`<Mac>` には共有先の Mac の Tailscale 上の名前か IPv4 アドレスを指定します。共有先にできる Mac は 1 台だけです。待ち受けるのは、この Mac の Tailscale の IPv4 アドレスの TCP ポート 42177 です。受け付けるのは、指定した Mac からの、そのデバイスの RemotePairing のポートとトンネルへの接続だけです。指定した Mac かどうかは、アドレスと、そのアドレスをいま持っているマシン（`tailscale whois` で確かめます）で判断します。接続元を理由に断った接続と、49152 以上のポートを求められて断った接続を表示します。その Mac から尋ねられたときは、共有しているデバイスの UDID と RemotePairing のポートも答えます。Tailscale が再起動したときは、5 秒ごとにポートを待ち受け直します。デバイスがつながっているかどうかは、5 秒ごとに確かめます。見つからない間は、新しい接続を受け付けません。中継中の接続を切るのは、デバイスが別のアドレスで戻ったときと、3 回続けて見つからなかったときです。デバイスか共有先の Mac が見つからないときと、この Mac がターミナルかアプリですでにデバイスを共有しているときは、終了コード 1 で終わります。何も付けずに実行すると、USB でつながっているデバイスとその UDID を表示し、終了コード 2 で終わります。共有している間は、その Mac のアプリにも表示され、アプリからも止められます。何を通すかは [usb.ja.md](usb.ja.md) にあります。
- `up <name> --via <Mac>` は、デバイス自身の VPN の代わりに、その共有を通してブリッジします。`<Mac>` には、`share` を実行している Mac の Tailscale 上の名前か IPv4 アドレスを指定します。名前は Tailscale で調べ、その名前の Mac がなければ、終了コード 1 で終わります。`--allow` でも `--via` でも、短い名前はこの tailnet のマシンだけを指します。保存したデバイスに UDID がないときは、共有しているデバイスの UDID を使います。その UDID を保存するのは、この Mac のペアリングと照らして、同じデバイスだと確かめてからです。それまでは、トンネルを中継しません。20 秒以上 5 分以内の間をあけて 2 回、ペアリングが別のデバイスを指しているとわかったときは、保存したものとは別のデバイスが共有されているとみなします。このとき `up` は、そのことを表示して終了コード 1 で終わり、UDID を保存しません。`-d` を付けていると、60 秒の待ち時間のほうが先に終わることがあります。その場合も終了コードは 1 で、バックグラウンドのブリッジは、同じエラーをログに残して止まります。UDID 付きで保存したデバイスは、いつもその UDID で共有に接続します。別のデバイスの共有はこの接続を断るので、`up` はやり直しを続けます。別の経路のブリッジがすでに動いているときも、終了コード 1 で終わります。その場合は、先に `roamrun down <name>` で止めてください。`--via` を付けない `up` は、アプリで保存した接続方法を使います。この経路でつながっている間、`status --json` の `network` は `usb` になり、`usbVia` にその Mac のアドレスが入ります。`vpnAddress` は、デバイス自身の VPN のアドレスのままです。デバイス操作のコマンド（`look`、`tap`、`type` など）は、この共有を通りません。これまでどおり、デバイス自身の VPN でつながります。
- `status` は、名前を付けずに実行すると、保存したデバイスをすべて表示します。1 台でも使える状態なら、終了コードは 0 です。スクリプトで特定のデバイスの状態を知りたいときは、名前を指定してください。`--wait N` を付けると、最大 N 秒待ちます。1 回の確認ごとに `devicectl` を呼ぶため、数秒遅れて戻ることがあります。
- `doctor` にも、名前を指定できます。指定しなければ、ブリッジが動いているデバイスを確かめます。動いているブリッジがなければ、すべてのデバイスを確かめます。Xcode のない Mac では、デバイス操作のペアリングがあり、ブリッジが動いていないデバイスは、デバイス操作ができるかどうかだけで判定します。ブリッジがオフでも失敗にせず、デバイス操作が接続されていなければ失敗にします。
- `run` は、いまいるフォルダの Xcode プロジェクトを `-allowProvisioningUpdates` 付きでビルドします。そのため、Xcode と同じく、プロビジョニングプロファイルを作ることがあります。`--scheme` は、スキームが複数あるときだけ必要です。`--workspace`、`--project`、`--configuration`（既定は `Debug`）も指定できます。スキームが複数のアプリをビルドするときは、スキームと同じ名前のターゲットのアプリを実行します。そのターゲットがない（またはプロジェクトごとに同じ名前で複数ある）ときは、ビルドのあとで、その理由を示して終わります（終了コード 1）。
- `run` と `logs` には、起動時のオプションを渡せます。`--arg A`（繰り返し指定できます）、`--env NAME=value`（同じく）、`--url myapp://settings` の 3 つです。`logs` がアプリを起動し直すのは、`devicectl` が実行中のアプリにコンソールをつなげられないためです。
- `install` は、先に署名を確かめます。受け付けるのは、Debugging か Release Testing（Ad Hoc）用に書き出したビルドで、プロビジョニングプロファイルにそのデバイスが入っているものです。Enterprise 用のビルドも受け付けます。こちらは、証明書を信頼しているデバイスならどれでも構いません。App Store Connect 用のビルドは拒否します。`install` を使えるのは、この Mac とペアリングしたデバイスだけです。それ以外のデバイスには、`roamrun ota` か TestFlight を使ってください。
- `screenshot` は、ファイル名を指定しなければ `./<名前>-<日時>.png` に保存します。Xcode 26.3 以降で動かしました。それより前のバージョンでは試していません。
- `version --check` は、GitHub に最新のリリースを問い合わせます。いまの RoamRun より新しければ、そのバージョン、`brew upgrade --cask roamrun`、リリースのページを表示します。GitHub が最新のリリースを答えたときは、新しいかどうかにかかわらず終了コード 0 で終わります。確認に失敗したときは 1 です。答えがなかったとき、リリース以外の答え（回数制限による 403 や、たどらないリダイレクト）が返ったとき、タグがバージョンの形でなかったときが、これに当たります。`--check` を付けない `version` と `--version` は、何も送りません。問い合わせで送る内容は [SECURITY.md](../SECURITY.md#what-it-touches-on-the-mac) にあります。
- `--json` は `devices`、`status`、`doctor` で使えます。`-v` は `up` で使えます。`devices --json` の `ready` が表すのは、ブリッジが Ready か、デバイスが同じ Wi-Fi にあるかだけです。`status` は、これに加えて CoreDevice にも問い合わせます。対応していないオプションを渡すと、コマンドは終了コード 2 で終わります。`roamrun --help` で、すべてのオプションを確かめられます。

アプリと CLI が、同じデバイスを同時にブリッジすることはありません。あとから始めたほうが拒否されます。ただし、例外が 1 つあります。待機中（On this Wi‑Fi）のブリッジと、エラーになっているブリッジは、引き継げます。引き継げるのは、アプリの Start ボタンを押したときと、`roamrun up` を実行したときだけです。アプリの自動のやり直しでは、引き継ぎません。すでに `roamrun up` が動いているデバイスに 2 つ目の `roamrun up` を実行しても、2 つ目は始まりません。1 つ目が Ready か待機中なら終了コード 0、開始の途中かエラーなら 1 で終わります。2 つ目が USB の経路を使う指定で、1 つ目が別の経路で動いているときは、1 つ目の状態にかかわらず、両方の経路を表示して 1 で終わります。アプリのデバイスのページにある **Manage in RoamRun** と **Save Connection** は、これとは別の操作です。ターミナルのブリッジを、どの状態でも先に止めてから、アプリのブリッジを始めます。

CLI は、アプリの設定をそのまま使います。SSH 越しのように、アプリの設定画面を開けない場合は、`defaults` で設定を変えられます。

```bash
defaults write io.github.mh-mobile.roamrun keepDebuggingOnCellular -bool true    # オフに戻すときは false
```

## ブリッジ越しに使えるほかのツール

ブリッジが Ready の間、Xcode のコマンドラインツールは、デバイスが同じ Wi-Fi にあるときと同じように使えます。次のコマンドは、実際にブリッジ越しで動かしたものです。

```sh
xcrun devicectl device capture screenshot --device <udid> --destination shot.png   # `roamrun screenshot` が実行しているもの
xcrun devicectl device process launch --device <udid> <bundle-id>
xcodebuild test -destination id=<udid> …                                           # デバイス上での UI テスト（XCUITest）
xcrun devicectl device info files --device <udid> --domain-type appDataContainer --domain-identifier <bundle-id>
xcrun devicectl device copy from --device <udid> --domain-type appDataContainer --domain-identifier <bundle-id> --source <path> --destination <local path>
xcrun devicectl device pasteboard copy --file image.png --type public.png --device <udid>
xcrun devicectl device info files --device <udid> --domain-type systemCrashLogs     # クラッシュログ（.ips）
```

UDID は `roamrun status <name>` で確かめられます。XCUITest を土台にしたツールも動きますが、同じ Wi-Fi のときより遅くなります。そのうち 2 つのツールを、テザリング越しに試しました。WebDriverAgent は、1 回のタップに約 2 秒かかりました。agent-device は、1 回の操作に 25〜35 秒かかり、ウインドウ表示の iPad アプリではタップが外れました。

## AI エージェントから使う

Claude Code、Codex、Cursor などのエージェントは、RoamRun を使ってビルド、インストール、デバッグを行えます。使い方は、スキルでエージェントに教えます。

```sh
roamrun init --print                          # 入れる前に読む。スキルの中身を表示するだけで、何も追加しない
roamrun init                                  # ~ にあるエージェントすべてにスキルを入れる（.claude、.codex、.cursor、.gemini、.copilot、.devin）
roamrun init --client claude                  # 指定したエージェントだけに入れる（--client は繰り返し指定できる）
roamrun init --output-dir .claude/skills      # 指定したフォルダに入れる（.claude/skills/roamrun/SKILL.md になる）
```

スキルはテキストファイル 1 つで、RoamRun の使い方と注意点、実行するコマンドが書いてあります。エージェントがコマンドを実行できるかどうかは、エージェント側の許可の設定で決まります。`init` はこのファイルを書き込むだけで、何も実行しません。`~` にあるエージェントのフォルダから削除するには、`roamrun init --uninstall` を実行します。

`--output-dir` は、プロジェクトのスキルフォルダに入れたいときや、一覧にないエージェントで使いたいときに指定します。相対パスは、いまいるディレクトリから数えます。指定できるフォルダは 1 回に 1 つです。そのフォルダからスキルを消すには、`roamrun init --output-dir <dir> --uninstall` を実行します。

`init` が入れるのは、いま使っている RoamRun に同梱されているスキルです。そのため、スキルと RoamRun のバージョンがそろいます。RoamRun をアップデートしたら、`roamrun init` をもう一度実行してください。`~/.<client>/skills/roamrun` にあるスキルのバージョンが違う場合は、`roamrun status` と `roamrun doctor` がそれを知らせます。ほかのフォルダは確かめません。`--output-dir` で入れたスキルは、同じコマンドをもう一度実行して更新してください。スキルを別のツールで管理している場合は、RoamRun のリリースに合わせて固定してください。たとえば、次のようにします。

```sh
gh skill install mh-mobile/RoamRun roamrun --pin "v$(roamrun --version | cut -d" " -f2)"
```

スキルは、デバイスの接続、スクリーンショット、画面を見ながらの操作、OTA でのインストール、離れた Mac のペアリングを扱います。接続では、`roamrun up <name> -d` のあと、`roamrun status <name> --wait 60 --json` で UDID を取得します。デバイスのロック解除のように、人にしかできない作業についても書いてあります。終了コードは、使える状態なら 0、使えないか失敗なら 1、使い方の誤りなら 2 です。
