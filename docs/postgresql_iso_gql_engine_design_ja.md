# PostgreSQL ネイティブ ISO GQL エンジン設計書

**版:** 1.0（アーキテクチャドラフト、実装前ゲートは未解決）  
**作成日:** 2026-11-18  
**対象:** PostgreSQL 拡張として実装する、高頻度読み書き対応のグラフネイティブエンジン

## 1. エグゼクティブサマリー

PostgreSQL に、ISO GQL（ISO/IEC 39075:2024）対応のグラフ処理を第一級の機能として追加する。ノード・エッジ専用の Table Access Method（Table AM）、更新可能な隣接関係インデックス、GQL パーサー・意味解析器、グラフ専用のコストベース最適化器、グラフ探索実行オペレータを構築する。

**中核方針:** PostgreSQL の MVCC、WAL、ロック、バックアップ／PITR など既存のトランザクション基盤と統合し、読み取り主体の静的 CSR に依存せず、高頻度更新とマルチホップ探索を両立させる。ISO GQL と外側の PostgreSQL SQL は共通の Graph Relational IR と実行エンジンに接続する。

本書は**目標アーキテクチャの設計仕様**であり、記載の SQL 構文、型、アクセスメソッド、オペレータが既存の PostgreSQL ですでに利用できることを示すものではない。

未解決の実装前ゲートは[設計レビュー](design_review_ja.md)に記録する。
現在のリポジトリは拡張パッケージ、`gql.version()`、
[識別子型 `gql.graphid`](phase_1a_graphid_ja.md)、
[ネイティブストレージ](phase_1_storage_ja.md)を提供する。
グラフ単位のスキーマ、採番、専用レコードの node／edge AM、
B-tree、有界の `chunk-v2` 隣接関係／Delta、バッチ Compaction、
ノード／エッジ RLS、型付き SQL API を含む。
独立した [SQL 参照モデル](phase_1b_reference_ja.md)は引き続きテスト専用。
AM は標準のページ／MVCC ヘッダー、適応した PostgreSQL 18.7 のトランザクション経路、
専用 slot、コア TOAST を使う。
[Phase 2a](phase_2a_query_ja.md) では実験的な読取り専用
MATCH／WHERE／RETURN parser、解析済み IR、SQL を使う実行を追加した。
[Phase 2b](phase_2b_paths_ja.md) では有界の量化パスによる端点照合、
明示的な WALK／TRAIL／ACYCLIC、独立した prefix 状態数上限を追加した。
[Phase 2c](phase_2c_path_metadata_ja.md) では名前付きパス、長さ、順序付き ID 配列、
読取りでのパス値と順序付き要素列の型付き射影を追加した。
[Phase 2d](phase_2d_shortest_ja.md) では、有界・非重み付きの端点対ごとの ALL／ANY SHORTEST を、
専用グラフ探索ではなく列挙と spill 可能な sort で追加した。
[Phase 2e](phase_2e_mutations_ja.md) は VOLATILE な `gql.execute` で固定パターンの
SET／REMOVE／DELETE を追加し、invoker RLS、独立した更新件数／出力上限、原子的なエラーを維持する。
[Phase 2f](phase_2f_insert_ja.md) は同じ API とネイティブ採番予約、端点ロック、
RLS を使い、単一ノードと ID 指定のエッジの INSERT を追加する。
[Phase 2g](phase_2g_property_types_ja.md) は明示的なスカラープロパティ変換と
ノードの数値条件を追加し、プロパティの保存は JSONB のままとする。
[Phase 2h](phase_2h_node_labels_ja.md) は `native-v2` レコードに保存する有界の
ノードラベル、ラベル照合、固定パターンの射影を追加する。
コンパクトなラベル ID とグラフ型宣言は引き続き設計目標とする。
[Phase 2i](phase_2i_property_constraints_ja.md) は PostgreSQL 標準の CHECK で
ラベル別の型・必須項目を検証する。グラフスキーマ DDL、独立したカタログ、
型専用のレコード形式は導入しない。
[Phase 2j](phase_2j_fixed_paths_ja.md) は各ホップの束縛・向きの混在・呼出し元の権限での
SQL JOIN を使う固定長の読取り照合を追加する。作業グラフの非選択読取りでは
`gql.request` の1パスに128個を超えるエッジ項を記述できる。直接 SQL は最大64エッジ項。
[Phase 2k](phase_2k_connected_patterns_ja.md) は固定長パターンの組合せ、要素変数の共有と
パスごとの情報取得を追加する。非選択の公開要求では、直接 SQL の全体128パターン・128エッジ項を超えられる。
[Phase 2l](phase_2l_either_direction_ja.md) では保存形式を変えず、固定長の読取りで
保存済みの有向エッジをどちら向きにも照合できる。
[Phase 2m](phase_2m_boolean_where_ja.md) では SQL の NULL の意味論に従う論理条件を
追加し、最短経路の選択とエッジ INSERT の必須端点条件を維持する。
[Phase 2n](phase_2n_chunk_expand_ja.md) では利用条件を満たす量化パスに、既存の
MVCC 隣接データと正本の再検査を使うオプトインの Expand 経路を追加した。
[Phase 2s](phase_2b_paths_ja.md) では有界の量化パスの各ホップで、
保存済みのエッジをどちら向きにもたどれる。
以下の完全な GQL、グラフ固有の CBO、Custom Scan は引き続き目標とする。

