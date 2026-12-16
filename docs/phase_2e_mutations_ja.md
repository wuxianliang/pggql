# Phase 2e: トランザクション対応の MATCH SET/REMOVE/DELETE

**状態:** 実験的な更新サブセットであり、Phase 2 の完成や ISO GQL 適合性の表明ではない。
専用ストレージと読取り専用の `gql.query` 契約は変更せず、
書込みには別の VOLATILE 入口を使う。
[Phase 2f](phase_2f_insert_ja.md) では同じ API に対象を限定した INSERT を追加する。

## API と対応する文

```sql
gql.execute(
    p_graph text,
    p_query text,
    p_parameters jsonb DEFAULT '{}',
    p_max_rows integer DEFAULT 100000,
    p_max_mutations integer DEFAULT 100000
) RETURNS SETOF record
```

SECURITY INVOKER、PARALLEL UNSAFE とし、固定 search_path は `gql.query` と同じとする。
正確な SQL 結果列の定義を必須とする。
両上限は1〜1000000、null 引数は `22004`、不正な上限は `22023` とする。
グラフ名／クエリ／パラメーターの上限は127文字／2 MiB／1 MiB、
RETURN は64式、WHERE は32比較を維持する。
既存の式、パラメーター、厳密な結果型の規則も適用する。

MATCH と省略可能な WHERE の後に、1つの更新節を置く。その後の RETURN または RETURN DISTINCT は省略できる。

```text
MATCH (n) WHERE GRAPH_ID(n) = $id
SET n.name = $name, n.active = TRUE RETURN GRAPH_ID(n), n.name

MATCH (n) WHERE n.active = FALSE REMOVE n.note RETURN GRAPH_ID(n)

MATCH p = (a)-[e:LINK]->(b) WHERE GRAPH_ID(a) = $id
SET e.rank = 3 RETURN GRAPH_ID(e), e.rank, NODE_IDS(p)

MATCH (b)<-[e:LINK]-(a) WHERE GRAPH_ID(e) = $id DELETE e RETURN GRAPH_ID(e)

MATCH (n) WHERE GRAPH_ID(n) = $id DELETE n RETURN GRAPH_ID(n), n.name

MATCH (a)-[:KNOWS]-(b), (b)-[:KNOWS]->(c) WHERE GRAPH_ID(c) = $id
SET a.connected = TRUE RETURN GRAPH_ID(a), a.connected

MATCH (a)-[e:KNOWS]->(b) WHERE GRAPH_ID(a) = $id
SET e.source_name = CAST(a.name AS STRING), e.previous_rank = e.rank RETURN GRAPH_ID(e), e.source_name
```

最大4個・全体で8エッジ項までの固定長パターンから、名前付きノードまたは
エッジを対象にできる。有向・保存方向を問わないエッジ項のいずれも使え、
ラベル条件と[インライン条件](phase_2m_boolean_where_ja.md)にも対応する。
各要素の変更は最大1回。通常の単一対象の書込みでは、変更した要素ごとに結果の入力を1行生成する。
一括書込みでは、選択された束縛ごとに1行生成する。`FINISH` を明記するか結果句を省略すると、GQL の結果行は生成しない。
SQL API の `gql.execute` は `RETURN COUNT(*)` と同じ `bigint` の結果を1行返す。結果の入力が
なければ0を返す。SQL の結果型は `AS t(count bigint)` と宣言する。

