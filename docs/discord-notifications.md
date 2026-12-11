# Discord 通知の共有 DB 契約

物理 schema は [src/schema/](../src/schema/)、公開入口は [src/schema.ts](../src/schema.ts)、A/B の型と ID は [src/notifications.ts](../src/notifications.ts) が正本。TypeScript は `@momo/db` と `@momo/db/notifications` を使う。他言語も本書と JSON 例に従う。migration の作成・適用・復旧は [development.md](development.md) に従う。

通知可否、設定世代、取消、受付検証、配送・再試行・保持の判断と集約の更新境界はアプリケーションが所有する。DB に通知用の業務関数・trigger は置かない。一意制約・外部キー・形状制約と transaction / row lock / advisory lock はアプリの決定を永続化する機構として使う。

結果通知（A は OCR 完了、B は分析完了）は `momo-result` の `apps/processing-worker`（以下 Worker）の親プロセスが受け付け、描画・Discord 配送・再送・履歴整理を行う。`momo-summit` は `attendance` の出欠・週次募集通知を配送し、再送・履歴整理を行う。

## 保存先

| テーブル | 責務 |
| --- | --- |
| `ocr_submissions` | 読み取り操作の所有者・下書き参照・ヒント・受付期限・終端状態 |
| `ocr_submission_members` | 固定画像集合の種別・upload key hash・内容識別・登録 job または受付失敗 |
| `discord_notifications` | 親、固定 payload、内容 hash、配送状態、初回描画の renderer / 部分数 / delivery_context |
| `discord_notification_attendance` | 出欠 Session または週次自動募集設定への関連と revision / ordinal |
| `weekly_ask_schedules` | 週ごとの自動募集の生成・停止状態。候補日の枠は消費しない |
| `discord_notification_results` | A/B の種別・元ジョブ・成功時刻・設定世代。元ジョブ一意性を永久保持 |
| `discord_notification_settings` | A/B ごとに一行。初期 ON、世代 0 |
| `discord_notification_targets` | A の下書き、B に掲載する全試合。元データへの FK を持たない |
| `discord_notification_parts` | 部分番号、送信開始、所有権、試行数、Discord message ID。本文は複製しない |

`family=attendance` は `kind=send_message`、`family=result` は `ocr_completed` / `analysis_completed`。親と関連行の組合せは受付アプリが同一 transaction で保証する。DB は宣言済みの一意性・参照・形状制約を保証する。

元ジョブ・成果物・対象試合の整理で通知本体を連鎖削除しない。開催の `session_id` は `ON DELETE SET NULL` とし、出欠アンケート整理後も開催履歴と参加者・試合を残す。

## 通知 ID と内容照合

A/B は `result:<kind>:<sourceJobId>`。version、実行 attempt、再受付をまたいで同じ ID を使う。`sourceJobId` は `^[A-Za-z0-9][A-Za-z0-9._:-]{0,199}$`。A は `submission:<canonical-lowercase-UUID>`、B は成功した論理分析ジョブ。新しい手動分析ジョブは新しい ID。`(kind, source_job_id)` も一意とする。TypeScript の公開ヘルパーは `buildDiscordNotificationId` / `isNotificationSourceJobId` / `parseDiscordNotificationId`。各言語で元ジョブ ID の全体を検証し、末尾改行を含む部分一致を拒否する。受付可能な組合せは A が schemaVersion 2、B が schemaVersion 1。種別と version の検証を既存 ID 照合より先に行い、旧 OCR v1 は duplicate も含めて拒否する。

既存の `jsonb-numeric-sha256-v1` を維持する。Worker が生 JSON を PostgreSQL の組込み JSONB text 表現へ正規化し、文字列の外の数値だけ末尾小数ゼロを除き、UTF-8 の SHA-256 を計算する。JSON.parse / JSON.stringify の数値丸めを内容照合に使わない。array の順序、文字列、欠落と null の違いを保持する。producer は hash を送らない。

同じ ID / 元ジョブと同じ内容は、取消・配送済み・本文整理済みでも既存行へ収束する。対応 version の既存識別を照合し、同じ識別で内容が異なる受領は競合として拒否する。親 ID、family、種別、payload、hash、結果関連の識別はアプリから更新しない。

## 種別ごとの固定 payload

完全な例は [OCR v2](examples/ocr-completed-v2.json) と [分析 v1](examples/analysis-completed-v1.json)。例の ID・表示名は架空。[旧 OCR v1](examples/ocr-completed-v1.json) は履歴保持の検証資材であり、新規受付・配送・再送の対象ではない。

