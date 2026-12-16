# Phase 1: トランザクショナルなグラフストレージ

**状態:** PostgreSQL 18.7 上で拡張インストールする `native-v1` ストレージと基本 SQL API。
隣接表現は `chunk-v2`。未リリースのトランザクション基盤であり、
ISO GQL エンジンのリリースではない。

[Phase 2h](phase_2h_node_labels_ja.md) でノード行レイアウトと形式を `native-v2` に更新した。
本ページのエッジ本体、トランザクション経路、隣接関係は引き続き適用する。
旧形式の DB は再作成する。

## 保存形式とプロトコル

### 確定した要件

容量の設計条件は、利用可能なストレージとハードウェアに応じて数億ノード規模の
グラフを扱うこと。これは要件であり、その規模を実測済みという表明ではない。
レイテンシ／スループットの数値目標は、実装が比較可能になった段階で、
ハードウェア、データ、クエリ意味論、耐久性設定、ワークロードを明示して
Neo4j／Apache AGE と比較した後に決定する。
小規模な Apple Container 試験を本番規模の性能の根拠にはしない。
同一グラフ内の複数テナント向けに、ノード・エッジ単位の RLS を必須とする。
開発中のディスク形式の互換性は不要とする。

隣接表現には、要素数を制限した Chunk（最大256要素）、近傍ごとの順序付き
ディレクトリ、トランザクショナルな Mutable Delta、明示的なバッチ Compaction を使う。
Chunk は圧縮したエッジ／隣接ノード ID の組を持ち、独立した可視性情報は持たない。
候補は必ず invoker の SQL executor と文 Snapshot で、正本エッジと可視な端点に
解決し直す。

Compaction の1つの文で、置換 Chunk を公開し、その同じ文 Snapshot 内の
Delta 版だけを退役させる。Compactor 同士はグラフメタデータ行で直列化し、
全エッジ writer が取得するロックは設けない。
この文の中だけで一時的な CTID を使い、退役対象の Delta 版を正確に特定する。
READ COMMITTED の並行更新の再検査で、新しい版を退役させてはならない。
CTID をグラフの同一性として永続化することはない。
その Snapshot 外の新規 Delta 挿入は残る。並行削除についても、読取り時に
正本を再検査するためエッジは復活しない。
古い Snapshot 向けの Chunk／Delta 版と standby の回収限界はコア MVCC が保持する。
両方向の更新と公開はコアのトランザクション commit／WAL で原子的にし、
独自のコミット順、ポインター交換、reader pin、WAL rmgr は導入しない。

派生トポロジーから別テナントの ID が漏れてはならない。RLS 適用中および所有者以外の
読取りは、生の Chunk でなく索引付きの正本 SQL を使い、
これを明示的な安全性／性能のトレードオフとする。
所有者／BYPASSRLS の扱いは PostgreSQL の規則に従う。
Compaction はフィルターされないグラフ全体の可視性を要求する。
所有者権限のキャッシュ保守トリガーは、拡張管理者の definer API ではなく、
グラフ所有者が所有するグラフローカルな関数とする。

### ノード／エッジの正本と有界隣接関係

`graph_node_am` と `graph_edge_am` は専用 routine とタプル slot を使い、
コア heap routine やコールバックの浅いコピーは使わない。
`src/native/pg/` の `heapam.c`、`heapam_handler.c`、`rewriteheap.c` は
PostgreSQL 18.7 から適応し、PostgreSQL License を維持する。独自の統合コードは MIT。
ビルドと実行には監査対象の PostgreSQL 18.7 を要求し、更新時はガードを緩めるだけでなく、
上流の変更の統合と受け入れ試験を要求する。

標準のページヘッダー、line pointer、FSM／VM、heap MVCC ヘッダーを維持する。
PostgreSQL 18 の属性数／トランザクション mask と重ならない `0x0800` フラグで
専用本体を識別する。コマンド ID、XID、MultiXact、HOT chain、freeze、SSI は、
適応した heap の状態機械と、ヘッダーだけを扱うコアの可視性／保守関数を使う。
専用 slot は物理タプルと buffer pin を保持し、SQL や索引式で要求された列までを
復号する。1バイトヘッダーのインライン値は通常の heap slot と同様に、
タプルが有効な間はそのバイト列を直接参照する。それ以外の参照渡しの値は
slot が所有する整列済みメモリにコピーする。
固定のタプル記述子を持つ slot では列構成を一度だけ確認し、復号するネイティブフレームは
毎回検証する。行全体を要求する処理には従来どおり論理タプルを構成する。
relation descriptor や AM ポインターは差し替えない。