`SET n:Active&Reviewed` はノードに存在しないラベルを追加し、`REMOVE n IS Active` は存在する
ラベルを取り除く。どちらも `:` または `IS` を受け付ける。
pggql のエッジに対する `SET e:REVIEWED` または `SET e IS REVIEWED` は、ID と端点を
変えずに唯一のラベルを置き換える。エッジに複数のラベルを設定したり、`REMOVE` で唯一の
ラベルを取り除いたりすることはできない。同じ要素のラベルとプロパティを1つの節で変更できる。
変更後の行にも SQL の権限・RLS・グラフ型の制約（端点の外部キーを含む）が適用される。
`SET n = {name: n.previous_name, active: TRUE}` は対象の全プロパティを置き換える。
列挙していない項目と NULL になる項目は保存しない。`SET n = {}` は全プロパティを消去する。
右辺はすべて変更前の値を使う。同じ要素のラベル変更や別の変数への変更は併記できるが、
同じ変数への個別のプロパティ代入は併記できない。
`SET n = $properties`（エッジの場合は `SET e = $properties`）でも全プロパティを置き換えられる。
例えば `p_parameters` に `'{"properties":{"name":"Ada","active":true}}'` を渡す。
このオブジェクトは SET の1項目として数え、パラメーター全体のサイズ上限を適用する。
直下の値が JSON null のキーは保存しないが、入れ子の JSON null は保持する。
空オブジェクトは全プロパティを消去する。一致する行がなくても、参照するキーが欠落していれば `42000`、
値が JSON null またはオブジェクト以外なら `22023` となる。
`p_parameters` 自体が SQL NULL の場合は `22004` となる。
プロパティリストと同様に、固定・量化 MATCH で使え、書込み権限、RLS、グラフ型制約が適用される。
`DELETE` と `NODETACH DELETE` は、接続エッジが残るノードの削除を拒否する。
`DETACH DELETE n` は対象ノードと出入りするエッジを1つの文で削除する。
自己ループや、削除する2つのノードを結ぶエッジは1回だけ削除する。
`RETURN` は削除した要素の削除前の値を使う。エッジを対象とする `DETACH DELETE e` は通常のエッジ削除と同じ。

ノードに対する `DETACH DELETE` には両方のテーブルの `DELETE` 権限と、照合や接続エッジの
探索に必要な `SELECT` 権限が必要で、どちらの削除にも RLS が適用される。対象ノードをロックしてから
PostgreSQL の書込み用スナップショットで接続エッジを削除し、ノードの外部キー検査の前に完了する。
`READ COMMITTED` では、ロック待ちの間にコミットされた接続エッジも削除できる。RLS や
トランザクションのスナップショットによりエッジを削除できなければ、PostgreSQL が削除全体を拒否する。

単独ノードの照合と、単一の有向1ホップでエッジを対象とする場合は、従来どおり
名前付きパス情報や対象外の束縛も返却できる。それ以外は、照合結果が複数あり
返すパスや対象外の値が一意に決まらないため、`RETURN` は対象要素の式だけに限る（`0A000`）。
この結果の制限は通常の単一対象の書込みに適用する。`SET`／`REMOVE`／`DELETE`／
`NODETACH DELETE`／`DETACH DELETE` は、固定長・量化入力のどちらでも複数の単一要素変数を取れる。
例えば `SET a.x = b.x, b.x = a.x` は書込み前に両方の値を読み取る。
`DETACH DELETE a, e` では、明示したエッジと接続エッジを同じ `max_mutations` に計上する。
一括書込みは同じ実体行への異なるキーの代入や同値の代入をまとめ、矛盾する代入は `21000` で拒否する。
各対象を1回だけ変更し、選択された束縛ごとに結果の入力を返す。
対象が並行更新された場合やポリシー・トリガーで変更が抑止された場合は `40001` で文全体を取り消す。
読取り API の volatility／Snapshot を変えるのではなく、
`gql.query` は更新節、`gql.execute` は読取りだけの文を拒否する（`0A000`）。

[Phase 2a の環境](phase_2a_query_ja.md)を作成した後、以下を実行できる。

```sql
SELECT *
FROM gql.execute(
    'query_example',
    'MATCH (n) WHERE GRAPH_ID(n) = $id
     SET n.name = $name RETURN GRAPH_ID(n), n.name',
    '{"id":1,"name":"Ada Lovelace"}', 1, 1
) AS q(node_id gql.graphid, name jsonb);
```

### 更新入力の経路選択