共通 envelope は `notificationId`、`kind`、`schemaVersion`（A: 2、B: 1）、`sourceJobId`、`occurredAt`、`settingsGeneration`、`data`。世代・分析 input revision・試合 source revision は精度を失わない十進文字列。成功時刻と試合日時は UTC の `YYYY-MM-DDTHH:mm:ss.sssZ`、開催日は `YYYY-MM-DD`。キューで受け付ける JSON 本文の上限は 512 KiB。新規保存時は、最終 envelope の JSONB text 表現を A は 16 KiB、B は 256 KiB までとし、超過時は通知全体を省略する。既存の識別と照合するときは JSONB text の旧上限 8 MiB を適用する。再配送では DB の保存済み本文から未送達部分を引き継ぐ。

| data | 固定する内容 |
| --- | --- |
| A | submissionId、matchDraftId、context（作品名・開催日・試合番号）、failures（失敗種別と理由のみ） |
| B | 作品 ID・表示名、published / reused、前回と今回の分析識別、掲載試合、作品通算とシーズン通算 |
| B 掲載試合 | 試合 ID・source revision・開催 ID / 日・番号・日時、マップ・シーズン・owner、4人の名前 / 順位 / 銀次回数、銀次合計、メモ全文または null |
| B 集計 | 4人の memberId / 名前、前後の対象試合数 / 平均順位、丸め前の差分、比較状態 |


A の `submissionId` は小文字 UUID。`failures` は 0–3 件で、画面種別は `total_assets` / `revenue` / `incident_log` の固定順・重複なし。
理由は `admission_failed` / `admission_timeout` / `ocr_failed` / `ocr_timeout` / `cancelled` の固定語彙。
成功・要確認の一覧、件数、OCR 生エラーは含めない。全件成功でも空の failures と完了・文脈・下書きリンクで一通知となる。
作品名は producer が最大 200 文字と省略記号へ制限し、consumer は最大 201 文字を受け付ける。

`ocr_submissions.match_draft_id` は削除後の再送照合のため FK を持たない。owner 参照は保持し、member は header と登録 job を参照する。
同じ送出の種別・upload key hash、および job 対応は一意。pending は job/理由なし、registered は job のみ、failed は受付失敗理由のみを持つ。
集合の作成・同一内容照合・失敗の意味・全員終端の判定はアプリが所有する。DB へ command 関数、trigger、通知 outbox は追加しない。

分析識別は `artifactId`、`inputRevision`、`algorithmVersion`、`artifactSchemaVersion`、`validationContractId`。`sourceJobId` は今回成功した論理ジョブを表し、成果物を作った元ジョブの履歴が整理されても結果の識別・比較を続ける。保存済みの再利用通知は新しい通知 ID / `sourceJobId` と、前後で同じ成果物識別を持つ。現行 producer は入力差分のない再利用を通知しない。配送時に元ジョブや成果物を再検索しない。

作品・シーズン通算は全マップを含む。シーズン一覧は追加・変更・削除で影響するシーズンだけとし、削除前とシーズン移動前後の所属を含める。手動・保守目的だけの再計算は通知しない。実際の試合変更を含む成功だけを通知対象とし、入力差分がなければ送らない。掲載試合は前回成功から追加・更新された対象で、全履歴を表示時に再検索しない。削除試合は掲載せず、対象試合なしを全員銀次 0 回と区別する。未入力メモ欄は省略する。後日のメモ・表示名・試合編集を本文へ反映しない。リンク先は現在の下書き・試合詳細と最新分析であり、通知時点の分析を固定して表示する画面ではない。

比較状態は `comparable`、`initial`、`empty`、`incomparable`、`reused`。件数 0 の平均、初回の前値、比較不能な差分は null。微小差分は丸めず保存する。`reused` は同じ分析識別と集計を前後に置く。旧分析の `validationContractId` は null を許容する。Worker の受付処理が形式を検証し、業務確定処理が snapshot の計算と成功時点の内容を担う。

## 分析通知の入力基準

`series_analysis_title_states.notification_baseline_state` は `initial` / `artifact` / `unknown`。
`artifact` だけが同一作品の `notification_baseline_artifact_id` を持ち、DB は形状と参照整合性を保証する。
これは画面用の current / previous pointer と独立した最後の成功入力であり、世代変更や画面 pointer の解除で消さない。
参照中の成果物は履歴整理から除外する。作品削除時は業務 command が参照を解放してから削除する。

default は `unknown`。新規作品を作成するアプリ command は、同一 transaction で `initial` を明示する。
0054 はこの保存形を追加し、0055 は既存 current pointer が同一作品の公開済み・検証済み成果物を指す場合だけ
`artifact` を初期化する。成果物がない作品も含め、それ以外は `unknown` のままとし、空であることから初回を推測しない。