## 2. 目標と設計原則

1. **ネイティブなグラフデータモデル:** ノード・エッジ・パス、ラベル、型付きプロパティを専用型／カタログで管理する。
2. **高性能なマルチホップ:** 隣接関係の直接列挙をプリミティブとし、不要な多段 JOIN を回避する。
3. **高並行・高頻度の読み書き:** エッジ追加／削除と探索を同時に実行し、高次数ノードへの集中更新にも対応する。
4. **PostgreSQL と同じ整合性:** SQL と GQL の書き込みを同じトランザクション、Snapshot、WAL、リカバリーの管理下に置く。
5. **ISO GQL 互換性を最優先:** 言語動作が食い違う場合は、既存動作や性能目標より ISO/IEC 39075:2024 と適用される訂正票を優先する。規格を直接の根拠とする [Lean 参照モデル](../formal/README.md)を使い、設計の性質を証明して実装の動作を照合する。§24.2 の最低適合範囲を優先する。Lean によるモデル化と証明は長期作業とし、Phase 2 の完了条件にはしない。実装定義の選択と独自拡張を明記し、適切な範囲で外側の PostgreSQL SQL と探索演算・統計・最適化器を共有する。
6. **既存 PostgreSQL の運用性:** バックアップ、PITR、レプリケーション、監視、VACUUM と整合する。
7. **拡張性:** PostgreSQL 本体への変更を最小化し、必要な箇所は明示した upstream 連携課題とする。
8. **既定で良好な性能:** クエリの形、統計、実測に基づき、エンジンが適切な実行方式を選ぶ。性能のためのオプトインは原則として不要にする。利点が不明な場合は従来の計画を使い、書き込み・容量に実質的なコストを課す索引は対象の負荷で検証してから既定化を判断する。

### 非目標（初期リリース）

- ISO GQL の全構文・全意味論の一括実装。
- 分散グラフ DB、シャーディング、マルチマスターの実現。
- リレーショナルテーブルからの自動投影のみを正本とする方式。
- 別プロセスのグラフエンジンや外部専用 DB を必須とする方式。

## 3. 全体アーキテクチャ

```mermaid
flowchart TD
    GQL[ISO GQL API / parser] --> IR[Graph Relational IR]
    SQL[Outer SQL integration] --> IR
    IR --> OPT[Graph-aware cost-based optimizer]
    OPT --> EXE[PostgreSQL executor + graph operators]
    EXE --> NODE[Node Table AM]
    EXE --> EDGE[Edge Table AM]
    EXE --> ADJ[Versioned Adjacency Index]
    EXE --> PROP[Property Indexes]
    NODE --> CORE[PostgreSQL MVCC / WAL / locks / buffer manager]
    EDGE --> CORE
    ADJ --> CORE
    PROP --> CORE
```

