# アーキテクチャ設計レビュー

**レビュー日:** 2026-11-18  
**対象:** 設計ドラフト 1.0 の日英両版  
**初回判定:** アーキテクチャの方向性は妥当。ただし、以下の P1 設計ゲートを
解消するまでは、新しい物理形式のストレージ実装に着手すべきではない。

日英のドラフトに実質的な内容差はない。提案構文と実装済み機能を区別し、
Table AM による MVCC の自動提供を前提とせず、SQL パーサーの拡張境界を
認識している点は適切。現在はインストール対象の `native-v1` が専用レコード本体を、
Phase 2a が最初の実験的なパターン／フィルター／射影 IR を提供する。
完全な GQL 共通 IR は引き続き目標とする。
性能や標準適合性の実証を表明するものではなく、限定的な解決は後段に記録する。

元の「承認済み基本設計」という表記は実際の成熟度と一致しないため、
両版をドラフト表記に変更した。第15節に設計ゲートを追記するが、
ストレージアルゴリズムを暗黙に決定するものではない。

P1 は該当実装の前に整合性・回復可能性の契約を具体化する必要がある事項、
P2 は機能の実装・対応表明の前に API・範囲・受け入れ条件の決定が必要な事項を示す。

## 指摘事項

### R1 — P1: `xmin`／`xmax` だけでは隣接関係の可視性を定義できない

**対象:** 第5.1節、第6.1節、第7.1節。

Delta の模式図にはトランザクション ID がある一方、Base には可視性情報がない。
隣接エントリ自身が MVCC を保持するのか、正本の可視なエッジ版を
再確認する候補索引なのかが未定義。トランザクション ID の大小だけで
統合すると、未コミット／中止トランザクション、自己コマンドの可視性、
Subtransaction、長時間 Snapshot で誤った結果を返す。

**必要な決定:** 正本と Snapshot による再確認契約を明記する。
隣接側が可視性を持つなら、トランザクション状態、Command ID、
Subtransaction、更新、Freeze／周回、MultiXact を使う場合の扱いを定義する。
エッジタプルが持つなら、安定 ID から版を解決する方法と読取りコストを定義する。
同一／後続コマンドの読取り、SAVEPOINT の rollback、中止された削除、
旧 Snapshot、Freeze を検証してからレイアウトを選択する。

### R2 — P1: Compaction の公開・回収プロトコルがない

**対象:** 第6.1〜6.3節、第7.4節。

「Snapshot を考慮した統合」だけでは、Compaction の境界確定後に旧 Delta へ
書き込まれる競合や、読者が参照中の Base が回収される競合を防げない。
エッジ本体・出方向・入方向のページを個別に更新する場合も、
障害復旧と公開の順序を明示する必要がある。

**必要な決定:** 世代、書き手の切替／境界、読者の pin、ロック順、
永続的な公開、Edge ID による重複排除、PostgreSQL の回収可能時点と
standby の読者を尊重した旧世代回収を定義する。
Generic WAL の標準ページ形式と `MAX_GENERIC_XLOG_PAGES` 制限を考慮し、
1件の WAL レコードで無制限のページを原子的に扱えると考えない [2]。
公開前後のクラッシュと Compaction 中の挿入／削除を注入し、
新旧 Snapshot の両方向探索を正本エッジ走査と比較する。

### R3 — P1: 独自探索経路は SERIALIZABLE の保護を自動継承しない

**対象:** 第7.2節、第8.2節、第9.2節。

隣接バッファを直接読む Custom Scan は、通常の索引走査経路を通るとは限らない。
Index AM での自動的な粗粒度 Predicate Lock は、
この独自経路で空の隣接範囲へのファントム挿入を検出できる証明にはならない [3]。

**必要な決定:** 結果なしの探索と入方向探索を含む全読取り・全書込みを、
PostgreSQL SSI の read/write 競合検査に対応付ける。
必要なら正しく接続した relation 単位の粗粒度 Predicate Lock から始めて細粒度化する。
Write skew と空の隣接範囲への挿入を isolation test の実行順序に含め、
直列化不能な履歴では serialization failure を必須とする。
未対応の分離レベルを互換と称さず、明示的に拒否する。

