# ep_files

加工データをGitHubで共有し、設計PCから公開、加工施設PCから取得するためのリポジトリです。

GitHubの仕様上、100 MiBを超える単一ファイルは通常のGitではpushできません。

## 使うボタンは2つだけ（＋加工施設PCの自動更新の設定）

### 設計PC・個人PC

`push.cmd` をダブルクリックします。

Inventorなどから出力した新しい `.cnc`・`.stl` を、日付フォルダへ整理してGitHubへ公開します。

```text
最新データを取得
  → 新規ファイルを整理
  → add・commit
  → もう一度最新データを確認
  → push
```

GitHubへのログインと、このリポジトリへの書き込み権限が必要です。

成功すると（新しいファイルがなかったときも）、画面は3秒後に自動で閉じます。失敗したときは、メッセージを読めるように画面が残ります。

自動commitでは、追加した合計件数と拡張子別件数を表示し、commitメッセージにも記録します。

```text
Add 5 machining files (.cnc: 2, .stl: 3)
```

### 加工施設PC・CNC付属PC

`pull.cmd` をダブルクリックします。

GitHubから最新データを取得します。pull.cmd 自体は add・commit・push を行いません。

```text
GitHubの更新を確認 → 安全に適用
```

publicリポジトリの取得だけなので、通常はGitHubへのログインや書き込み権限は不要です。

`autopull.cmd` で自動更新をONにしておけば、`pull.cmd` を押す必要もなくなります（次の節）。

加工施設PCで追加したファイルを公開したいときは、設計PCと同じく `push.cmd` を使えます（GitHubへのログインが必要）。

### 更新が止まったとき

`repair.cmd` をダブルクリックします。`pull.cmd` が「安全のため停止」したときは、その場で「Repair this PC now?」と聞かれるので `Y` でも同じです（次の「止まったときの修復」）。

## 加工施設PCの自動更新

加工施設PCで `autopull.cmd` を一度だけダブルクリックし、`Y` を押します。

```text
いったん pull.cmd と同じ更新を実行（失敗したらONにしない）
  → タスクスケジューラに「ep_files auto pull」を登録
  → バックグラウンドで試しに1回実行して結果を表示
```

以後は、そのWindowsユーザーでログオンしている間、2分おきとログオン時にGitHubを確認し、新しいデータがあれば自動で取得します。画面は出ません。管理者権限は不要です。

- 新しい加工データが届くと、Windowsの通知に件数とファイル名が出ます。通知をクリックするとそのフォルダが開きます。
- 自動更新が止まったときも通知します。
  - この加工施設PCでファイルを編集・削除した、などで安全に更新できないとき: 2回続けて失敗した時点で通知します。
  - GitHubにつながらないとき: 60分続いた時点で通知します。短い通信断では通知しません。
  - 直ると「resumed」と通知します。
  - 途中で終わった push.cmd のファイルを未送信に戻したとき（次の節）も1回だけ通知します。
- 確認内容は `pull.cmd` と同じです。ローカル変更や履歴の分岐があれば何も変えずに止まり、通知に従って `repair.cmd` で直せます。
- `push.cmd` や `repair.cmd` の実行中は待ってから次の回に回します。
- 動作記録は `.git/ep-autopull.log` に残ります（1 MBを超えると `.old` に移します）。

もう一度 `autopull.cmd` をダブルクリックすると、ON/OFF、最後に確認した時刻と結果、最近の記録が表示され、`y` でOFFにできます。

注意:

- ログオンしていない間（サインイン画面のまま）は更新しません。
- ONにしたWindowsユーザーだけが対象です。別のユーザーで使う場合は、そのユーザーでもう一度ONにします。
- 1ユーザーにつき1フォルダです。別の場所のep_filesでONにすると、そちらに切り替わります。
- 設計PCではONにしないでください（設計PCは `push.cmd` で取得も行います）。
- 間隔を変えたい場合は、PowerShellから `tools\Setup-EpAutoPull.ps1 -Enable -IntervalMinutes 5` のように実行します。

## push に失敗したとき・止まったときの修復

### push に失敗しても pull は止まりません

`push.cmd` が commit の後に失敗した場合（ネットワーク、GitHubのログイン切れなど）、その回の commit を取り消します。ファイルは `装置/日付/` に置かれたまま「未送信」として残り、次に `push.cmd` が成功したときに送られます。`pull.cmd` と自動更新はそのまま使えます。

古い版の `push.cmd` が残した commit や、`push.cmd` の窓を途中で閉じて残った stage も、中身が新しい加工データの追加だけなら `pull.cmd`（自動更新も）が自分で未送信のファイルに戻してから更新します。未送信のファイルがあると `pull.cmd` の最後に「Files not yet on GitHub」と一覧が出ます。

`push.cmd`・`pull.cmd`・自動更新・`repair.cmd` は同時には動きません（`.git/ep-files.lock`）。ほかが動いていると少し待ち、それでも空かなければ「Another ep_files task is running」と出て終わります。

### `repair.cmd`

それでも止まる場合に、このPCをGitHubの状態にそろえます。何が問題かを表示し、`Y` で実行します。