INSERT、COPY／multi-insert、speculative insertion、UPDATE はコア TOAST 処理後に符号化する。
UPDATE の HOT／索引判定では復号した論理属性を比較し、削除でもコア TOAST に復号済み属性を渡す。
大きなラベル／プロパティには通常の heap TOAST relation を使い、レコード全体を外部化しない。
CLUSTER／VACUUM FULL は論理的なソート／再構成の前に復号し、再 TOAST 後に再符号化する。
物理 heap WAL は専用本体のバイトと互換な MVCC ヘッダーを保持するため、
復旧に独自 rmgr や preload は不要。

グラフごとにノード・エッジを別 relation に保存する。
出方向 `(source, id)` と入方向 `(target, id)` の B-tree に反対側の端点を INCLUDE する。
これらは正本の読取りと Chunk 再構築にも使う。エッジタプルを引き続き正本とし、
プロパティのみの更新ではトポロジーを保守しない。

`_adj_base` のキーは `(node_id, incoming, upper_id)` とする。
各ディレクトリ要素は、直前の境界を超え、自身の上限以下の ID を担当し、
最初の下限はゼロとする。dirty なエッジ ID 以上の最初の上限から Chunk を求める。
該当要素がなければ、最大 graph ID を上限とする仮想的な空の末尾区間を使う。
空 Chunk を削除すると、次の要素の担当区間が広がる。
高次数ノードもグラフ全体を1つの配列にせず、有界 Chunk に分割する。
大域的な ID の欠番によって Chunk を分けることはない。

payload は引き続き `PGA1` ヘッダー、符号なし base-128 の要素数、
正のエッジ ID 差分と隣接ノード ID の順で格納する。
エッジ ID 順に並べ、復号時は不正形式、オーバーフロー、非正規表現、末尾の余剰バイトを拒否する。
ホストのバイト順序には依存せず、圧縮率や性能優位は主張しない。

`_adj_delta` のキーは `(node_id, incoming, edge_id)` であり、大域的な ID の bucket は持たない。
方向別エッジ要素ごとに現在の MVCC 行を持ち、挿入／削除を記録する。
グラフローカルな AFTER トリガーが、許可された直接 SQL も含めて両方向を保守する。
読者は Base／Delta 候補をエッジ ID で重複排除し、正本を再検査する。
空になった置換 Chunk は削除する。
`_graph.generation` は確認用の Compaction バッチ番号であり、
コミット順や可視性を決めるものではない。古い物理版の回収は通常の VACUUM のみが行う。

`gql.compact(p_graph, p_max_chunks DEFAULT 128)` は、指定した数までの dirty な近傍を
処理し（`1..65536`）、作業単位数を bigint で返す。
1単位では隣接する最大2つの既存 Chunk（512要素）と、
その区間の先頭256版までの Delta を統合する。
最大768組の候補を正本エッジで再検査し、生存要素をソートして、
各256要素以下の Chunk を最大3つ公開する。
中間境界には実際の末尾 ID を使い、最後の Chunk は選択区間の上限を維持する。
不要なディレクトリ要素と、選択した Delta の正確な版を同じ文で退役させる。

dirty な近傍は再帰的な keyset seek で選び、高次数ノードの全 Delta を
走査して distinct を求める処理を避ける。
再構築の候補は既存 Chunk と選択済み Delta に限り、
区間内の正本エッジ全体を走査する方式にはしない。未選択の Delta は重ね合わせて読む。
これらは要素数／作業単位数の上限であり、レイテンシや物理 I/O 全体の保証ではない。
局所的な統合であり、任意の更新後に全体で最小の Chunk 数になる保証はない。