producer は成功確定と同じ transaction で基準を進める。通知設定 OFF、手動・保守目的、入力差分なしの場合も進め、
後の成功で古い変更を再通知しない。`initial` では登録済み全試合を初回として扱う。
`unknown` や参照内容を読み出せない場合は初回に読み替えず、通知を省略して理由を記録する。
削除だけの差分は削除試合を掲載せず、影響する作品・シーズンの集計だけを含める。
入力の比較と通知対象の判断は Worker、読めない旧形式の集計を比較不能とする判断もアプリに置く。

## アプリケーションの更新境界

| command / 所有者 | 同じ commit に含めるもの |
| --- | --- |
| Worker の result 受付 | 親・payload・結果関連・対象一覧と、PENDING または取消状態 |
| momo-result API の結果通知設定変更 | ON/OFF、必要な世代加算、該当通知の未開始部分取消 |
| momo-result の対象変更 | 下書き確定・取消・削除、試合削除と、その対象を含む通知の未開始部分取消 |
| Worker の送出確定 / 分析成功 | 業務終端と、最後に取得した設定・世代・通知 snapshot の判断材料 |
| Worker の result 配送 command | claim、初回部分計画、開始、結果確定、失敗、期限回収の各短い更新 |
| momo-summit の出欠 command | Session の遷移と対応する attendance intent |

A/B の共通 gate は `pg_advisory_xact_lock(19790514, 1)`、attendance 配送は同じ名前空間の key 2。これらの値と取得順はアプリ間の排他契約であり、DB が業務上の集約単位を決めるものではない。

- result の設定・受付・配送 command は `READ COMMITTED` を明示する。
- 対象変更は業務行の更新をすべて終えてから result gate を取得し、対象一覧から通知を決定論的な順で lock・取消して commit する。通知がまだなくても gate を取得する。
- gate を保持する通知 command は業務行を `FOR UPDATE` しない。受付が先なら対象変更側が新規通知を取り消し、対象変更が先なら受付側が commit 済みの取消条件を読む。
- gate 取得後に追加の業務行 lock や Discord I/O を行わない。取消 helper の後に別の業務書込みを追加するときは command 全体の順序を再検討する。
- DB 機構だけでは漏れた writer を補えない。下書きや試合を変更する新経路には、同じアプリ command と競合・rollback test を追加する。

momo-result は確認・取消・試合削除に加え、マスター・開催削除時の古い下書き清掃もこの境界に含める。業務判断を trigger で補完する方法は採用しない。将来 writer / throughput が増えて gate を細分化する場合は、全 writer の取得順と競合試験を同時に改訂する。

## 設定と producer

ON/OFF が変わるたび世代を一つ進め、同じ値の保存では進めない。OFF と未開始部分取消は同一 command。再 ON でも取消済み ID・古い世代を復活させない。attendance には適用しない。

結果通知設定の照会・変更は momo-result API が担当し、共有 DB へ直接保存する。2種類をまとめて保存する command は共通 result gate の取得後に最新の両設定を読み、両方の期待世代を確認してから変更する。一方でも競合したら両方とも変更せず、変更のない種類は世代・更新日時を維持する。変更判定と世代の遷移はアプリに置き、OFF にする種類の未開始部分取消を同じ transaction へ合成する。

A は全画像の登録・処理終端が揃った送出確定 transaction、B は分析成功 transaction の末尾で result gate を取得し、設定行を組込み SELECT で読む。ON ならその世代と成功時点の固定内容を確保し、commit 後に Worker 親の有界キューへ一度だけ渡す。OFF なら送らない。B のメモ・表示名は、業務更新と gate 取得後の一括 SELECT の保存済み snapshot で固定する。その SELECT 後から commit までの編集は取り込み保証の対象外であり、このために編集側へ排他を追加しない。設定取得失敗を理由に業務成功を失敗させない設計は SAVEPOINT 等で明示し、後から現在の設定を読んで送出し直さない。

キュー満杯や停止による永続受付前の欠落は許容する。未受付通知を業務履歴から再構築したり、producer が送出を繰り返したりしない。

## 永続受付

Worker 親の受付処理がキューから固定済みの JSON を取り出し、業務確定とは別の短い transaction で保存する。共通 result gate を取得した後、親 ID・元ジョブの識別と取消条件を照合する。