**主要コンポーネント**

| 層 | 機能 |
| --- | --- |
| 言語 | ISO GQL パーサー、意味解析、型検査 |
| 共通 IR | ノード・エッジパターン、可変長パス、フィルタ、集約、更新などを表現 |
| 最適化 | 探索方向、開始点、JOIN 順序、Expand、コスト／カーディナリティ推定 |
| 実行 | NodeScan、EdgeScan、Expand、ExpandInto、VariableExpand、PathSearch、GraphJoin、GraphToRelation、GraphUpdate |
| ストレージ | Node／Edge Table AM、Adjacency Index、属性インデックス、差分整理 |
| 基盤 | PostgreSQL の Snapshot／トランザクション／WAL／リカバリー／バッファ管理 |

## 4. 論理モデルと型システム

### 4.1 データ型

- **`graphid`**: 内部的な TID や物理ページ位置と分離した論理 ID。Phase 1a では正の符号付き64ビットのスカラー型を使い、インストール対象ストレージでグラフ内一意性、採番、ID の変更禁止を加える。グラフ識別子込みの広域 ID が必要なら 128 bit を検討する。
- **`graphlabel` / `graphlabels`**: エッジラベルとノードのラベル集合。カタログ内の整数 ID とコンパクトなラベル集合で保持する。
- **`graphnode` / `graphedge` / `graphpath`**: クエリ上の値型。実体は安定 ID を参照し、必要に応じてプロパティを遅延取得する。
- **プロパティ**: フィルタや結合で頻繁に使うものは型付き列／型付きプロパティ領域、疎で可変のものは JSONB 等に保存する。

プロパティが存在しない場合、NULL、GQL 固有の型規則、重複エッジ、自己ループ、パスの意味論を Analyzer と Executor で一貫して扱う。

### 4.2 GQL スキーマとカタログ

グラフ・ノード型・エッジ型・端点制約・ラベル・プロパティ型を専用メタデータカタログに定義する。カタログ変更は PostgreSQL トランザクションと依存関係管理の対象にする。

### 4.3 概念 SQL（実装予定 API）

> **注意:** 以下は新規拡張の提案構文であり、既存 PostgreSQL でそのまま動作しない。

```sql
CREATE EXTENSION pg_gql;

CREATE TABLE graph_nodes (
    id          graphid PRIMARY KEY,
    labels      graphlabels NOT NULL,
    properties  jsonb
) USING graph_node_am;

CREATE TABLE graph_edges (
    id          graphid PRIMARY KEY,
    source      graphid NOT NULL,
    target      graphid NOT NULL,
    label       graphlabel NOT NULL,
    properties  jsonb
) USING graph_edge_am;
```

## 5. グラフ専用ストレージ

### 5.1 Node / Edge Table AM

専用 Table AM を利用し、ノードとエッジを異なる物理特性に合わせて格納する。

- ノードレコード: Graph ID、ラベル、属性参照、MVCC に必要な可視性情報。
- エッジレコード: Edge ID、Source ID、Target ID、エッジラベル、属性参照、MVCC に必要な可視性情報。
- Edge ID を唯一の実体 ID とし、出方向／入方向の隣接索引の双方から参照する。
- Graph ID → 現在可視な物理タプル／TID の解決を提供する。Graph ID を PostgreSQL の TID と同一視しない。
- PostgreSQL の Table AM 契約、通常の Index AM との連携、TOAST／大きな属性値、VACUUM／ANALYZE 対応を詳細設計で満たす。

**注意:** Table AM は PostgreSQL の MVCC や VACUUM を自動的に提供するものではない。拡張側で PostgreSQL の各 API と整合する可視性・更新・クリーンアップ処理を実装する必要がある。

