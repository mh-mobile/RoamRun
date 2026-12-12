# 別の Mac につないだ USB を使う

別の Mac に USB でつないだデバイスを、Xcode を使う Mac から使えます。ケーブルをつないだ Mac は、`roamrun share <device-udid> --allow <xcode-mac>` でデバイスを Tailscale に共有します。Xcode を使う Mac は、`roamrun up <name> --via <usb-mac>` でその共有を通してブリッジします。通信は「Xcode を使う Mac → Tailscale → ケーブルをつないだ Mac → USB → デバイス」の順に流れます。ブリッジはデバイス自身の VPN を使いません。

## 必要なもの

- 2 台の Mac が同じ tailnet にいて、どちらも同じビルドの RoamRun を使っていること。
- Xcode を使う Mac が、すでにデバイスとペアリングしていること。RoamRun にも、そのデバイスを保存しておきます。共有はペアリングをしません。Xcode を使う Mac のペアリングを、そのまま運ぶだけです。UDID なしで保存したデバイスは、共有から UDID を受け取ります。RoamRun がその UDID を保存するのは、Xcode を使う Mac のペアリングと照らして、同じデバイスだと確かめてからです。
- アクセスルール（ACL やグラント）を絞っている tailnet では、Xcode を使う Mac からケーブルをつないだ Mac への TCP ポート 42177 を許可しておくこと。

## 始める

ケーブルをつないだ Mac では、次のコマンドを実行したままにします。止めるときは Ctrl-C を押します。

```sh
roamrun share <device-udid> --allow <xcode-mac>
```

Xcode を使う Mac では、次のように実行します。

```sh
roamrun down iPhone                     # すでにブリッジが動いている場合
roamrun up iPhone --via <usb-mac> -d
roamrun status iPhone --wait 60
```

`<xcode-mac>` と `<usb-mac>` には、それぞれの Mac の Tailscale 上の名前か、Tailscale の IPv4 アドレスを指定します。デバイスはつないだまま、ロックを解除しておきます。`status` は `USB` と表示し、`status --json` は `usbVia` にケーブルをつないだ Mac を入れます。`doctor` は USB の経路を確かめます。ブリッジは `roamrun down iPhone` で止めます。

[デバイス操作](device-control.ja.md)（`look`、`tap`、`type` など）は、この共有を通りません。これまでどおり、デバイス自身の VPN でつながります。

## 共有が通すもの

- 待ち受けるのは、その Mac の Tailscale の IPv4 アドレスの TCP ポート 42177 だけです。
- 接続ごとに、2 つを確かめます。まず、許可した Mac のアドレスから来ていること。次に、そのアドレスがいまその Mac のものだと、Tailscale（`tailscale whois`）が答えることです。Tailscale から答えが得られないときは、接続を断ります。
- 許可した Mac がつながれるデバイスのポートは、次の 2 種類だけです。
  - デバイスが USB 側で広告している RemotePairing のポート。共有は、USB のインターフェイスに限って Bonjour で調べます。
  - 49152 以上のほかのポート（デバイスのトンネル）。共有を通したペアリングのセッションが開いている間と、閉じてから 2 分未満の間だけ通します。
- ロックダウン（62078）、RemoteServiceDiscovery（58783）、49152 未満のポートは、いつも断ります。
- 許可した Mac から尋ねられたときは、共有しているデバイスの UDID と RemotePairing のポートを答えます。
- `share` は、接続を断るたびにそのことを表示します。断った接続とデバイスの RemotePairing のポートの変化は、`usb` のカテゴリーでログにも残ります。
  `log stream --level debug --predicate 'subsystem == "io.github.mh-mobile.roamrun" AND category == "usb"'`
- 中身には手を加えません。ペアリングもトンネルの暗号化も、Xcode を使う Mac とデバイスの間で行われます。詳しくは [SECURITY.md](../SECURITY.md) にあります。

## 状況が変わったとき

- ケーブルが抜けても、共有は 5 秒ごとにデバイスを探し続けます。見つからない間は、新しい接続を通しません。中継中の接続を切るのは、デバイスが別のアドレスで戻ったときと、3 回続けて見つからなかったときです。デバッグのセッションは、ケーブルを抜くと終わります。
- Tailscale を再起動したときは、ポートを待ち受け直せるまで、共有は 5 秒ごとにやり直します。
- デバイスを再起動すると、RemotePairing のポートは変わる場合があります。共有は 30 秒ごとにポートを調べ直します。ブリッジは、デバイスを探し直すときに、共有から新しいポートを受け取ります。
- 共有が止まったときや、ケーブルが抜けたままのときは、ブリッジは待ち続けます。共有を通してデバイスが応えれば、元に戻ります。
- 別のデバイスを共有していても、UDID 付きで保存したデバイスは、いつもその UDID で共有に接続します。そのため、共有はこの接続を断ります。UDID をまだ確かめていないブリッジは、20 秒以上 5 分以内の間をあけて 2 回別のデバイスだとわかると、エラーで止まり、UDID を保存しません。正しいデバイスを共有してから、ブリッジを始め直してください。

共有を通したブリッジは、デバイスが Xcode を使う Mac と同じ Wi-Fi にいても、直接のブリッジのように身を引きません。

## 実機で確かめたこと

このビルドでは、まだ実機で確かめていません。