固定長照合と対応済みの量化照合では、`ANY [k]` と、`SHORTEST k`／
`SHORTEST k GROUPS` を含む最短選択を指定できる。順序付き端点対ごとに
[読取りと同じ規則](phase_2d_shortest_ja.md)を適用する。パターン条件と呼出し元の RLS は
選択前、WHERE 節は選択後に適用し、WHERE で除かれた経路は代用しない。
対象 ID は選択と条件判定の後に重複排除し、経路選択のグループ化には使わない。
固定長の場合は更新文の SQL Snapshot で選択し、探索状態は消費しない。
[複数の固定長パターンを含む入力](phase_2k_connected_patterns_ja.md)では結合前に選択する。
選択対象パスの変数には[読取りと同じ制約](phase_2m_boolean_where_ja.md#非局所インライン条件g041)を適用する。
選択やページングを伴う固定長の単一対象書込みでは、ネイティブ DML が元の照合と
ロック後の対象行で条件を再確認する。満たさなくても別の経路は選び直さない。

対象の可変値を他の束縛やパスと組み合わせる条件、または省略可能な項に置く条件には、一括書込みを使う。
省略した項を含めて元の照合を保持し、対象の行バージョンを検査する。別の候補を選び直すことはない。

### 量化 MATCH

固定長と量化の混在や部分パターンの反復を含む照合でも、
単一ノード変数または固定エッジ変数を対象にできる。グループ変数は対象にできない。
一括書込みは再訪制限で探索が有限になる無界パターンと、有限セレクターを持つ適格な無界
`WALK` を扱える。複数区間と同じ列挙方式を使い、読取り用 BFS は使わない。

```sql
SELECT *
FROM gql.execute(
    'query_example',
    'MATCH ALL SHORTEST WALK (a)-[:KNOWS]->{1,2}(b)
     WHERE GRAPH_ID(a) = $"from" AND (b.seen IS NULL OR b.seen = FALSE)
     SET b.seen = TRUE RETURN GRAPH_ID(b), b.seen',
    '{"from":1}', 16, 16, p_max_bindings => 1, p_max_states => 1000
) AS t(node_id gql.graphid, seen jsonb);
```

5引数形式では探索状態数の上限は既定で100,000。量化 MATCH の7引数形式では `p_max_states` に
1〜1,000,000を指定できる。SET／REMOVE／DELETE の場合、INSERT と共通の引数 `p_max_bindings` は
1を指定するが、更新対象の数は制限しない。1以外は `22023` で拒否する。
6引数形式は引き続き INSERT 専用で、固定長 MATCH では状態数上限を明示できない（`0A000`）。

DML の前に正本から RLS 可視のパスを1回列挙し、読取り用の BFS、Chunk Expand、隣接候補の共有は使わない。
経路選択では候補を整列し、PostgreSQL の `work_mem` に応じてディスクも使う。
探索状態数の上限は、可視の開始点と展開できたホップに加え、複数区間では区間境界の前進と
反復の遷移も数える。照合結果を生まない状態や、同じ対象に至る別経路の状態も数える。
`max_mutations` や `max_rows` とは独立して、上限を超えると書込み前に `54000` で失敗する。

## プロパティと返却イメージ

SET／REMOVE は対象全体で最大32項目を指定できる。
同じキーの重複は拒否し（`42701`）、構造上の識別子、端点、要素全体の代入には対応しない。
例えば `n.id` や `e.label` は通常の JSONB プロパティキーであり、
`GRAPH_ID(n)` や `LABEL(e)` を意味しない。
SET の右辺にはスカラーリテラル、名前付き JSONB パラメーター、`変数.プロパティ`、
要素識別子、`LABEL`、`LABELS`、ラベル条件、名前付き MATCH パスのメタデータ
（`PATH_LENGTH`、`NODE_IDS`、`EDGE_IDS`）を指定できる。括弧、単項 `+` と `-`、
十進数の四則演算、文字列連結 `||`、等値・数値の大小比較、`IS [NOT] NULL`、
論理演算 `NOT`／`AND`／`OR`、厳密な [`CAST(式 AS 型)`](phase_2g_property_types_ja.md)、
対応済みの[スカラー `CASE`](phase_2a_query_ja.md#照合行に対するスカラー式)、
`COALESCE`、`NULLIF` で組み合わせられる。
例: `SET e.total = (e.unit_price + $fee) * e.quantity`。
等値は強制変換なしに JSONB 値を比較し、大小比較は文字列を数値へ暗黙変換しない。
論理演算には三値論理を用いる。`CASE` は選ばれた結果だけを評価し、真となる条件がなく
`ELSE` もなければ NULL を返す。`COALESCE` は最初の非 NULL 値までを評価し、`NULLIF` は
同じ等値比較を使う。NULL の結果は通常の NULL 代入として扱う。プロパティ式は文全体で256項まで、
括弧・型変換・単項演算・集約呼出し・`CASE` の入れ子は32段まで。
`ELEMENT_ID` は JSON 文字列、`GRAPH_ID` は JSON 数値として保存し、いずれも
要素の同一性は変更しない。対応するすべてのパターンで、これらの参照から
更新対象自身の値を取得できる。通常の書込みで対象外の端点を参照できるのは、
単一の有向1ホップで、そのエッジを更新する場合に限る。それ以外で他の単一要素束縛を
参照する `SET` は、対象変数が1つでも一括実行する。選択した束縛間で値が一致すれば実体行を
1回更新し、同じプロパティへの代入値が異なれば `21000` で文全体を取り消す。
量化パスのメタデータは選択された各 MATCH の照合から取得する。
長さは JSON 数値、ID 列は JSON 数値の順序付き配列になる。
MATCH の単一グループや、同じ反復本体で1回につき1要素を束縛するグループ同士の
式は、JSON 配列として保存する。例えば `SET a.costs = e.weight * n.factor` は、
反復ごとに計算した費用を保存する。順序、重複、欠落値（JSON null）、空グループを
含む可変長の入れ子構造を保つ。`MATCH` の単一要素へのスカラー参照は、全メンバーで
同じ更新前の値を使う。独立したグループ同士は対応付けない。パス全体やグラフ要素そのものは直接代入できない。
`COUNT`、`SUM`、`AVG`、`MIN`、`MAX` は `RETURN` と同じ型・`DISTINCT`・最内リスト単位の
規則で MATCH グループを集約する。例えば `SET a.total = SUM(e.weight * a.factor)` は、
平坦なグループなら合計1つを、可変長の入れ子なら最内リストごとの合計を保存する。
集約結果を単一要素の値と組み合わせたり、`CASE` で使ったりできる。
プロパティ式では縦方向の集約や集約の入れ子には対応しない。
パラメーターや変換しないコピーではオブジェクト／配列も使える。
変換はコピー元の型を検証し、結果を JSONB スカラーとして保存する。コピー先の型宣言ではない。
評価に失敗すると文全体を取り消す。[Phase 2i](phase_2i_property_constraints_ja.md) では
保存プロパティに型制約を宣言できる。

SET は指定キーだけを置き換え、他のキーを保持する。各代入は同じ SET 内で先に
記述された代入の結果ではなく、更新前の値を読む。例えば `SET n.x = n.y, n.y = n.x` は
値を入れ替える。コピー元のキーが存在しないか、値全体が NULL／JSON null なら、
REMOVE と同様にコピー先のキーを削除する。入れ子の JSON null は保持する。
存在しないキーの削除も許可する。
プロパティオブジェクト全体を置き換える場合は `SET n = {...}` または `SET n = $properties` を使う。
データ／キー／ラベルは SQL 文字列に埋め込まず、パラメーターとして束縛する。

WHERE は照合した旧行を検査する。UPDATE の RETURN は BEFORE trigger の書換えを含む新イメージ、
DELETE の RETURN は削除した旧イメージを使う。
PostgreSQL RETURNING の動作であり、AFTER trigger の二次変更後に再読取りするものではない。
返却できる場合、対象外の端点の値はその文の照合から取得し、パス情報は既存の型と探索順を維持する。
`RETURN n` や `RETURN e` は、返却可能な単一要素を
[`gql.node_value` または `gql.edge_value`](phase_2a_query_ja.md#単一のグラフ要素値)
として返す。有界量化照合で選んだ更新対象も含む。エッジ値の端点は保存時の方向で返す。

固定長の単独ノード、またはエッジを対象とする有向1ホップの照合では、
`p`、`ELEMENTS(p)`、`NODES(p)`、`EDGES(p)` で
[型付きパスや要素列](phase_2c_path_metadata_ja.md)を返せる。名前付き部分パスも対象となる。
パスは書込み直前の対象行と、その文の照合で得た端点の値を使う。
READ COMMITTED で並行更新後の行が PostgreSQL の再検査を通過した場合、対象の旧イメージはその行になる。
経路選択やページングはやり直さない。例えば `MATCH p = (a)-[e]->(b) SET e.seen = TRUE RETURN e, p`
では、`e` は更新後、`p` 内のエッジは更新直前の値になる。
一括書込みでもパスを返せる。量化した一括書込みでは、グループ ID、`GROUP_ELEMENTS`、`GROUP_PATHS`、
要素ごとの射影と、入れ子を含むグループの横方向集約も返せる。パスやグループは元の照合の値、
更新した単一要素は更新後の値を使う。

`ELEMENT_ID` は MATCH の述語、入力の並べ替えキー、およびスカラーの `RETURN` 式にも使える。
結果のグループ化キーや縦方向の集約入力に指定する場合も含め、通常の束縛範囲の制限が適用される。

### 更新結果のグループ化

`RETURN` では[明示的なグループ化と縦方向の集約](phase_2a_query_ja.md#グループ化と集約)
を使える。例: `MATCH (n) SET n.seen = TRUE RETURN COUNT(*) GROUP BY ()`。
グループ化と `DISTINCT` は入力の照合行ではなく、返却行に適用する。
返却可能なパス式は、順序付きのパスの同一性でグループ化や縦方向の `COUNT([DISTINCT] …)` にも使える。
`COUNT(*)` はトリガーが抑止した行を除く実更新行を数え、入力が空でも全体グループは1行を返す。
グループ化キーと集約の引数には、スカラーの `RETURN` と同じ束縛の制限が適用される。
横方向の集約は段階的な書込みでも元の照合に対して実行する。行順は未規定とする。

## ページング

`ORDER BY`、`OFFSET`／`SKIP`、`LIMIT` を独立した2か所に指定できる。
[件数の構文は読取りと共通](phase_2a_query_ja.md#結果のページング)。

- `SET`／`REMOVE`／`DELETE` の前: 経路選択と句の `WHERE` の後、対象 ID の重複排除の前に
  照合行を絞る。並べ替えキーには、更新対象外の束縛も含め、対応する `MATCH` の式を使える。
  量化照合では `LIMIT 0` でもすべての探索状態を数える。
- `RETURN` の後: グループ化と `DISTINCT` の後に返却結果を絞る。並べ替えキーは射影した式か
  GQL の `AS` 別名に限る。`max_rows` はページング後の行に適用するが、書込み、トリガー、
  `RETURN` の厳密な型変換、`max_mutations` の計数は省略しない。入力の並べ替え順は返却結果に
  引き継がないため、結果ページの並びは末尾の `ORDER BY` で指定する。

## 分離・権限・原子性

書込みには RETURNING を持つ通常の UPDATE または DELETE 1文を使う。
経路選択も入力ページングもない固定長 MATCH で対象に複数の照合があり得る場合は、対象行を参照する相関
`EXISTS` で照合の有無を判定する。経路選択または入力ページングを伴う固定長 MATCH は実体化 CTE で対象 ID を確定し、
量化 MATCH は DML の前に対象 ID を収集する。いずれも対象行の可変条件を再検査するが、
照合の Snapshot で適格だった経路は見直さない。再検査で条件を満たさない対象は変更せず、
別の経路を選び直すこともない。
中間や匿名の要素を含むパターン上のすべてのノード・エッジが RLS で可視でなければならない。
非公開の隣接関係や特権による候補生成は使わない。
既存のグラフ検査により、ノードだけの操作でも、スキーマの USAGE と、
メタデータ／ノード／エッジの SELECT を要求する。
DML にはさらに対象表の変更列（`properties`、ノードの `labels`、エッジの `label`）の
通常の UPDATE、または DELETE 権限が必要で、
USING、WITH CHECK、FORCE RLS、BYPASSRLS、`row_security` を通常どおり適用する。

書込みは読取り API が保持する外側の文の Snapshot ではなく、
通常の VOLATILE SPI コマンド Snapshot を使う。
READ COMMITTED では SQL の依存関係で評価順を確定すれば、内部コマンドは先行する変更を参照できる。
兄弟の式の評価順には依存しないこと。
待機した UPDATE は競合に勝った対象行に対して条件を再検査し、その行から SET の
コピー元プロパティを取得する。対象外の照合要素とそのプロパティはコマンドの
Snapshot で読み、書込み用にロックしない。
古い REPEATABLE READ Snapshot では代わりに `40001` となり得る。
deadlock や直列化失敗は呼出し元の再試行に委ね、隠さない。
読取り専用トランザクションは書込みを拒否する。
ID／端点、専用 MVCC／TOAST／WAL、`wal_level = logical` で専用行が heap 形式で格納される動作は維持する。
ノード削除は cascade でなく RESTRICT のままとする
（PostgreSQL 18 の RESTRICT 検査は `23001`）。
隠れた参照エッジでもノード削除を妨げ得る。

内部 commit やエラーの握りつぶしは導入しない。
制約／ポリシー違反、資源エラー、取消しでは、失敗した文による変更をすべてロールバックする。
DML 完了後のグループ化や出力で発生するエラーも同様とする。
通常の呼出し元のトランザクション／savepoint を維持する。
通常の SQL と同様、関数の成功はトランザクションの commit ではない。

## 資源契約と受け入れ

`max_mutations` は **グループ化と DISTINCT の前**の、実際に更新／削除した行を数える。
`DETACH DELETE` で削除した接続エッジも含む。
値が変わらないプロパティ更新も数える一方、BEFORE trigger が抑止した行は数えない。
更新件数か最終出力の上限を超過したら `54000` とし、切詰めや部分的変更を残さない。
実体化する関数の呼出し後は、外側の SQL LIMIT でこの検査を回避できない。
LIMIT 0 では関数自体が呼ばれない場合がある。
上限は呼出し単位であり、外側のクエリ全体やトランザクション全体の上限ではない。

ストリーミングの SPI destination receiver が RETURNING の各行を検査し、
先に無制限の SPI 結果を収集しない。
グループ化する書込みでは、検査済みの入力を一時ファイルに書き出せる tuplestore に保持し、
PostgreSQL で集約する。グループ化しない場合の末尾の `DISTINCT` には tuplesort、
実体化する出力には tuplestore を使い、どちらも一時ファイルに書き出せる。
`work_mem`、`temp_file_limit`、割当てエラー、文の取消しは通常の動作を維持する。
更新件数上限は、走査行数、trigger の副作用、バイト数、一時 I/O、ロック待ち、実行時間の上限ではない。
PostgreSQL の timeout と運用上の資源制限は別途設定する。

`query_mutations` は新／削除イメージ、同時代入によるプロパティのコピー、マップを置き換えるパラメーターの
null・RLS・グラフ型制約の扱い、両方向、自己ループ、
連結パターン、複数照合でも要素ごとに1回の更新、誤った API／型の拒否、外側の LIMIT／DISTINCT と独立した上限、
部分書込み／DML 後のエラーの rollback、RESTRICT、trigger の書換え／抑止、
同一文の書込み可視性、削除した専用行の TOAST 値、実際の spill、取消し／再利用を扱う。
`query_mutations_rls` は最小限の DML 権限、照合パス内の要素を含む不可視のノード／エッジ、
WITH CHECK、owner／FORCE／BYPASS、`row_security = off` を扱う。
量化のケースでは対象の重複排除、探索状態数の厳密な境界、既定値を超える上限の指定も検査する。
最短選択のケースでは端点対ごとの同着、
WHERE の適用順、選択前の不可視の近道の除外を検査する。
`storage_query_mutations` は並行 UPDATE の待機後の対象行に対する条件再検査、
プロパティコピーに使う行の版、再検査で不適格となった場合に最短経路を選び直さないこと、
古い Snapshot の直列化エラーを検査する。

`SET`／`REMOVE` や量化パスを使った削除の複数対象、スキーマで型付けしたプロパティ保存、グラフ値、
グラフ固有の CBO／Custom Scan は今後の課題とする。
機能別の正しさの受け入れであり、完全な GQL 適合性や数億ノードでの性能実証ではない。