採用する実装方針は、コンパクトな専用行ストア、通常の B-tree による
同一性／属性索引、有界の圧縮隣接関係の組合せとする。
専用 Index AM を検討する前に既存の Index AM を再利用する。
必要に応じて大きな属性を探索の hot なレコードから分離するが、
属性も同じ Snapshot で正しく参照できるようにする。
方向別 B-tree は、通常 SQL、端点整合性、RLS、SSI を同等に処理できる
代替経路ができるまで維持する。
物理 codec の境界には挿入／走査だけでなく、タプル slot／deform、TOAST、
索引構築、行更新／ロック、タプル rewrite を含める。
`native-v1` 基盤で、標準 PostgreSQL ページ／MVCC ヘッダーと専用本体による
この境界を実装する。独自ページヘッダー、トランザクションマネージャー、
実測上の性能優位を表明するものではない。

### 5.2 属性保持方式

頻出のフィルタ対象プロパティは型付き格納とし、ラベル・プロパティごとの B-tree、GIN 等の索引を使用できるようにする。グラフ展開では最初に Graph ID と Edge ID を運び、必要な属性だけを Late Materialization する。トポロジーと属性更新を疎結合にし、属性変更だけで隣接配列を書き直さない。

## 6. 高頻度更新に対応する隣接関係ストア

### 6.1 基本構造：Versioned Adjacency Store

検索キーは概念的に `(graph_id, node_id, edge_label_id, direction)` とし、次の2層を持つ。

- **Base Adjacency:** 読み取りに最適化したソート済み Chunk、圧縮隣接配列、必要に応じた CSR。
- **Mutable Delta:** エッジの挿入／削除／更新のバージョン付きレコードを保持する追記可能領域。

読取り時は Base と Delta を統合し、クエリの PostgreSQL Snapshot で可視なエッジだけを返す。Compaction は古いバージョンを安全に除去し、最新の Base を再生成する。

```text
Adjacency key: (graph_id, node_id, label_id, direction)
  Base:  [ (neighbor_id, edge_id), ... ]
  Delta: [ INSERT(edge_id, xmin), DELETE(edge_id, xmax), ... ]
  Read:  snapshot-aware merge(Base, Delta)
```

### 6.2 高次数ノードと並行書き込み

- 数エッジ: 小さな配列。
- 中次数: ソート済み Chunk。
- 高次数: 分割 Chunk とディレクトリ構造。
- 高更新頻度: 分散 Delta と細粒度ロック／競合制御。
- ほぼ静的: 高圧縮 Base。

ノード全体の単一排他ロックは避ける。エッジ更新は粒度を小さくし、同じノードへ同時に書き込めるようにする。Compaction は長時間スナップショットと競合せず、読者が必要とする旧バージョンを保持する。

### 6.3 不変条件

- Node／Edge の存在と隣接索引の見え方が同一 Snapshot 上で整合する。
- Edge 削除は出・入両方向に正しく反映される。
- ノード削除時の端点参照・連鎖削除ポリシーが明確である。
- 自己ループ／多重エッジを正しく識別できる。
- 再構築／Compaction／障害復旧の途中でもデータ喪失や二重適用を生じない。

## 7. トランザクション、MVCC、WAL、リカバリー

### 7.1 PostgreSQL のトランザクションと統合

グラフ更新と SQL 更新は同じ `BEGIN` / `COMMIT` / `ROLLBACK` を共有し、セーブポイント、Subtransaction、Snapshot 可視性を守る。未コミット・ロールバック済み・削除済みエッジは適切に非表示とする。

### 7.2 分離レベルと SSI

- READ COMMITTED／REPEATABLE READ: PostgreSQL Snapshot と整合する読取り結果。
- SERIALIZABLE: 隣接範囲に対する Predicate Lock／SSI と統合し、探索結果を変えるファントム挿入を検出可能にする。
- ノード削除と並行エッジ挿入、エッジ端点の存在保証、DDL との競合を制御する。