| 受付時の判定 | DB の結果 |
| --- | --- |
| 新規で配送可能 | 親・結果関連・対象を同時に保存し、`PENDING` の commit 後に配送処理を起こす |
| 同じ識別・同じ内容 | 既存の ID と状態を維持する。本文整理後も新しい配送を作らない |
| 新規で取消条件に該当 | 同じ識別の終端行を `CANCELLED` で保存する |
| 識別と内容の競合、不正入力、未対応 version、上限超過 | 拒否し、既存行を維持する |

rollback すれば親・関連行は残らない。commit の応答を失っても、受付済みの行は DB から回収する。Discord への送達は各部分の配送処理が別に記録する。SQL bind、payload、認証情報はログへ出さない。

## 配送・取消・回復

Worker が保存 snapshot から描画し、初回に部分数・renderer version と `delivery_context={webOrigin, channelId}` を固定する。再試行は同じ本文・区切り・リンク・宛先で残りだけを配送する。部分番号は 0 始まりで連続し、N はそれ以前がすべて DELIVERED のときだけ開始する。

OCR v2 の renderer version は 2、分析 v1 は 1。claim と次回配送時刻は同じ対応 version 条件を使い、旧 OCR v1 を配送待ちとして選ばない。旧履歴は保存し、明示 retry も拒否する。

claim は送信開始ではない。各 Discord 呼出し直前に `begin` command が所有権・期限・取消・部分順序を検証して commit する。各投稿の成功・失敗は開始時の部分番号と有効な取得権を照合して記録する。Discord I/O 中に DB transaction を保持しない。実際の呼出しごとに新しい clock を使う。

A は下書き確定・取消・削除、B は掲載試合の一件でも削除されたら通知全体を取り消す。設定 OFF / 世代不一致も取消条件。既送信部分と開始済み部分は残し、未開始部分を CANCELLED にする。開始済みの message ID を同じ有効 token で記録できるが、親は CANCELLED のまま。残存試合だけの B を作り直さない。

PENDING → IN_FLIGHT → DELIVERED / PENDING / FAILED。取消済み A/B は再 ON、起動、手動再試行でも復帰しない。期限切れ claim も最大試行数へ加算され、FAILED は自動復帰しない。Worker CLI の `notifications inspect <ID>` で result の状態・部分送達・再送可否を確認する。`notifications retry <ID>` は、本文を保持する適格な FAILED の `retry_cycle` を進め、同じ ID / payload で次の有限 cycle を開始する。

失敗理由は `discord_unavailable`、`discord_rate_limited`、`delivery_uncertain`、`invalid_payload`、`unsupported_renderer`、`delivery_failed`、`attempt_limit`。外部例外全文は保存しない。旧 owner は確定できないが、Discord 受理後の停止では重複があり得る。安定 nonce は補助であり exactly-once を保証しない。

受付・起動・再接続・既存 supervisor の wake と DB の次回時刻で配送する。idle 中は通知専用の短周期 polling を行わない。長い通知は上限付き並行 slot で処理し、attendance の scheduler とは独立させる。

## 出欠アンケートと保持

Session の command は `enqueueOutboxInTransaction` で attendance intent を保存する。部分数は 1、既存 typed renderer が最新 Session を読む。Session ごとの revision / ordinal の順序を守り、先行 FAILED の後続を取り消す。

週次自動募集の停止通知は同じ attendance family を使い、`discord_notification_attendance.week_key` から `weekly_ask_schedules` を参照する。Session と週の両方を同時に参照しない。週ごとの revision / ordinal と永久 dedupe を保ち、Session の停止・再描画・reminder 完了処理を適用しない。旧 Session 削除後の両参照 NULL は履歴として保持し、新規の配送対象にはしない。停止状態と通知 intent は一 transaction で保存する。

Session の `week_key` は候補日の所属週であり、一意な開催識別子ではない。`source` は `manual` / `weekly_auto` / `postponed`、移行した履歴は作成経路を推測せず `legacy`。候補日は `occupies_date=true` の行で一意、進行中の4状態（ASKING / POSTPONE_VOTING / DECIDED / CANCELLED）は全体で最大1件。順延は親Sessionの終端化と子の作成を同じ transaction に含める。週次自動募集は週ごとに最大1件で、停止済みとの相互排他を受付commandが守る。

起動時は保持中の attendance FAILED と、それが原因の CANCELLED 後続だけを復帰させる。手動週取消・A/B は対象外。リマインド後の Session 完了・開催・参加者作成、message ID の CAS-on-NULL は維持する。

Worker は `result`、momo-summit は `attendance` について、終端から DELIVERED 7 日、FAILED / CANCELLED 30 日を過ぎた payload・parts・targets・delivery_context・最終エラーを整理する。attendance の追加 cutoff は保持を延ばす方向だけ。PENDING、IN_FLIGHT、claim / 送信中部分は整理しない。親の ID・dedupe・kind・version・hash・終端状態と A/B の元ジョブ一意性は永久保持する。本文整理後の閲覧・再送はできない。

