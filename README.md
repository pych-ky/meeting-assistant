# Zoom会話サポートCLI

Zoomの相手側と自分のマイクを別々に録音し、相手の発言に合わせて読み上げ用の返答案をターミナルに表示します。
日本語の文字起こしにはApple Speech、返答と要約には既定でApple Intelligenceを使います。

## 起動

AppleシリコンのMac、macOS 26以降、macOS 26以降のSDKを含むSwift 6.2以降、Mac版Zoom Workplaceを使います。

```sh
./scripts/build.sh
./meeting --help
./meeting
```

Zoomの会議にコンピュータオーディオで参加し、ターミナルでSpaceを押します。初回はマイクとシステムオーディオの録音を許可してください。日本語の音声モデルが未導入の場合は、Spaceで録音を開始するときにダウンロードします。Zoomの入力を開始できないときは、Zoomの「設定」→「オーディオ」でスピーカーテストの音を鳴らしながら録音をやり直します。

- Spaceで録音を開始します。録音中に押すと一時停止し、もう一度押すと再開します。Zoomをミュートしても自分のマイクの録音は続きます。
- Enterで会議を保存し、次の会議の開始を待ちます。準備中と保存中はSpaceとEnterを読み捨てます。
- Ctrl+Cでコマンドを終了します。録音や保存の途中で中断した場合は、次回、同じ記録先で起動すると確定済みの音声から復旧します。復旧には端末内のモデルを使います。

返答案と出典は標準エラー出力に表示します。Enterで文字起こしと要約の両方を保存できたときだけ、この順で絶対パスを標準出力に書きます。文字起こしの先頭にある「元の音声」からステレオ音声を開けます。左が自分、右がZoomです。

待機中にRを押すと、返答案を表示せずに音声だけを録音します。Enterで保存すると、音声のパスを標準エラー出力に表示します。次に同じ記録先で起動したときに日本語の音声モデルが使えれば、このMacで文字起こしと要約を試みます。

## 資料と外部モデル

設定ファイルの既定の場所は `~/.config/meeting/config.json` です。
設定なしで起動すると、資料は検索せず、録音と文字起こしを `~/Meetings/records`、
要約を `~/Meetings/summaries` に保存します。

```json
{
  "recordsDir": "~/Meetings/records",
  "summariesDir": "~/Meetings/summaries",
  "replyModel": "local",
  "summaryModel": "local",
  "profiles": {
    "cloud-fast": {"provider": "openai", "model": "gpt-5-mini"}
  },
  "knowledge": [
    {"kind": "text", "path": "~/Meetings/knowledge"},
    {"kind": "git", "path": "~/src/example"},
    {"kind": "text", "path": "~/Meetings/knowledge/pr.md", "allowCloud": true}
  ]
}
```

`text` にはUTF-8のMarkdown・テキストファイルか、そのフォルダを指定します。
PRの説明にはPRのURLか `owner/repo#42` のようにリポジトリ名と番号を書きます。
`git` にはローカルリポジトリのルートを指定します。検索する範囲はHEADからたどれる履歴です。

```sh
./meeting --reply-model cloud-fast --summary-model local
```

外部モデルを選ぶと、その用途でOpenAIのResponses APIを使います。
利用するモデルIDを設定し、起動元の環境で `OPENAI_API_KEY` を用意してください。

- 返答では今回の相手の発言と直近6発言までを送ります。資料から直接送れるのは、単独ファイルに `allowCloud: true` を指定した抜粋だけです。送信できない抜粋が必要なときは端末内モデルで返答を作ります。
- 要約では、実際に話した内容を会話全体の文字起こしから送ります。会話で読み上げた資料の内容も発言として扱います。
- 音声はMacに保存します。会話を外部に送れない場合は返答と要約の両方に `local` を選んでください。