### R4 — P1: グラフ識別と端点ロックが曖昧

**対象:** 第4.1〜4.3節、第6.3節、第7.2節。

要素 ID は「グラフ内で一意」だが、概念テーブルにはグラフ所属列がなく、
グラフごとに relation を所有するという定義もない。
Snapshot 上の端点存在確認だけでは、エッジ挿入のコミット前に
別トランザクションが端点を削除する競合を防げない。

**必要な決定:** グラフ自体の ID と要素の `graphid` を区別する。
グラフ別 relation かグラフ／要素の複合キーかを選び、グラフをまたぐ端点を防ぐ。
ID の採番・再利用・枯渇時の扱いを定義する。
端点ロック、ノード削除（`RESTRICT` または cascade）、端点変更、
自己ループを含む一定のロック順序を具体化する。
削除対挿入、逆順の端点、多重エッジ、別グラフ参照を全対応分離レベルで検証する。

### R5 — P1: ネイティブ実行経路の認可設計が欠けている

**対象:** 第4.2節、第7.3節、第8.2節、第9.2節。

SQL 関数の実行権限は、すべてのグラフ・属性・格納 relation に対するアクセス権を
意味しない。直接アクセスするグラフ演算子は、明示的に組み込まなければ
SQL の通常の権限検査や行セキュリティ検査を迂回し得る。

**必要な決定:** グラフ所有者、スキーマアクセス、グラフ／relation の ACL、
同一グラフを共有するテナント向けに、ノード／エッジ RLS を正しく適用する方針を定義する。
RLS 対応は必須要件となり、RLS 有効な要素テーブルを一律拒否するだけでは製品要件を満たさない。
呼出元権限での実行、安全な名前解決、パラメータ束縛、
ACL／スキーマ変更後のプラン無効化を明記する。
非スーパーユーザーで SQL／GQL 両経路の許可・拒否を検証する。
これは設計契約の欠落であり、現在の雛形に悪用可能な不具合があるとの指摘ではない。

### R6 — P1: カタログの寿命と復元方法が未定義

**対象:** 第4.2節、第7.4節、第10節。

通常の拡張だけで PostgreSQL 本体のシステムカタログを任意に追加できるわけではない。
拡張所有のメタデータテーブル、依存関係、ユーザーのグラフ relation の
具体的なライフサイクルが必要。通常の拡張所属テーブルの内容が、
ユーザー設定データとして自動的に `pg_dump` されるわけでもない [4]。

**必要な決定:** メタデータ relation、OID と論理 ID の使い分け、
カタログキャッシュの無効化、グラフと格納 relation の依存関係を定義する。
DROP／ALTER／TRUNCATE、テーブル再書込み、REINDEX、
dump／restore 順序と必要な設定データ登録、拡張更新、
`pg_upgrade`／ディスク形式の互換方針を定める。
物理バックアップ／PITR に加えて論理 dump／restore も検証し、代用しない。
Custom WAL では配備・切戻し方針も必要であり、
その WAL が再生され得る間はモジュールの事前読込みを継続する必要がある [5]。

### R7 — P2: 提案 SQL とクエリ API が実装可能な契約に至っていない

**対象:** 第4.3節、第8.1〜8.3節。

`graphid PRIMARY KEY` はスカラー型を作るだけでは成立せず、
等値・順序と B-tree 演算子クラスが必要 [6]。
`gql.query(...)` は引数型、対象グラフ、返却形、エラー、
SQL プランナーとの境界が未定義。

**必要な決定:** スカラー型の内部／テキスト表現、演算子、キャスト、
演算子クラス、ID のスコープを具体化する。
型付きクエリ引数と SQL の出力列、Snapshot／volatility、
初期の関数経由実行が外側の SQL プランナーから不透明かどうかを定める。
対応機能表を明示し、例示クエリから ISO GQL 適合を推定しない。

### R8 — P2: パスの意味論と資源制御を実行可能な規則にする必要がある