- 直すもの: 途中で止まった rebase など、残った `.git/index.lock`、このPCにしかない commit、Git管理ファイルの編集・削除、GitHubの新しいファイルと同じ名前のファイル。
- このPCで中身を変えたファイルは、GitHub版に戻す前に `_backup/日付_時刻/元のパス` へコピーします（`_backup` はGitの対象外で、push.cmd でも送られません）。
- GitHubにないファイル（未送信の加工データなど）は消さずにそのまま残し、一覧を表示します。
- GitHubにつながらないときは何も変えずに止まります。

### すでに止まっている加工施設PC（この仕組みより前の版のまま）

止まっているPCは pull できないので、新しい `repair.cmd` が届きません。ep_files フォルダでターミナル（PowerShell でもコマンドプロンプトでも可）を開き、次の1行を実行します。

```text
cmd /c "git fetch origin main && git restore --source=FETCH_HEAD --worktree -- repair.cmd tools .gitignore && .\repair.cmd"
```

GitHubから修復用のスクリプトだけを取り出し、`repair.cmd` を実行します。

## 加工データの整理形式

新しい加工データは次の形に整理されます。

```text
ep_files/
├─ CNC/
│  └─ 2025-08-14/
│     └─ part.cnc
├─ STL/
│  └─ 2025-08-14/
│     └─ model.stl
└─ others/
   └─ 2025-08-14/
      └─ unregistered-file.pdf
```

整理ルールは `tools/organize.config.json` で管理します。

```json
{
  "extensionToEquipment": {
    ".cnc": "CNC",
    ".stl": "STL",
    ".nc": "NC",
    ".dxf": "DXF"
  },
  "unregisteredEquipment": "others",
  "dateSource": "GitFirstAdded"
}
```

登録されていない拡張子と拡張子なしのファイルは、`others/YYYY-MM-DD/` へ整理して一緒にpushします。README、`push.cmd`、`pull.cmd`、`autopull.cmd`、`repair.cmd`、`.gitignore`、`tools` 配下、`_backup` 配下は管理ファイルとして対象外です。

`dateSource` は次から選べます。

- `GitFirstAdded`（初期値）: Gitへ初めて追加したコミットの日付。Git未登録ファイルはWindowsの作成日時。
- `CreationTime`: Windowsの作成日時。
- `LastWriteTime`: ファイルの最終更新日時。

ファイル名には日本語などの非ASCII文字も使えます。スクリプトはGitの出力をUTF-8として読み取るため、日本語版WindowsのPowerShell 5.1でも文字化けしません。

同名ファイルがある場合は上書きせず、`part (2).cnc` のように連番を付けます。修正版は、できれば `part_v2.cnc` のような分かりやすい新しい名前で追加してください。

## 安全仕様

### 設計PC用

- 自動で公開するのは、設定済み拡張子の新規加工データだけです。
- 既存のGit管理ファイルに変更や削除がある場合は、勝手にcommitせず停止します。
- README、スクリプト、設定ファイル、関係のない形式は自動addしません。
- 100 MiBを超えるファイルはcommit前に停止します。
- 検証中やcommitで停止した場合は、加工データのstage（add）を取り消してから終了します。次回はそのまま再実行できます。
- 通信やpushに失敗した場合は、その回のcommitを取り消し、ファイルは未送信のまま残します。原因を直して再実行できます。

### 加工施設PC用

- GitHub上の履歴へ安全に早送りできる場合だけ更新します。
- このPCにしかないcommitやstageは、新しい加工データの追加だけなら未送信のファイルに戻してから更新します。
- ローカル変更、それ以外のローカルcommit、同名ファイルの衝突がある場合は上書きせず停止します（`repair.cmd` で修復）。
- add・commit・push、加工データの整理は行いません。

## GitHubへのログイン

設計PCからpushするユーザーは、リポジトリの所有者またはCollaboratorとして登録されたGitHubアカウントでログインしてください。Git for Windowsに含まれるGit Credential Managerを使うと、初回push時にブラウザ認証が表示されます。

Gitの作成者名・メールアドレスが未設定の共用PCでは、個人情報を公開しない共用PC用の値をこのリポジトリ内だけに自動設定します。個人名で記録したい場合は、公開前に次を設定します。

```powershell
git config user.name "表示名"
git config user.email "GitHubのnoreplyメールアドレス"
```

## `.gitignore`

`.gitignore` では、`Thumbs.db`、`Desktop.ini`、`.DS_Store`、エディタのswapファイルなどを除外します。

`.tmp`、`.bak` などは加工工程で必要になる可能性があるため、一律では除外していません。

## 内部ツール

通常は `tools` フォルダを操作する必要はありません。

- `Publish-EpFiles.ps1`: 公開処理（`push.cmd` から呼ばれる）
- `Pull-EpFiles.ps1`: 加工施設PC用の更新処理（終了コード 0: 最新、1: 安全のため停止、2: GitHubにつながらない、3: ほかの処理が実行中）
- `Repair-EpFiles.ps1`: 修復処理（`repair.cmd` と、停止時の `pull.cmd` から呼ばれる）
- `EpFilesCommon.ps1`: 上の処理が共通で使う関数（Git呼び出し、ロック、整理ルールの読み込み）
- `AutoPull-EpFiles.ps1`: 自動更新でタスクスケジューラから呼ばれる処理（`Pull-EpFiles.ps1` を実行し、記録と通知を行う）
- `Setup-EpAutoPull.ps1`: 自動更新のON/OFF（`autopull.cmd` から呼ばれる）
- `Organize-EpFiles.ps1`: ファイル整理処理
- `organize.config.json`: 整理ルール