現在の backlog を解消するには、戻り値がゼロになるまで繰り返す。
自動バックグラウンド Compactor はなく、保守しなければ Delta／tombstone が増加する。
Compaction 成功後も、長時間 Snapshot によって旧版が残る場合がある。
`native-v1` は未リリースの heap アダプター形式を置き換えるため、
インプレース更新でなく開発 DB を再作成する。
`chunk-v2` のディレクトリアルゴリズムと `PGA1` 隣接 payload は維持する。

**専用ノード／エッジレコード、Table AM 統合、有界隣接関係を実装した。**
トランザクション基盤であり、GQL エンジン、本番投入可能性、
容量／性能の実測上の優位を表明するものではない。
標準 MVCC ヘッダーの負担と論理 materialize のコストは残る。
今後のページ／MVCC 変更では[レビュー](design_review_ja.md)のゲートを再適用する。

| ゲート | `native-v1` での決定 |
| --- | --- |
| R1: 可視性 | 専用ノード／エッジの MVCC ヘッダーを正本とし、適応した PostgreSQL heap の状態機械でコマンド ID、子トランザクション、freeze、MultiXact を維持 |
| R2: 公開／回収 | 1つの SQL 文で Chunk を公開し、その Snapshot の Delta を退役。commit、コア WAL／MVCC、VACUUM が原子性と回収限界を提供 |
| R3: SSI | 空の入出範囲も含め、非公開 Chunk／Delta または正本エッジを SQL executor／索引走査で読む。両方向の Delta 更新もコア SSI に参加 |
| R4: ID／整合性 | グラフ単位のスキーマ、共有採番／ID 台帳、ノード専用 FK、端点ロック順、RESTRICT ノード削除 |
| R5: 認可 | invoker ACL とノード／エッジ RLS、デフォルト拒否の非公開隣接関係、グラフ所有者だけの保守トリガーと全体可視の Compaction |
| R6: ライフサイクル | ユーザー所有オブジェクトの通常の依存関係と dump 順序を使い、config dump 登録が必要な拡張メンバーテーブルを持たない |
| R7/R8: API／資源 | 型付き SQL 列と有界 directed walk を提供。GQL 構文／パス意味論ではない |
| R9: 受け入れ | 参照モデル比較、並行処理、復旧を扱い、性能優位は主張しない |

### レコード本体 codec と対応範囲

`src/record.c` が提供する保存用レコードの本体は次のとおり。

| 種別／版 | 本体 |
| --- | --- |
| Node `0x31` | タグ、8バイト ID、`text[]` ラベル datum、JSONB datum |
| Edge `0x22` | タグ、8バイト ID、8バイト source、8バイト target、text ラベル datum、JSONB datum |
| Node `0x41`、Edge `0x32` | 同じ列構成で、JSONB datum の代わりに `gql.property_map` datum |
| Edge `0x42` | 型付き辺の端点 ID の直後に1バイトの方向フラグを追加（`0` は無向、`1` は有向） |
| Node `0x51`、Edge `0x52` | 型付きレコードのラベル datum の直前に16バイトの要素識別用 UUID を追加。辺の方向フラグは維持 |