**対象:** 第8.1節、第9.1〜9.2節、第11.1節。

パスモードと最短経路演算子の列挙だけでは、長さゼロ、
エッジ／頂点の再訪、閉路、同距離の最短経路、重複行、
NULL と欠落プロパティの扱いは確定しない。
閉路のあるグラフで無制限に walk を列挙すると停止しない可能性があり、
長さに上限があってもメモリを使い切り得る。

**必要な決定:** 対応 GQL 機能ごとに規則を定め、IR で保持する。
キャンセル確認点、`statement_timeout`、メモリ計上と spill または
明示的な資源不足エラー、ERROR 時の解放を定義する。
上限を守るために結果を黙って切り捨てない。
各演算子の導入時に閉路、ゼロホップ、同距離、資源枯渇の試験を追加する。

### R9 — P2: Phase 1 が最初の統合単位として大きすぎる

**対象:** 第10〜13節。

最初のフェーズで、ビルド・対応環境の確立より先に、2つの Table AM、
新しい可視性機構、隣接ストア、WAL、探索を一括導入している。
第12節では Phase 1 から復旧試験が必要だが、
レプリケーション／PITR は主に Phase 3 に現れる。
測定可能な性能閾値もまだない。

**必要な決定:** PostgreSQL 18、PGXS パッケージ、Apple Container での
回帰試験を Phase 0 として追加する。
Phase 1 内では heap を使う SQL 参照モデルを正しさの比較対象にし、
目標アーキテクチャの置換とはしない。
最初のストレージ更新から isolation test と TAP 復旧試験を導入し、
バックアップ、PITR、物理レプリケーションの対応表明を試験通過で制限する。
性能優位を称する前に、ワークロード、ハードウェア、PostgreSQL 設定、
データ規模、SQL 比較基準、数値閾値を定義する。

## 今回の扱い

リポジトリは[グラフ ID](phase_1a_graphid_ja.md)、
独立した [SQL 参照モデル](phase_1b_reference_ja.md)、
拡張インストールする [native-v1 ストレージ](phase_1_storage_ja.md)を提供する。
同形式の契約では R1〜R6 の限定的な解決として、専用 AM、heap 互換のページ／MVCC ヘッダー、
適応した PostgreSQL 18.7 のトランザクション経路、
正本のエッジタプル、有界の圧縮 Chunk／Delta、単一文のバッチ公開、
SQL SSI、グラフ単位のスキーマ／採番、invoker ACL とノード／エッジ RLS、
非公開の派生トポロジー／予約、通常のユーザーオブジェクト依存関係を定めた。
R7／R8 について型付き SQL API、Snapshot、明示的な walk 資源エラーも定義した。
実ストレージの試験は参照モデルとの一致、権限、並行 Compaction、公開 commit 前後の
クラッシュ replay、論理／物理復元、hot standby、昇格、PITR、行セキュリティを対象とする。