**原則:** Graph 独自のコミット順序や分離レベルは導入しない。

### 7.3 認可とテナント分離

同一グラフを共有するテナント向けに、ノード・エッジ単位の RLS を必須とする。
すべてのグラフ読取りと要素更新は invoker の ACL と PostgreSQL の
USING／WITH CHECK ポリシーに従い、探索は不可視の中間ノードを経由してはならない。
所有者と BYPASSRLS ロールには PostgreSQL の規定の例外を維持する。
RLS はポリシー／端点検査を増やし、最適化を制限し得るため、性能とのトレードオフを
明示して測定する。高速化のために黙って迂回しない。
`native-v1` は RLS 適用中に索引付きの正本 SQL を使い、
複数テナントが混在する圧縮トポロジーは非公開にする。
将来のネイティブ演算子がこの経路を置き換えるには、同等のポリシー適用が必要。

### 7.4 WAL と運用

- 初期段階: PostgreSQL の Generic WAL など既存 API に適合する設計でプロトタイプを作る。
- 成熟段階: 必要に応じて Custom WAL Resource Manager を検討する。
- ページ更新、隣接索引、Compaction の公開をクラッシュセーフかつ冪等にする。
- `pg_basebackup`、PITR、物理レプリケーション、リカバリー後の索引整合性を検証する。
- 論理レプリケーションは別途デコード／適用セマンティクスを設計し、物理レプリケーション対応と区別する。

**重要:** Generic WAL、Custom WAL、Table AM は万能な自動統合機構ではない。実際のチェックポイント、バッファキャッシュ、VACUUM／リカバリー要件を満たすことが採用条件となる。

## 8. ISO GQL 言語レイヤーと SQL 統合

### 8.1 共通 IR

ISO GQL パーサーは Graph Relational IR を生成する。主なノードは次のとおり。

```text
GraphMatch
  NodePattern(label=Person, id=$1)
  EdgePattern(label=FOLLOWS, direction=OUT)
  Quantifier(min=1, max=3)
  NodePattern(label=Person, city='Tokyo')
  Project(node_id)
```

共通 IR は、パスモード、量化、NULL／空値、フィルタ、ラベル検査、最短経路条件、更新を言語固有の意味論を失わずに表現できるようにする。

### 8.2 構文・統合境界

- **初期版:** 独立 GQL パーサーを実装し、SQL 関数／拡張 API（例: `gql.query(...)`）から実行する。
- **中期:** Custom Scan と PostgreSQL プランナーの Hook を用いて、可能な範囲で SQL とグラフ処理を結合する。
- **長期:** 並列 Custom Scan、RLS 対応ネイティブ演算子、外側の SQL プランナーとの統合最適化を複数の PostgreSQL メジャーバージョンにわたって拡張する。

初期の関数境界は、明示的に制限した [Phase 2a サブセット](phase_2a_query_ja.md)で実装した。
invoker RLS、名前付き JSONB パラメーター、型付き SQL 結果列、
materialize と資源上限のある実行を提供する。
解析済み IR を通常の索引付き SQL JOIN に下ろし、Custom Scan や
グラフ固有最適化器はまだ使わない。ISO GQL 適合性の表明ではない。

PostgreSQL の通常の拡張 API だけで任意の GQL 構文を SQL パーサーへ直接追加できるとは想定しない。

### 8.3 概念 GQL クエリ

```sql
MATCH (p:Person WHERE p.id = $1)
      -[:FOLLOWS]->{1,3}(q:Person)
WHERE q.city = 'Tokyo'
RETURN DISTINCT q.id
```

上記は目標機能の例であり、具体的な ISO GQL 適合性と実装済み構文はテストにより確定する。

## 9. グラフ専用の最適化器と実行オペレータ

### 9.1 最適化対象

