# Agent Listen

**AI エージェントに、過去の会話を聴き直せる耳を。** Agent Listen は Mac 上で選択した音声だけをローカル録音し、オンデバイスで粗い検索用インデックスを作成します。正確な言い回し・言い直し・保留事項が重要な場面では、エージェントが検索結果の背後にある**原音**を直接聴き直して確認できます。

[English](README.md) · **日本語** · [Apple silicon 向けダウンロード (macOS 26+)](https://github.com/kazuhideoki/agent-listen/releases/latest) · [プライバシーと削除境界](SECURITY.md) · [コマンドガイド](docs/usage.md) · [アーキテクチャ](docs/architecture.md)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/concept-ja-dark.svg">
  <img alt="Agent Listen の概念図: Mac 内で完結するローリング録音と Apple Speech 下書き索引、質問時のみエージェントが行う原音聴取、macOS 承認による音声スナップショットと聴取メモの保存" src="docs/images/concept-ja-light.svg">
</picture>

> **質問** — 監査ログの保持期間は何日にするんだっけ？ 自動削除も有効にしていい？
>
> **09:00 の下書きヒット** — 「保持期間は 30 日です。」
>
> **原音の聴取メモ** — 09:00:03 に話者が最初の数値を訂正し、09:00:05 に **90 日** で確定。09:00:08 に自動削除はまだ保留と発言。

ローカル下書きで会話の時刻を特定し、原音を聴き直すことで「実装判断が変わる言い直し」を拾い上げます。*（合成音声による検証例）*

## プライバシーと安全設計の要点

- **質問するまで Mac 内で完結。** 録音・Ogg Opus 切り出し・Apple Speech による下書き作成はすべて Mac 上で動作し、Python・FFmpeg・クラウド文字起こし・バックグラウンドのモデル送信は一切使いません。
- **macOS ネイティブの確認ダイアログ。** 初回起動時は **一時停止（Paused）** から始まります。録音再開・音源追加・保存先変更・保持上限の縮小・永続アーカイブ・話者サンプル登録・`forget` はすべて Mac 上の確認ダイアログでの許可が必須です。
- **必要な範囲だけをモデルへ共有。** モデルセッションに渡るのは、あなたがエージェントに調査を頼んだ検索ヒット・メモ・用語ヒント・選択区間の音声クリップ／話者サンプルのみです（[操作ごとの共有範囲](SECURITY.md)）。
- **音源ごとの明確な境界。** マイクと各アプリは独立したタイムラインで記録されます。ブラウザを録音対象にすると**そのブラウザの全タブ・全ウィンドウの音声**が含まれうるため注意してください。メニューバーや `agent-listen pause` でいつでも停止でき、`forget --last 15m` で直近のローリング録音を削除できます。

## セットアップ

**Apple silicon 搭載 Mac / macOS 26 以降** が必要です。

### 1. アプリを配置する

[Releases](https://github.com/kazuhideoki/agent-listen/releases/latest) から署名済み ZIP をダウンロードして展開し、`AgentListen.app` を `/Applications` に移動します。新規環境で開くとメニューバーに**一時停止アイコン**が表示され、録音はまだ始まりません。

### 2. 普段のエージェントにセットアップを任せる（推奨）

普段使っているコーディングエージェント（Codex、Claude Code、Antigravity など）に次の依頼文をそのまま渡してください。

```text
この環境に Agent Listen をセットアップしてください: https://github.com/kazuhideoki/agent-listen

/Applications/AgentListen.app/Contents/MacOS/agent-listen を使ってこのハーネス向けに同梱スキルを接続し、skills/agent-listen-admin/SKILL.md の Initial Setup & Verification に従って設定状況を確認してください。認識言語・録音対象アプリ・聴取経路は変更前に私へ確認し、私が明示的に依頼するまでアプリの起動や録音開始はしないでください。
```

スキル接続後は、ハーネスが同梱の2スキルを認識できるよう **新しいエージェントセッション** を開始してください。
- **[agent-listen](skills/agent-listen/SKILL.md)** — 会話箇所の検索、原音の聴取検証、タイムスタンプ付きメモと音声保存の提案を担当します。
- **[agent-listen-admin](skills/agent-listen-admin/SKILL.md)** — 初回セットアップ、録音対象アプリ、認識言語、保持設定、診断、`forget` を担当します。

<details>
<summary>手動で CLI とスキルをセットアップする場合</summary>

アプリ同梱の CLI は `/Applications/AgentListen.app/Contents/MacOS/agent-listen` からそのまま実行できます。利用するハーネスに合わせてスキルをリンクします。

| ハーネス | コマンド | リンク先 |
| --- | --- | --- |
| Codex および互換エージェント | `/Applications/AgentListen.app/Contents/MacOS/agent-listen skill install` | `~/.agents/skills` |
| Claude Code | `/Applications/AgentListen.app/Contents/MacOS/agent-listen skill install --target claude` | `~/.claude/skills` |
| [Antigravity App / CLI](https://antigravity.google/docs/customization-discovery/?tab=cli) | `/Applications/AgentListen.app/Contents/MacOS/agent-listen skill install --target antigravity` | `~/.gemini/config/skills` |

ターミナルからも短い `agent-listen` コマンドで叩きたい場合は、`~/.local/bin` にシンボリックリンクを作成し、シェル設定（`~/.zshrc` 等）で `PATH` を永続化してください。

```sh
mkdir -p "$HOME/.local/bin"
ln -s /Applications/AgentListen.app/Contents/MacOS/agent-listen "$HOME/.local/bin/agent-listen"
# 必要に応じて ~/.zshrc で ~/.local/bin を PATH に追加した上で確認:
agent-listen doctor
```

</details>

### 3. 最初の原音聴取まで試す（任意の1分チェック）

`agent-listen doctor` が確認するのはパス・スキルリンク・`PATH` 上の `codex` 実行ファイルの有無までであり、**モデルの認証状態や実際の音声到達までは保証しません**。録音とモデル共有が許可された環境で一連の動作まで確認するには、次の手順が確実です。

1. アプリが起動していなければ開きます。以前使っていた環境では、起動と同時に録音が再開することがあります。一時停止中ならメニューバーから録音を再開（またはエージェントに `resume` を依頼して Mac で許可）し、マイク／システム音声の権限を許可します（初回は Apple Speech 言語データのダウンロードが走る場合があります）。
2. 15〜20秒ほど、途中で言い直しを入れて話します（例：「監査ログの保持期間は30日、やっぱり90日に変更。自動削除はまだ保留にします」）。言い直しが次の録音区間（約15秒ごと）に入ることがあるので、話し終えてから15〜20秒ほど待ちます。検索で見つからない場合は、下書きの作成状況を確認してください。
3. 新しいエージェントセッションで次のように依頼します。

> agent-listen を使って直近10分の監査ログ保持期間に関する話を探して。原音で言い直しを確認してタイムスタンプ付きで教えて。永続保存はしないで。

録音を止めるには `agent-listen pause` を使います。録音済みの音声は残ります。削除する場合は、Mac の確認画面で対象時間を確認してください。`agent-listen forget --last 15m` は、テスト以外の会話も含め、**直近15分間の全音源のローリング録音**を削除します。

## Library GUI で振り返る

**Agent Listen** を開くか、メニューバーアイコンから **ライブラリを開く…** を選択します（ログイン時起動ではウィンドウを閉じたまま常駐します）。左上の録音ステータスから音源・下書き作成状況・使用容量の確認や一時停止／再開が行えます。**⌘/** で検索可能な[ショートカット一覧](docs/usage.md#library-shortcuts)が開きます。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/library-ja-dark.png">
  <img alt="タイムスタンプ付き聴取メモ、録音ステータス、下部再生プレイヤーを表示した Agent Listen ライブラリ画面" src="docs/images/library-ja-light.png">
</picture>

- **メモ (Notes)** — 保存した Markdown メモを閲覧できます。`snapshot_id` が紐づくメモでは `14:32:10` のような時刻をクリックするとその箇所の保存音声を即座に再生できます。
- **保存音声 (Audio)** — アーカイブ済み音声を一覧・再生します。欠損区間（ギャップ）はアンバー色で明示され、5秒スキップや再生速度変更に対応します（一時ファイルを残さず最大2分単位でストリーム再生）。
- **話者 (Speakers)** — 登録済みの話者参照サンプルを試聴・管理します。サンプルの新規登録・削除は常に Mac ネイティブの試聴・確認画面を経由します。
- **下書きを確認 (⌘D)** — 直近12時間のローカル下書きを音源別にリアルタイム表示し、ローリング音声が残っている間はその場で原音を試聴できます。

**⌘P** でクイックオープン、**⌘⇧F** で抜粋ハイライト付きのライブラリ横断検索、**⌘F** でメモ内・下書き内検索、**⌘K** で操作メニュー（Markdown・プレーンテキスト・ファイルパス・`verify` コマンドのコピーなど）を呼び出せます。

## 聴取ルートと動作確認済み環境

録音・ローカル下書き検索・Library 再生・Ogg Opus クリップ抽出は**特定のモデルに依存しません**。原音の聴取検証では、`agent-listen` スキルが現在のセッション能力に応じて2つの経路を使い分けます。

| 経路 | 選択される条件 | 要件と動作確認済み構成 |
| --- | --- | --- |
| **直接聴取 (Direct)**（[共通仕様](skills/agent-listen/references/direct.md)） | 現在のセッションが `clip-slice`（`audio/ogg` モノラル Opus）を音声としてモデルへ渡し、省略・欠落を検知できる場合 | **Codex CLI 0.179.0** + **`gpt-6.3-astra`** で検証済み（[Codex 手順](skills/agent-listen/references/direct-codex.md)） |
| **委譲聴取 (Delegated)**（`listen` / `verify`） | 現在のセッションが音声入力や検証済み手順を持たない場合（Claude Code、Antigravity、テキスト専用モデルなど） | 一時的・読み取り専用の `codex` ワーカーを起動して実読取区間を検証（[詳細](SECURITY.md#listening-worker)）。**Codex CLI 0.179.0** + **`gpt-6.3-astra`** で検証済み（`model` は設定画面や `config.toml` で変更可） |

モデルの利用可否や上限はアカウント設定に依存します。また、ハーネスによっては `agent-listen` や `codex` のホスト実行許可が別途必要です。

## 主な CLI コマンド

`clip-slice`（Ogg Opus バイト列または Base64 を出力）を除くすべてのコマンドは JSON を返します。時間区間 `[START, END)` には Unix ミリ秒または UTC オフセット付き ISO 8601 時刻を指定します。

```sh
agent-listen status
agent-listen find --minutes 60 保持期間 監査
agent-listen notes 保持期間

start='2026-01-02T09:00:00+09:00'
end='2026-01-02T09:01:00+09:00'
agent-listen activity "$start" "$end"
agent-listen draft "$start" "$end" --source microphone
agent-listen verify "$start" "$end" --source microphone \
  --question "どの数値で確定し、何が保留になったか？"
```

ローリング録音の上限は既定で **7日間** または **10 GB**（先に達した方）です。承認済みの保存音声・メモ・話者サンプルは手動で削除するまで保持されます。

```sh
agent-listen pause --for 30m
agent-listen resume
agent-listen sources discover
agent-listen storage
agent-listen forget --last 15m
```

[コマンド・保存先ガイド](docs/usage.md) · [聴取メモの記録形式](skills/agent-listen/references/observation.md) · [ビルドとリリース手順](docs/build.md)

## ソースからのビルド

macOS 26 以降（Xcode 26+、安定版 Rust、CMake、Python 3）で `make check` と `make release` を実行すると `dist/AgentListen.app` が生成されます（ローカルビルドの既定は ad hoc 署名）。`make install` でビルドと `/Applications/AgentListen.app` の更新を一括で行えます（展開済みリリースを入れる場合は `make install APP="/path/to/AgentListen.app"`）。署名の扱いは [Local installation](docs/build.md#local-installation) を参照してください。

コントリビューションを歓迎します。テストには合成音声を使用し、個人の録音・文字起こし・未編集の診断情報は Issue や Pull Request に含めないでください。

[MIT License](LICENSE)。サードパーティライセンス表記はアプリ内の `Contents/Resources` に同梱されます。