直接 SQL の作成 API では引き続き JSONB 形式が既定。型付き形式は SQL で宣言した
ネイティブテーブルと[型付き開放グラフ](phase_2g_property_types_ja.md#型付き開放グラフ)で利用できる。
プロパティ列には通常の PostgreSQL の MVCC、TOAST、列権限が適用される。
別途 JSONB 列を持ったり二重書込みしたりする必要はない。

ID は正の符号付き64ビット値で、ビッグエンディアンとする。
datum には PostgreSQL の varlena ヘッダーを残し、可能な場合は1バイトに短縮する。
列ごとの alignment padding と、SQL の `kind` text の保存は省略する。
保存する値にはインライン、圧縮、通常の on-disk TOAST 参照を認め、
indirect／expanded ポインターは拒否する。
復号 view は非整列の場合がある入力バイトを参照する。4バイトヘッダーの値や
外部参照は、SQL 利用前に整列した論理 datum へコピーする。

読取りではフレーム境界、種別／版、ID 範囲、datum ヘッダー、入力の完全消費を確認する。
**JSONB 全体を検証するものではない。**
datum は PostgreSQL とその toaster が生成したものを前提とし、
信頼できない任意のバイナリ入力には使わない。任意のネイティブレコード本体を復号する SQL API はインストールしない。
当初のインライン専用 `0x11/0x12` codec は型付き入力の回帰試験用に残し、
外部／圧縮 datum の拒否と最上位 JSONB object ヘッダーの検査を行う。

別途、論理値、符号付き32ビットの `INTEGER`、有限の binary64 `FLOAT`、
バイト長で区切る UTF-8 `STRING` の型付きスカラーコーデックがある。型タグで
整数のゼロと `FLOAT` のゼロを区別し、binary64 の符号ビットを保持する。
文字列には U+0000 も格納できる。任意設定の型付きグラフではこのコーデックを整列済みの
プロパティマップに使う。既定の形式は引き続き JSONB。マップの v1 では各項目にスカラー値が
必要となる。v2 では1バイトのタグが明示的な NULL を表し、そのような項目がある場合だけ v2 を使う。

隣接 codec と異なり、varlena と JSONB の内部表現は PostgreSQL のメジャー版と
アーキテクチャに依存する。可搬な交換形式ではない。
本体 codec 自体は可視性を所有せず、外側の専用 MVCC ヘッダーと Table AM が担当する。

論理列構成は固定する。拡張所有の `ddl_command_end` event trigger が、
不適合な列の追加・削除・改名・型変更を拒否する。
対になる `ddl_command_start` trigger は専用 AM への変換を拒否し、
既定 AM が専用の場合の `SET ACCESS METHOD DEFAULT` も含める。
読取り／書込み経路も descriptor を検査する。
索引、ポリシー、権限、relation／schema の改名、VACUUM、対応する rewrite は通常の動作を維持する。
Table AM の変更は非対応とし、layout trigger は無効化しない。
専用行の変更／rewrite はすべての `wal_level` で動作する。
専用テーブルが論理ロギング対象（`wal_level = logical`）の間、新しい行版は
コンパクトな専用本体ではなく標準 heap 形式で格納・WAL 記録されるため、
論理デコードはグラフの挿入、更新（TOAST を含む）、削除を通常の heap タプルとして読める。
削除と更新は復号した旧行から replica identity を記録する。読取りは両形式を受け付けるため、
どちらの設定で書いた行も `wal_level` 変更後に読取り・更新できる。デコード結果は `test_decoding` で確認しており、論理レプリケーションの購読側での適用は未検証。

## グラフ所有権と ID

`gql.create_graph(graph_name text)` は、呼出し元を所有者とする新規スキーマを作る。
名前は大文字小文字を区別し、空を認めず、`max_identifier_length` バイト以下とする。
既存スキーマはエラーとし、無断で取り込まない。
DB の CREATE 権限と予約名制限は PostgreSQL が検査する。

スキーマは `_graph`（`gql.storage_version` の1行と世代）、
`_ids`（永続 ID 予約と要素種別）、`id_seq`、`nodes`、`edges`、
`_adj_base`、`_adj_delta`、ローカルな `_record_adjacency()` トリガー関数を持つ。
`gql.graphs` は PostgreSQL カタログから
目印付きスキーマを見つける。グラフを開く際には relation ロック下で、
メタデータの版、必須 relation、AM、永続性、共有メタデータの RLS 設定を確認する。
スキーマ DDL によって古くなる独立したグラフ台帳キャッシュは持たない。
[GQL DDL](phase_2_graph_ddl_ja.md) で作成したグラフの `graph_name` は復号後の名前で、
このストレージ API には `storage_schema` を指定する。

SQL の要素キーは **(グラフ, graphid)**。異なるグラフの同じ数値は別要素である。
端点引数は選択したグラフ内で解決し、スカラー ID 自体は出身グラフを持たない。
大域的なグラフ UUID はない。
スキーマの改名でグラフの SQL 名が変わっても、保存済みの要素 ID は変わらない。

ノードとエッジは正の bigint sequence と `_ids` の主キーを共有する。
生成される種別列と FK により、ノード用の予約をエッジに流用できない。
コミット済みの予約は要素の削除後も残し、再利用を防ぐ。
挿入トリガーで、予約の128ビットのランダムトークンが現在のバックエンドの
トランザクション（その子トランザクションを含む）と一致することも要求し、
許可された直接 SQL でも削除済みのコミット済み ID を復活させない。
予約と挿入は同じトランザクションで行う。
まだコミットしていない ID は、その同じトランザクション内で削除／再挿入してよい。
`native-typed-v3` では、同じ予約 ID でも挿入のたびに新しい `_incarnation` UUID を
割り当てる。挿入時に指定された UUID は採用せず、通常の更新やネイティブ行の書換えでは
保存済みの UUID を維持する。この列は既存の SQL 要素スナップショットに含まれず、
それ自体は GQL 参照ではない。
所有者以外の `_ids` SELECT ポリシーは、広いテーブル権限があっても、
コミット済みの要素／履歴 ID ではなく現在のトランザクションの予約だけを見せる。
トークンは PostgreSQL の strong random source で生成し、子トランザクションを跨いで保持し、
commit／abort／prepare で無効化する。読取り時の検査は standby 上も含めて
XID の採番もトークン生成も行わない。これは予約元の判定であって行の可視性ではなく、
コア MVCC を引き続き正本とする。生の32ビット `xmin` と異なり、
凍結後の XID 値や再利用に依存しない。
論理復元でも古いトークンを保存し、それを現在の予約にしない。
writer は `_ids` を INSERT RETURNING で予約し、同じトランザクションで要素を挿入できる。
API はこれを自動的に行う。
ロールバック、書込み失敗、クラッシュによる欠番は正常であり、
未コミットの ID を永続的な同一性として公開しない。
sequence は循環せず、枯渇時は PostgreSQL の `2200H` を返す。
現在の予約履歴はグラフ全体を削除するまで増加する。

端点 FK は同じグラフのノードテーブルのみを参照する。
`create_edge` は採番前に、両方の可視ノードを ID 昇順に `FOR KEY SHARE` でロックし、
自己ループのノードは一度だけロックする。
invoker の BEFORE トリガーが直接 INSERT にも端点検査を適用し、
PostgreSQL の RLS を迂回する FK 検査を使って不可視端点に接続することを防ぐ。
許可された直接 SQL も含め、整合性の最終的な正本は FK とする。
参照されたノードの削除は cascade ではなく RESTRICT。
ID と端点は変更できず、プロパティは置換できる。
デッドロックや直列化失敗は呼出し元に通知し、その単位で再試行させる。

## SQL API

すべて `gql` 内の関数で、グラフ名は `text`、ID は `gql.graphid`。
プロパティは非 NULL の JSONB object、ラベルは空でない text とする。

| 関数 | 結果 |
| --- | --- |
| `create_graph(p_graph)` | `void`。トランザクショナルにスキーマ作成 |
| `drop_graph(p_graph)` | `void`。**DROP SCHEMA CASCADE** により全内容と依存オブジェクトを削除。所有権が必要 |
| `create_node(p_graph, p_properties DEFAULT jsonb_build_object())` | 採番したノード ID |
| `create_edge(p_graph, p_source, p_target, p_label, p_properties DEFAULT jsonb_build_object())` | 採番したエッジ ID |
| `delete_node(p_graph, p_id)` / `delete_edge(p_graph, p_id)` | 生存中の要素を削除したか |
| `set_properties(p_graph, p_id, p_properties)` | 生存中の要素を更新したか。object のマージではなく置換 |
| `nodes(p_graph)` | `(id graphid, properties jsonb)` |
| `edges(p_graph)` | `(id graphid, source graphid, target graphid, label text, properties jsonb)` |
| `walk(p_graph, p_start, p_max_hops, p_direction DEFAULT 'out', p_max_results DEFAULT 100000)` | `(depth integer, node_id graphid, edge_ids graphid[])` |
| `compact(p_graph, p_max_chunks DEFAULT 128)` | 処理した有界な dirty 近傍の作業単位数。グラフ所有権とフィルターされない可視性が必要 |

```sql
CREATE EXTENSION pg_gql;
SELECT gql.create_graph('example');
SELECT gql.create_node('example', jsonb_build_object('name', 'one'));
SELECT gql.create_node('example', jsonb_build_object('name', 'two'));
SELECT gql.create_edge('example', '1', '2', 'LINK');
SELECT depth, node_id, edge_ids
FROM gql.walk('example', '1', 3) ORDER BY depth, edge_ids;
SELECT gql.compact('example');
```

`edges` は可視なエッジと両方の可視端点を要求する。
開始ノードが可視なときだけゼロホップを含め、不可視の中間ノードやエッジは辿らない。
ホップ上限は `0..3`、方向は `out`／`in`。ノード／エッジの反復と多重エッジを認める。
エッジ ID は開始ノードにならず、結果の暗黙の順序もない。
参照モデルの walk 契約であり、最短路、trail、GQL の意味論ではない。
JSON null と属性欠落には SQL／JSONB の区別を維持する。

読取りは STABLE で文の Snapshot を使い、外側のプランナーからは不透明な Function Scan。
同じ SQL コマンド内の別箇所の更新はその Snapshot に見えず、
次のコマンドから自分の更新を読める。更新は VOLATILE。
READ COMMITTED、REPEATABLE READ、SERIALIZABLE、SAVEPOINT／rollback は
通常の PostgreSQL の規則に従い、暗黙に再試行しない。

`max_results` は `1..1000000`、ゼロホップを含む件数を制限する。
超過した最初の行で `54000` を返し、結果を黙って切り詰めない。
関数結果は公開前に materialize する。PostgreSQL executor／tuplestore の
メモリ計上、`work_mem` の spill、`temp_file_limit`、キャンセル、
`lock_timeout`、`statement_timeout` が適用される。
この上限が制限するのは walk の出力行数であり、
グラフの大きさ、計画処理量、中間メモリすべての上限ではない。

必須引数の NULL は `22004`、不正値は `22023`。
グラフ／relation 不在や権限不足は PostgreSQL のエラーを維持する。
不正端点は `23503`、参照中ノードの RESTRICT は `23001`。
妥当な ID の対象が存在しない削除／属性更新は false とするが、不正入力を false にしない。
古い予約や異なる種別の予約による直接挿入は `23505` とする。
非対応の形式／メタデータは `55000`。
`_graph` の RLS、ID 変更、TRUNCATE は `0A000`、
フィルター適用中または所有者以外の Compaction は `42501` とする。
不正な圧縮 Chunk は `22P03` とする。

## 権限

公開グラフ API はすべて invoker 実行であり、SECURITY DEFINER ではない。
管理者が対象呼出し元に `USAGE ON SCHEMA gql` を与える。
メタデータ専用の `gql.graphs` view には PUBLIC SELECT を与えるが、グラフデータの権限ではない。
グラフを開くには、そのスキーマの USAGE と `_graph`、`nodes`、`edges` の
テーブル単位 SELECT が必要。writer はさらに `_ids` の SELECT／INSERT が必要。
更新文には追加の通常の権限検査が適用される。
名前を quote、値を bind し、信頼する search path では `pg_temp` を末尾に置く。
DDL／ACL 変更をグラフプランキャッシュで隠さず、再解決する。
自分が所有しないグラフを削除できない。

既存ロール `app_reader` と `app_writer` に対し、
管理者およびグラフ所有者から必要に応じて付与する。

```sql
GRANT USAGE ON SCHEMA gql TO app_reader, app_writer;
GRANT USAGE ON SCHEMA example TO app_reader, app_writer;
GRANT SELECT ON example._graph, example.nodes, example.edges TO app_reader, app_writer;
GRANT SELECT ON example._ids TO app_writer;
GRANT INSERT ON example._ids, example.nodes, example.edges TO app_writer;
GRANT UPDATE (properties) ON example.nodes, example.edges TO app_writer;
GRANT UPDATE (id) ON example.nodes TO app_writer;
GRANT DELETE ON example.nodes, example.edges TO app_writer;
GRANT USAGE ON SEQUENCE example.id_seq TO app_writer;
```

`UPDATE (id)` は明示的な端点 key-share ロックに必要だが、
ID の変更自体はトリガーが禁止する。アプリケーション writer には
`_graph` の変更権限や `_ids` の UPDATE／DELETE を与えない。
グラフ所有者とスーパーユーザーは信頼する管理者であり、自分の DDL から隔離しない。
列単位だけの読取り権限は未対応。

共有グラフでは、**両方**の要素テーブルで RLS を有効化し、適切なポリシーを定義する。
たとえば DB ロールがテナントを識別する場合は以下のとおり。

```sql
ALTER TABLE example.nodes ENABLE ROW LEVEL SECURITY;
ALTER TABLE example.edges ENABLE ROW LEVEL SECURITY;
CREATE POLICY tenant_nodes ON example.nodes
    USING (properties->>'tenant' = current_user)
    WITH CHECK (properties->>'tenant' = current_user);
CREATE POLICY tenant_edges ON example.edges
    USING (properties->>'tenant' = current_user)
    WITH CHECK (properties->>'tenant' = current_user);
```

SELECT、INSERT／WITH CHECK、UPDATE、DELETE は PostgreSQL のポリシーを使う。
FORCE RLS、所有者／BYPASSRLS の例外、restrictive policy、`row_security=off` も
コアの意味論を維持する。更新 API の検査対象は更新する要素テーブルであり、
両方のテーブルのポリシーで意図するテナントモデルを表現する。
純粋な graph-ID 比較の alias はコア int8 の LEAKPROOF 特性を維持し、
RLS 中も ID 条件を索引に使えるようにする。入力／cast の検証関数は leakproof にしない。

**RLS には性能コストがある。** ポリシー評価と可視端点検査が追加され、
条件 pushdown が制限される場合があり、RLS 適用中は圧縮隣接関係でなく
索引付きの正本 SQL を使う。同等のアクセス意味論を明示して RLS 有効／無効を別々に測定し、
見えない最適化としてポリシーを無効化しない。
実測例は[読取りベンチマーク](phase_2r_rls_benchmark_ja.md)を参照。
RLS は PostgreSQL の制約／sequence／タイミングの副次的な情報経路までは排除しない。

非公開の隣接テーブルは SELECT を広く付与してもデフォルト拒否の RLS で保護する。
更新権限を与えたり、そのポリシーを変更したりしない。
ローカルな `_record_adjacency()` SECURITY DEFINER トリガーはグラフ所有者としてのみ動作し、
派生トポロジーを保守するが、要素更新を認可するものではない。
PUBLIC の EXECUTE 権限は剥奪する。要素ポリシーは AFTER トリガーの前に、
元の invoker として適用する。スキーマと関数の所有権は揃えて維持する。
共有形式マーカー `_graph` の RLS は未対応とし、黙って迂回しない。

## 保守・復旧・互換性

固定列、制約、トリガー、AM を維持する範囲で、通常の
VACUUM／FREEZE／ANALYZE、REINDEX、CLUSTER、TOAST、属性索引、
スキーマ改名に対応する。列の追加／削除と AM の変換は拒否する。
構造の置換、制約／トリガーの削除、relation 改名、sequence リセットは
対応するグラフ管理操作ではない。TRUNCATE は明示的に拒否する。
ID 名前空間をリセットするにはグラフを削除して再作成する。

現存するグラフが小さくても ID 台帳は成長する。新規グラフでは `_ids` に限り、
autoanalyze を開始する変更件数の基本しきい値を1,000件にする。PG18 の既定設定で
小規模な台帳が自動分析されると、その後の書き込み集中時に外部キー検査が全件走査を
再利用する場合があるためである。
分析のスケール係数、自動 VACUUM、サーバー全体の設定は変更しない。

既存グラフと復元したグラフは個別の設定を維持する。所有者は
`ALTER TABLE graph_name._ids SET (autovacuum_analyze_threshold = 1000)` で同じしきい値を
適用でき、`RESET (autovacuum_analyze_threshold)` でサーバー設定に戻せる。
小規模な台帳に対する手動の `ANALYZE` や `VACUUM` では引き続き全件走査が
選ばれることがある。台帳の成長後に書き込みが遅くなった場合は
`ANALYZE graph_name._ids` で計画を更新できる。台帳の行や制約は変更しない。
[書き込みベンチマーク](engine_comparison_ja.md#pggql-の書き込み飽和を診断する)を参照。

グラフ relation はユーザーオブジェクトであり、
拡張インストール中に作る拡張メンバーではない。
`pg_dump` はメタデータ、予約履歴、sequence 状態、データ、ACL、制約を
通常の依存関係順で含める。他の PostgreSQL オブジェクトと同様、
所有権を含む dump を復元する前にロールを用意する。
生存するグラフの依存関係がある場合、明示的な CASCADE がなければ
`DROP EXTENSION` を拒否する。CASCADE はグラフ relation を破壊し得る。
発見／後始末のための event trigger やコアカタログ変更は不要。

WAL はコア heap／B-tree／sequence のみで、独自 rmgr や
`shared_preload_libraries` の設定は不要。
復元先や物理レプリカでも、グラフを問い合わせる前に同じ拡張バイナリを導入する。
TAP は Compaction commit 前後のプロセスクラッシュの replay、論理復元、`pg_basebackup`、
hot standby の読取り／昇格、エッジ置換前の名前付き地点への archive PITR を扱い、
両方向の探索、TOAST 属性、RLS を照合する。電源断の模擬や論理レプリケーションの購読側は検証しないが、
`wal_level = logical` での専用行の挿入、TOAST 更新、rollback、削除の `test_decoding` 出力、
それらの行のクラッシュ回復、`replica` へ戻した後の読取りと更新は確認する。

`storage` は独立した参照モデルとの開始点／方向／ホップ数の24通りを比較し、
ID 枯渇、rollback、資源上限、保守も扱う。
`storage_acl` は非スーパーユーザーの GRANT／REVOKE、一時型による名前の隠蔽を対象とする。
`storage_rls` はテナント、不可視の中間／端点、直接更新、WITH CHECK、
ポリシー／ロール変更、FORCE／BYPASSRLS、非公開キャッシュ／予約、
ID 条件の索引利用を扱う。
`storage_adjacency` は codec、有界バッチ、疎な ID の格納密度、3分割、
隣接 Chunk の統合、rollback、空 Chunk の退役、64ビット最大 ID を扱う。
`storage_record` は内部レコード本体の往復、短いヘッダーへの切替境界、
非整列 view、TOAST 済み入力、不正な型付き値、フレーム境界／ヘッダーの破損を扱い、
専用 Table AM の検証ではない。
`storage_native` は物理フレーム、freeze、TOAST 所有先を検査し、
COPY、専用 slot から直接の INSERT／RETURNING、HOT／非 HOT 更新、speculative write、
外部値の削除、並行／式索引、CLUSTER／VACUUM FULL、
bitmap／TID／sample scan、並列 worker、JIT、不適合 DDL の拒否を扱う。
ネイティブ isolation spec は全3分離レベルの端点競合、
VACUUM を跨ぐ古い Snapshot、SSI phantom、逆向き端点、並行する自己ループを扱う。
Compaction の順序では、古い読者の保持、公開／rollback、並行削除、
Compactor 間の競合、公開がブロックされている間の新着、
Compaction の Snapshot 後に上書きされた Delta 版の保持を追加する。
`storage_chunk_directory` は分割／統合を跨ぐ古い Snapshot と VACUUM、
分割の公開待ち中の新着を追加する。復旧試験でも未コミット／コミット済みの
ディレクトリ分割、論理復元、standby 上の統合を確認する。
`storage_native_speculative` は事前検査後の一意索引競合を強制し、
専用行の speculative abort／retry と TOAST 行の漏れがないことを確認する。
元の参照モデル試験とともに Apple Container の `make test` で実行する。

`0.1.0` は未リリースのため、インストール SQL の変更後は開発 DB を再作成する。
拡張更新スクリプト、`pg_upgrade` 経路、他メジャーの ABI、独自形式の互換性、
性能目標、GQL の型付き属性／グラフ値型、パーサー、
Custom Scan はこの実装単位の対応表明に含めない。