- アンカーノード選択と探索方向（forward／reverse）。
- `Expand` とリレーショナル `JOIN` の比較、パターンの結合順序。
- 可変長パスの展開方法、最短経路、パス制約。
- 属性フィルタの pushdown と Late Materialization。
- スーパーノードを考慮した Adaptive Execution。

### 9.2 オペレータ

| オペレータ | 目的 |
| --- | --- |
| `NodeScan` / `EdgeScan` | ラベル・属性による探索 |
| `Expand` | 1ホップ展開 |
| `ExpandInto` | 既知の端点間の接続確認 |
| `VariableExpand` | 複数ホップ／量化パターン |
| `PathSearch` | 最短経路などのパスアルゴリズム |
| `GraphJoin` | パターン間の結合 |
| `GraphToRelation` | SQL 行集合への変換 |
| `GraphUpdate` | ノード／エッジのトランザクショナル更新 |

### 9.3 グラフ統計

ラベル別件数、エッジ種別別件数、入次数・出次数分布、ラベル組み合わせ別次数、属性と次数の相関、2〜3ホップのサンプル統計を取得する。平均次数だけでは高次数ノードで推定を誤るため、分布の裾と条件付きファンアウトを明示的に扱う。

Chimera（Traversal-Join の統合）、LiveGraph と GTX（高頻度更新向けグラフストレージ）を参考研究とする。ただし、本設計への採用は PostgreSQL の MVCC／WAL との整合性検証を前提とする。

## 10. 実装戦略と段階的ロードマップ

| フェーズ | 主な成果物 | 完了条件 |
| --- | --- | --- |
| **0. Development Foundation** | PostgreSQL 18 基準、PGXS パッケージ、Apple Container のビルド／テスト環境 | 拡張インストールと C ライブラリ読込みの回帰試験通過。グラフの正しさの証明ではない |
| **1. Transactional Storage** | Graph ID／独自 node・edge Table AM 形式／Versioned Chunk・Delta と Compaction／WAL／基本 SQL API／ノード・エッジ RLS | 1〜3 ホップ探索、並行 INSERT／DELETE、RLS、Compaction、復旧の受け入れ試験を通過。native-v1 が限定範囲の物理 AM 基盤を提供 |
| **2. GQL Engine** | パーサー、Analyzer、IR、グラフ演算子、基本 CBO | 固定長・可変長パス、型付き属性、主要更新操作、GQL 機能単位の適合テスト（最低適合 §24.2 および Annex D 全任意機能） |
| **3. Advanced Integration** | 外側 SQL–GQL 統合最適化、並列探索、大規模運用機能、性能検証 | SQL とグラフの混合クエリ最適化／並列探索／レプリケーション・PITR／同等グラフデータにおける Neo4j・Apache AGE 同等以上の探索性能を検証 |
| **4. Formal Verification, Hardening & Multi-Version Release** | Lean 4 による等価性証明の拡充（パターン照合・パスモード・型規則・最適化変換）、RLS 下でのネイティブ演算子・並列 CustomScan の拡張、PostgreSQL 19 対応、CI/CD・セキュリティ・リリースフローの確立、および公式ドキュメント体系の整備 | `sorry` ゼロの Lean 4 証明とエンジン等価性照合、RLS 対応ネイティブ BFS・並列 CustomScan の検証、PostgreSQL 18・19 での全回帰・分離・TAP 試験通過、および自動化された CI・セキュリティ・リリースゲーティング |