## 導入順序と検証

以下は各 migration の導入時に用いた所有者と切替条件の記録である。

0041–0043 は旧 outbox を共有 table 群へ移し、開催履歴を守りながら旧 table を削除する。0044 は nullable delivery_context の追加、0045 は通知の業務関数・trigger の撤去。旧 migration は変更せず、保存済み通知・hash・設定世代・部分配送をそのまま残す。

全 writer・配送を停止し、復元確認済み backup と対応 commit を揃えて DB、Summit、momo-result API を一括で切り替える。旧 SQL 関数に依存する consumer / producer を残さない。新 producer の送出は設定連携・受付・配送が揃ってから有効化する。停止解除後は新規データを守る forward fix を原則とする。

旧 result に部分計画があり delivery_context が null の場合、Summit は宛先を推測せず unsupported_renderer にする。保持中の旧 renderer と宛先を特定できる回復版を用意するまで配送を再開しない。attendance はこの context を必要としない。

0056 は送出と固定 member の2表・宣言的な制約/index のみを追加する。既存 OCR job、通知 payload/hash/履歴は書き換えない。
メンテナンスでは旧受付を閉じて OCR と旧未配送通知を排出し、排出未完了なら切替を中止する。全 writer / cleanup / dispatch を停止して復元確認済み baseline を確保し、DB・API/Web・Worker・Summit を一括切替する。
再開後の新規業務書込みまたは外部送信より前なら対応 baseline 全体へ復旧できる。それ以降は新規データを保護した forward fix とし、旧 binary だけに戻さない。

0103–0106 は週単位の生成制限を候補日・進行中状態の制約へ置き換える。旧進行中 Session、PENDING / IN_FLIGHT / FAILED の attendance 通知、判別不能な SKIPPED、実募集の日付重複は移行前に拒否する。既存行の ID・週キー・状態・日時・関連・通知は保持し、作成経路は `legacy` として残す。証拠の揃った旧停止用 sentinel だけを日付占有から外し、旧 SKIPPED の週停止を独立した設定へ移す。旧手動・自動を曜日だけで分類せず、通知本文の整理済みで actor が不明なら NULL を保存する。`attendance-multiple-sessions-migration.test.mjs` が復元 copy の保持、各拒否条件、並行制約、旧通知関連と新しい週通知を検証する。

### 専用 DB での検証

検証は保存対象 compose volume を使わず、専用 PostgreSQL 18 container と `momo_db_test_*` DB を使う。`MOMO_DB_TEST_HOST` は localhost / 127.0.0.1 のみ。

テスト専用に作成した container であることと、`MOMO_DB_TEST_HOST` / `MOMO_DB_TEST_PORT` と `MOMO_DB_TEST_CONTAINER` が同じ container を指すことを確認する。host と DB 名の検査だけでは隔離を保証しない。`test:integration` は fixture を `TRUNCATE ... CASCADE` で初期化し、`test:migrations` は指定 container 内に一時 DB を作成・削除する。

この隔離条件を満たすテストは実 Discord 送信を行わない。依頼に必要な専用 container の準備、テスト実行、変更に起因する失敗の修正・再実行、自身が作成した一時資源の後始末は、都度の承認を待たずに進められる。

```bash
export MOMO_DB_TEST_DATABASE=momo_db_test_notifications
export MOMO_DB_TEST_USER=postgres
export MOMO_DB_TEST_PORT=5432
export MOMO_DB_TEST_CONTAINER=your-disposable-postgres-container
pnpm build
pnpm db:check
pnpm test:prepare
pnpm test:integration
pnpm test:migrations
```

テスト用 password は必要な場合だけ安全に注入する。DB integration は native constraint・保存・業務関数撤去を検証する。result の受付・競合・部分配送・再開は momo-result の Worker、対象変更と取消の原子性は同 API、attendance の業務遷移・配送は momo-summit の integration test で検証する。migration test は 0040 / 0043 の2種類の prefix に代表履歴・全5状態・部分配送を作り、pg_dump / pg_restore 後に最新 tail を適用して全行・旧 hash・migration 履歴を比較する。自身の一時 DB だけを後始末し、失敗を skip としない。

0056 の保持試験は直前の 0055 までの schema に旧 OCR v1 と業務履歴を保存し、dump/restore 後の tail 適用で既存全 table 行と migration hash が一致すること、新規2表が空であることを確認する。