専用本体、slot、TOAST、索引構築、タプル rewrite を統合し、専用形式の受け入れ試験を設けた。
基盤は標準ページ／MVCC ヘッダーと物理 heap WAL を維持する。
PostgreSQL 18.7、固定列構成を要求し、AM の変換は非対応とする。
`wal_level = logical` では論理デコードできるよう専用行を標準 heap タプル形式で格納する。
今後のページ／MVCC 変更、バッファ直接読取りの Custom Scan、独自 WAL には
R1〜R6 を改めて適用する。上の指摘は目標アーキテクチャのレビューとして維持し、
heap 参照モデルだけでインストール対象の形式を検証したとはみなさない。
[Phase 2a](phase_2a_query_ja.md) では読取り専用ノード／1ホップ MATCH について、
R7／R8 の限定的な契約として、名前付きパラメーター、型付き SQL 結果、
invoker Snapshot／RLS、多重集合／自己ループ／null の規則、
明示的上限と spill／取消しの試験を提供する。
[Phase 2b](phase_2b_paths_ja.md) では有界の量化パスによる端点照合を定義し、
明示的な WALK／TRAIL／ACYCLIC、長さ0と重複の規則、独立した prefix／出力上限、
ホップごとの RLS、spill／取消し、複数ホップの Snapshot 受け入れを追加する。
[Phase 2c](phase_2c_path_metadata_ja.md) では、名前付きパスの長さ／順序付き ID、
厳密なスカラー／配列型、訪問済み配列の再利用、完全な配列の RLS／Snapshot 契約を追加する。
[Phase 2d](phase_2d_shortest_ja.md) では有界・非重み付きの端点対ごとの ALL／ANY SHORTEST、
最小長の同長経路／選択後の WHERE、従来どおりの prefix 計数、
列挙と spill 可能な sort による隠れた短絡経路／古い Snapshot の受け入れを定義する。
[Phase 2e](phase_2e_mutations_ja.md) は VOLATILE な固定パターン更新の境界として、
invoker SET／REMOVE／DELETE、型付き RETURN、実更新件数／出力上限、
原子的なエラー後始末、隠れた端点の RLS と並行更新の条件再検査／直列化の試験を追加する。
[Phase 2f](phase_2f_insert_ja.md) は単一ノードと ID 指定のエッジの INSERT を、
ネイティブ採番予約、端点ロック、INSERT／SELECT の RLS、型付き RETURN と共に追加する。
[Phase 2g](phase_2g_property_types_ja.md) は厳密なスカラープロパティ変換とノードの数値条件を
追加するが、型宣言や型専用の保存形式は導入しない。
[Phase 2h](phase_2h_node_labels_ja.md) はネイティブなノードラベル、呼出し元の可視性に従う
照合、ラベルの射影を追加する。`native-v2` はノード形式を変更し、隣接／エッジ形式は維持する。
[Phase 2i](phase_2i_property_constraints_ja.md) は保存プロパティ用の CHECK 宣言を追加し、
書込み時の検証、標準の検証ロック、dump／restore を使う。JSONB 形式と呼出し元の権限は維持する。
[Phase 2j](phase_2j_fixed_paths_ja.md) は固定長の複数ホップ読取りを追加し、
通常の SQL JOIN における全要素の RLS、変数の再利用、Snapshot の一貫性を検査する。
完全な GQL 意味論／適合性、パス／グループ値、無制限／重み付き探索、
一般化したパターン書込みは未解決。
R9 は数億ノードの設計要件を記録し、
数値目標は指定ハードウェア上で Neo4j／Apache AGE と意味のある比較ができる段階で決定する。
その容量や性能優位を実測済みとは主張しない。

独自コードと文書の基本ライセンスは MIT とする。
PostgreSQL 由来の実装コードは PostgreSQL License と元の通知を維持する。
[NOTICE](../NOTICE) を参照。`src/native/pg/` の適応した PostgreSQL 18.7 ソースは、
元の通知とライセンスを保持する。独自の統合部分は MIT を維持する。
PostgreSQL の寛容なライセンス自体が、独自に書いた拡張に
同じライセンスを要求するわけではない [7, 8]。
第三者のパーサー／ライブラリのライセンス互換性は別途確認する。

## 出典

1. [PostgreSQL 18: Table Access Method Interface](https://www.postgresql.org/docs/18/tableam.html)
2. [PostgreSQL 18: Generic WAL Records](https://www.postgresql.org/docs/18/generic-wal.html)
3. [PostgreSQL 18: Index Locking Considerations](https://www.postgresql.org/docs/18/index-locking.html)
4. [PostgreSQL 18: Packaging Related Objects into an Extension](https://www.postgresql.org/docs/18/extend-extensions.html)
5. [PostgreSQL 18: Custom WAL Resource Managers](https://www.postgresql.org/docs/18/custom-rmgr.html)
6. [PostgreSQL 18: Interfacing Extensions to Indexes](https://www.postgresql.org/docs/18/xindex.html)
7. [PostgreSQL: License](https://www.postgresql.org/about/licence/)
8. [OSI: PostgreSQL License template](https://opensource.org/license/postgresql)