Phase 2 には、固定長と量化の混在、複数量化、GQL グラフ型 DDL、
一般化したパターン書込みを含める。詳細は[完了範囲と標準対応表](phase_2_features_ja.md#phase-2-の完了範囲)、
基本 CBO は[調査と実装案](phase_2_cbo_ja.md)を参照。

プログラミング言語は PostgreSQL 内部 API と整合する **C を中心**とし、外側のツール／テスト／パーサー生成などには適切な言語を選択する。

Phase 1 の最初の実装単位は、独立して検証できる
[識別子基盤](phase_1a_graphid_ja.md)とする。
グラフ更新の実装や独自ストレージのゲート解消を意味しない。

Phase 1b では[テスト専用の heap 参照モデル](phase_1b_reference_ja.md)を追加し、
同グラフのノード端点、RESTRICT 削除、有界 walk、分離制御の実行順序、
クラッシュ再起動、論理復元を扱う。
この単一テーブルのレイアウトは、提案する専用 Table AM の置換ではない。

拡張インストールする [native-v1 基盤](phase_1_storage_ja.md)で、
専用ノード／エッジ AM、heap 互換のページ／MVCC、
適応した PostgreSQL 18.7 のトランザクション経路、コア TOAST と物理 WAL、双方向 B-tree、
有界の圧縮隣接関係、Delta、バッチ Compaction を使う。
その形式自身の受け入れ試験で、RLS、SSI、古い Snapshot、並行公開、
論理／物理復元、standby、PITR を扱う。
物理的な専用フレーム／TOAST と rewrite／索引の受け入れ試験も含む。
基盤は PostgreSQL 18.7 と固定列構成を要求し、AM の変換を拒否する。
`wal_level = logical` では論理デコードできるよう専用行を heap タプル形式で格納する。
GQL 適合性や数億ノードの容量の実証を表明するものではない。

Phase 1 の最初のストレージ更新から、分離制御・復旧試験を導入する。
バックアップ、PITR、物理レプリケーションの対応表明には事前の検証を必須とし、
Phase 3 に運用統合があることを理由に先送りしない。

## 11. 検証計画と受け入れ基準

### 11.1 正しさ

- ISO GQL の対応範囲を機能単位で公開する。[Phase 2 の機能対応表](phase_2_features_ja.md#iso-gql-機能対応表)で、
  条項・ID、現時点の実装範囲と試験を管理する。ISO 適合性は表明しない。
- 固定／可変長パス、エッジ方向、パスモード、自己ループ、多重エッジ、NULL／属性欠落をテストする。
- 並行更新・読み取り、SAVEPOINT／ROLLBACK、長時間 Snapshot、SERIALIZABLE、DDL 競合をテストする。
- 異常終了と WAL リプレイ、PITR、バックアップ復元、物理レプリカ整合性を検証する。
- Compaction 後も、可視な結果と Graph ID が変わらないことを検証する。

### 11.2 性能

LDBC SNB Interactive を中心に、読み取り専用、更新専用、混合ワークロードを測定する。

- 1〜3／可変長ホップ探索のスループット、p50・p95・p99 レイテンシ。
- エッジ追加・削除・属性更新のスループットと競合率。
- 高次数ノードへの集中更新と、疎／密グラフでの性能。
- WAL 生成量、バッファヒット率、メモリ使用量、Compaction／VACUUM 負荷。
- バックアップ時間、復旧時間、レプリカ再生遅延。

容量はハードウェア／ストレージ資源に応じて数億ノードを扱う設計とする。
ノード数だけでなく、エッジ数、次数の偏り、属性サイズ、working set、
読取り／更新比率も記録する。比較可能な実装になった段階で、
ハードウェア、同等のクエリ意味論、耐久性、資源設定を明示して
Neo4j／Apache AGE と比較し、レイテンシ／スループットの数値目標を決定する。
RLS 有効／無効は別々に報告する。小規模な開発試験は容量の根拠にしない。

## 12. 主なリスクと対応

| リスク | 対応 |
| --- | --- |
| Table AM の MVCC／TID／VACUUM 契約が複雑 | ストレージの整合性と回復可能性を先に実装し、PostgreSQL の既存テストを活用 |
| 高次数ノードで書き込みが集中 | Chunk 分割、細粒度競合制御、Adaptive Compaction |
| Delta 肥大化による探索性能低下 | スナップショット安全な Compaction と運用指標 |
| GQL 標準と PostgreSQL 型／NULL 意味論の差 | 型付き IR、コンフォーマンス試験、意味論の明示 |
| SQL とグラフの最適化器分断 | 共通 IR、Custom Scan、段階的な本体統合 |
| WAL／バックアップ／レプリケーション破綻 | 初期段階からクラッシュ試験・PITR 試験を CI へ組み込み |
| マネージド PostgreSQL で拡張が許可されない | 対象環境の `shared_preload_libraries`／カスタム AM 制約を事前確認 |

## 13. 提案する主要設計判断

| 項目 | 提案方針 |
| --- | --- |
| 製品形態 | PostgreSQL 内で動くグラフネイティブ拡張 |
| 主クエリ言語 | ISO GQL（ISO/IEC 39075:2024 + Cor. 1:2026） |
| ノード／エッジ格納 | 専用 Table AM |
| ID | 物理 TID と独立した Graph ID |
| 隣接関係 | Versioned CSR／Sorted Chunks + Mutable Delta |
| 更新整合性 | PostgreSQL MVCC／SSI／WAL を基準とする |
| クエリ実行 | Graph Operators + PostgreSQL Custom Scan |
| 最適化 | Graph Statistics + Traversal-Join 統合コストモデル |
| 実装言語 | C を中心とする |
| 開発順序 | トランザクショナルストレージ → GQL → SQL／高度統合 |

**最終目標:** PostgreSQL の外にグラフ DB を追加するのではなく、**PostgreSQL 自身がリレーショナル処理とネイティブなグラフ処理の両方を担う**。

## 14. 参考資料

- ISO/IEC 39075:2024, *Information technology — Database languages — GQL*.
- PostgreSQL Documentation, *Table Access Method Interface* and *Index Access Method Interface*.
- PostgreSQL Documentation, *Custom Scan Providers* and *Generic WAL Records*.
- LiveGraph, *A Transactional Graph Storage System with Purely Sequential Adjacency List Scans*.
- GTX, transactional graph storage research (2024).
- Chimera, *A System Design of Dual Storage and Traversal-Join Unified Query Processing* (PVLDB 2024).

## 15. 設計レビューによる実装前ゲート

指摘と必要な検証の詳細は、[日英の設計レビュー](design_review_ja.md)に記録する。
以下は未解決の設計判断であり、実装済み機能や PostgreSQL 互換性の追加表明ではない。

| ゲート | 該当実装に先立って必要な決定 |
| --- | --- |
| R1: 可視性 | 正本エッジ版と隣接側 MVCC の選択、コマンド／Subtransaction 可視性、Freeze、安定 ID の解決 |
| R2: Compaction／WAL | 書き手切替、読者の pin、永続的な公開、回収可能時点、複数ページ更新、クラッシュ試験 |
| R3: SSI | 空範囲を含む全探索読取り・書込みの Predicate Lock と競合検査 |
| R4: ID／整合性 | グラフ所属、ID 採番／スコープ、端点ロック、削除方針、ロック順序 |
| R5: 認可 | 所有者、ACL／RLS、呼出元権限での実行、安全な名前解決／パラメータ束縛 |
| R6: DDL／運用 | 拡張メタデータ／依存関係、論理 dump／restore、DDL、形式更新、WAL 配備方針 |
| R7: 型／API 契約 | 演算子／演算子クラス、クエリ引数、型付き SQL 返却形、プランナー境界 |
| R8: 意味論／資源 | パス／NULL／欠落規則、キャンセル、メモリ／spill 方針、明示的な資源不足エラー |
| R9: 受け入れ | 段階的なストレージ実装単位、参照モデル、復旧試験、実測性能閾値 |

実装は PostgreSQL 18 と [Apple Container の開発手順](development_ja.md)を基準とする。
他の PostgreSQL メジャー、マネージドサービス互換性、ISO GQL の機能対応は
個別に検証する。独自コードと文書の基本ライセンスは MIT とする。
PostgreSQL 由来の実装コードは PostgreSQL License と元の通知を維持する。
[NOTICE](../NOTICE) を参照し、第三者依存物のライセンスは別途確認する。

