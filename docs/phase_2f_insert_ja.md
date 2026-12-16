# Phase 2f: トランザクション対応のノード／エッジ INSERT

**状態:** [`gql.execute`](phase_2e_mutations_ja.md) の実験的な拡張。
第6引数で一括 INSERT の束縛行数を制限でき、第7引数で量化照合の探索状態数を明示できる。
`gql.query` とネイティブ保存形式は変更しない。
このサブセットは ISO GQL 適合性を表明しない。

## 構文

単独の INSERT でノードを1つ作成する。

```sql
SELECT *
FROM gql.execute(
    'query_example',
    'INSERT (n {name: $name, active: TRUE})
     RETURN GRAPH_ID(n), n.name',
    '{"name":"Grace"}', 1, 1
) AS t(node_id gql.graphid, name jsonb);
```

選択したグラフの既存ノード間に、有向エッジを1つ作成する。

```sql
SELECT *
FROM gql.execute(
    'query_example',
    'MATCH (a), (b) WHERE GRAPH_ID(a) = $"from" AND GRAPH_ID(b) = $to
     INSERT p = (a)-[e:KNOWS {rank: 1}]->(b)
     RETURN GRAPH_ID(e), LABEL(e), NODE_IDS(p), e.rank',
    '{"from":1,"to":2}', 1, 1
) AS t(edge_id gql.graphid, label text, node_ids gql.graphid[], rank jsonb);
```

プロパティで既存ノードを照合し、同じ INSERT で作成した新規ノードを接続する。

```sql
SELECT *
FROM gql.execute(
    'query_example',
    'MATCH (a WHERE a.name = $"existing"), (b) WHERE GRAPH_ID(b) = 2
     INSERT p = (a)-[:KNOWS]->(n:Person {name: $name})<-[:KNOWS]-(b),
            (n)-[:KNOWS]->(n)
     RETURN NODE_IDS(p), EDGE_IDS(p), n.name',
    '{"existing":"Ada","name":"Katherine"}', 1, 4
) AS t(nodes gql.graphid[], edges gql.graphid[], name jsonb);
```

固定長パスを照合し、そのノード間に新規エッジを作成する。

```sql
SELECT *
FROM gql.execute(
    'query_example',
    'MATCH old = (a)-[e:KNOWS WHERE e.rank IS NULL]->(b)
     WHERE a.name = $"from" AND b.name = $to
     INSERT fresh = (b)-[:INTRODUCED_BY]->(a)
     RETURN EDGE_IDS(old), EDGE_IDS(fresh)',
    '{"from":"Ada","to":"Grace"}', 1, 1
) AS t(old_edges gql.graphid[], new_edges gql.graphid[]);
```

[Phase 2a の例](phase_2a_query_ja.md)で `query_example` とノード1、2を作成できる。
次の例は、照合済みノードを端点として再利用せず、`name` を新規ノードにコピーする。

```sql
SELECT *
FROM gql.execute(
    'query_example',
    'MATCH (a) WHERE GRAPH_ID(a) = 1
     INSERT (n:"Copy" {name: a.name})
     RETURN n.name',
    '{}', 1, 1
) AS t(name jsonb);
```

INSERT ではカンマ区切りで最大4パス、全体で有向エッジ8項まで指定できる。
ノード名が MATCH で束縛済み、または INSERT の前の位置で宣言済みなら同じノードを再利用し、
それ以外のノードは新規作成する。再利用するノードにはラベルやプロパティを指定できない。
エッジは毎回新規作成し、ラベルを1つ指定する。エッジ変数名を付ける場合は未使用の名前を使う。
新規ノードとエッジのラベルは `:` または `IS` で指定する。
少なくとも1要素を作成する必要がある。`RETURN` または `RETURN DISTINCT` を指定する場合は、
従来どおり厳密な SQL 結果型を指定する。明示または暗黙の `FINISH` では、`gql.execute` は
`RETURN COUNT(*)` と同じ `bigint` の結果を1行返す。作成した要素の数ではなく、結果の束縛を数える。
SQL の結果型は `AS t(count bigint)` と宣言する。
任意で付けたパス名のメタデータは、エッジの保存方向にかかわらず記述順に対応する。
RETURN は BEFORE trigger による書換えを含む挿入後イメージを使う。

MATCH には、最大4パターン・エッジ8項までの固定長パターンを指定できる。
上限は INSERT 側とは別に数える。
固定長パスは両方向照合、パス名、読取りの固定長パターンと同じラベル条件・
[WHERE 条件](phase_2m_boolean_where_ja.md)に対応する。RETURN には挿入または照合した要素の
スカラー値（[`ELEMENT_ID(variable)`](phase_2a_query_ja.md#要素識別子) を含む）や
パス情報を指定できる。INSERT パターンの上限内で照合済みノード変数を再利用できる。
無名の単独ノードを含め、MATCH パターンを書込みの条件としてだけ使うこともできる。
照合済みエッジは INSERT のエッジとして再利用できず、
INSERT で宣言した変数は MATCH から参照できない。

RLS と絞り込みの適用後、束縛が0行なら何も書き込まない。
従来の API では1行なら INSERT に使い、匿名エッジだけが違う場合も含め、
2行以上なら採番前に `21000` で失敗する。

既存ノード同士にエッジを1本だけ作成する場合、MATCH が単独ノードだけで、
各ノードに最上位の論理積で必須となる `GRAPH_ID` の等値条件があり、
ノード内の `WHERE` がなく、挿入するプロパティ式で MATCH の束縛を参照しなければ、
従来どおり単一の SQL 文で処理する。MATCH の束縛を INSERT のプロパティ式で
参照する場合は段階実行を行う。
ID には既存の厳密な正の整数変換ルールを適用し、null との等値比較は照合しない。
別名の MATCH 変数が同じ ID を指してもよい。
1つの MATCH ノードを両端に記述して自己ループも作成できる。
入向きの `(b)<-[e:KNOWS]-(a)` は `a` から `b` へのエッジを保存し、
パス情報は `b` から `a` の順になる。並行エッジには新しい ID を採番する。

新規要素ごとに `{key: value, ...}` を指定でき、キーは要素内で一意、文全体で最大32項目。
省略または `{}` では空のプロパティオブジェクトを作る。
値には条件付き `CASE`・四則演算・比較・厳密な型変換を含む
[SET と同じスカラー式と上限](phase_2e_mutations_ja.md#プロパティと返却イメージ)を適用する。
MATCH で束縛した名前付きの単一ノードやエッジ、および名前付きパスの長さと順序付き ID 列を参照できる。
例えば `{amount: e.unit_price * $quantity, from_id: ELEMENT_ID(a)}` は、照合値と
パラメーターを組み合わせ、照合時に取得した `a` の識別子を JSON 文字列として保存する。
書込み段階では保存済みの照合値を使って式を評価する。評価エラーでは文の挿入をすべて取り消すが、
sequence の欠番は残り得る。パラメーターや変換しないコピーではオブジェクト／配列も扱える。
コピー元にキーがない場合や値全体が
NULL／JSON null の場合はコピー先のキーを省略し、入れ子の null は保持する。
プロパティキー、ラベル、リテラル、入力パラメーターは SQL 文字列に埋め込まず束縛する。
グループの要素単位の式と横方向集約には SET と同じ規則を適用する。
これらを含むプロパティマップは、選択された束縛だけを MATCH の固定スナップショットで
評価し、その結果を書込み段階に渡す。
INSERT で作る変数、パス全体、グラフ要素そのものはプロパティ値に直接使えない。
[Phase 2h](phase_2h_node_labels_ja.md) でノードラベルと端点のラベル照合を追加した。
`INSERT` の後に書く作成パターン自体は量化できない。

## 上限付きの一括 INSERT

第6引数に `max_bindings` を指定すると、複数の MATCH 行にパターンを適用できる。
このオーバーロードは INSERT 専用。次の例では、2つの既存ノードに対し、
それぞれ新規ノードとエッジを作成する。

```sql
SELECT *
FROM gql.execute(
    'query_example',
    'MATCH (a) WHERE GRAPH_ID(a) = 1 OR GRAPH_ID(a) = 2
     INSERT (a)-[e:TAGGED]->(:Batch)
     RETURN GRAPH_ID(e)',
    '{}', 2, 4, 2
) AS t(edge_id gql.graphid);
```

`max_bindings` は1〜256。値が1なら従来どおり `21000`、2以上の上限を超えた場合は
`54000` で失敗し、いずれも書込みも採番もしない。MATCH は書込み前に一度だけ実行し、
上限を超える最初の束縛で失敗する。この上限は走査や結合の作業量を制限するものではない。
匿名要素だけが異なる場合も、可視の束縛行ごとに INSERT パターンを作成する。
新しく書き込んだ行を再び MATCH することはなく、束縛・返却の順序は未規定。

`MATCH` と省略可能な `WHERE` の後の[入力ページング](phase_2e_mutations_ja.md#ページング)は、
ID で固定した入力や量化パスでも `max_bindings` の検査前に適用する。量化パスの同等な
分割はページングの前にまとめる。`LIMIT 0` では束縛を渡さないが、探索状態の上限は検査する。

更新上限は入力ページ内の全束縛で新規作成するノード・エッジの合計に適用し、採番前に検査する。
RETURN への入力は挿入要素ごとではなく、書込みに成功した束縛ごとに1行となる。
[グループ化と縦方向の集約](phase_2e_mutations_ja.md#更新結果のグループ化)は、段階実行でも
保持した挿入後イメージと照合値を使う。`DISTINCT` と末尾のページングはグループ化の後、
`max_rows` の検査前に適用し、書込み件数や入力上限には影響しない。段階実行でグループ化も
`DISTINCT` もなければ、ページング後の出力件数を書込み前に検査できる。
結果処理でエラーが起きれば書込み全体を取り消すが、sequence の欠番は残り得る。

## 量化 MATCH 入力

MATCH には[固定長と量化のパス](phase_2b_paths_ja.md#量化パスの組合せ)を最大4つ指定でき、
記述上のエッジは合計8項、有界の項はパスごとに64ホップまで。
[無界の入力](phase_2b_paths_ja.md#無界量化子g061)には、再訪制限または選択枠が有限の適格な
`WALK` が必要。エッジの方向、長さ0、インライン条件は読取りと同じ。途中の区間境界を含む
照合済みの単一ノードを再利用でき、単一ノードや固定エッジからプロパティ値を取得できる。
RETURN では照合済みのパス情報、順序付きグループ、入れ子を含むグループの横方向集約も返せる。
作成パターンのプロパティには要素ごとに変換したグループ配列や横方向集約を使えるが、
グループを単一のグラフ要素として扱うことはできない。

```sql
SELECT *
FROM gql.execute(
    'query_example',
    'MATCH ALL SHORTEST TRAIL p = (a)-[:KNOWS]->(m)-[more:KNOWS]->{0,2}(b)
     WHERE GRAPH_ID(a) = $"from"
     INSERT (a)-[e:REACHED {name: CAST(b.name AS STRING)}]->(b)
     RETURN GRAPH_ID(e), EDGE_IDS(p), more',
    '{"from":1}', 16, 16, 16, p_max_states => 1000
) AS t(edge_id gql.graphid, matched_edges gql.graphid[], extra_hops gql.graphid[]);
```

同じ端点に到達しても、経路が異なれば別の束縛となる。同じ経路と同じ名前付き束縛を生む区間分割は
`max_bindings` の検査前に1つにまとめる。名前付きの区間境界やグループが異なる場合は、
RETURN に含めなくても別の束縛となる。5引数の形式は引き続き最大1束縛。
5引数・6引数とも量化 INSERT の状態数上限は既定で100,000。
7引数形式では `p_max_states` に1〜1,000,000を指定できる。

状態数は始点条件を通過した可視の探索開始点と、展開が許可された各ホップを数える。
複数区間のパスでは、ホップを消費しない区間の前進や反復の開始も数える。
後でフィルターや重複排除で除かれる状態も対象となる。`max_states` を超えると、照合結果が0件でも
採番前に `54000` で失敗する。この上限は個々の走査、I/O、メモリや所要時間を制限するものではない。

## INSERT 入力の経路選択

`ANY [k]` とすべての[最短 selector](phase_2d_shortest_ja.md)を、固定長と対応済みの
量化 MATCH 入力に指定できる。順序付き端点対ごとに照合を選ぶ。
各選択対象パスを独立して評価してから結合する。
書込み入力にも[選択対象パスのスコープ制約](phase_2m_boolean_where_ja.md#非局所インライン条件g041)を適用する。
パターン条件と呼出し元の RLS は選択前に、WHERE 節は選択後に適用する。除かれた経路は
選び直さない。選択後も条件を満たす束縛だけが
`max_bindings` の対象となる。

書込み前に束縛を確定する。固定長入力には読取りと同じ SQL の結合と順位付けを用い、
`max_states` は適用しない。量化入力は読取り側の幅優先探索を使わず、正本を読む SQL で列挙する。
経路選択では上限内の探索状態をすべて処理して候補を整列し、PostgreSQL の `work_mem` に応じて
ディスクも使う。複数パスは探索状態数の上限を共有する。
経路選択のない単一パスでは状態を逐次受け取り、条件に合う相異なる束縛だけを保持する。

## 可視性・権限・原子性

既存の `_ids` 表と sequence を通して ID を予約し、`RETURNING` を持つネイティブ INSERT で書き込む。
段階実行では、入力・更新上限の確認を済ませてから、全束縛で使う既存端点の重複を除き、
ID 昇順にロックする。各束縛で新規ノードをすべて作成してからエッジを作る。
各段階は1つの MVCC スナップショットを共有し、SQL コマンド ID を進めるため、
エッジの RLS ポリシーなど後続処理から同じ呼出し内で追加した行を参照できる。
ネイティブ SQL の書込みと同じく、呼出し元にグラフの USAGE／SELECT、
予約表の INSERT／SELECT、sequence の USAGE、対象表の INSERT が必要となる。
エッジ INSERT は、ID 昇順に `FOR KEY SHARE` を取得するネイティブ端点検査も使い、
ノードの UPDATE 権限（例: `UPDATE(id)`）と、該当するポリシーを要求する。
特権による書込みや非公開の隣接関係は使用しない。

存在しない、または RLS で不可視のノード・エッジは照合対象にならない。
MATCH の条件判定と照合済み要素の RETURN、およびプロパティのコピーには
元のスナップショットを使う。各束縛で取得した値をコピーし、INSERT 中にコピー元を
読み直すことはない。`RETURN n` や `RETURN e` で
[型付きの単一要素値](phase_2a_query_ja.md#単一のグラフ要素値)を射影できる。
照合済み要素は MATCH 時の行、新規要素は BEFORE trigger の書換えを含む
ネイティブ `RETURNING` の行を返す。単一 SQL 文の経路で trigger がエッジの端点を
書き換えたとき、INSERT パスの `NODE_IDS` は保存されたエッジに沿って探索順で返し、
照合済みの変数は元の束縛を維持する。挿入行には通常どおり制約、trigger、ポリシーを適用する。
ネイティブ端点 trigger は新規エッジの端点ノードを再検査し、ロックする。
その他の照合済み要素は書込み時にロックも再検査もしない。
照合後、ロックするまでに端点が並行削除されるとエラーになる
（READ COMMITTED では `23503`、より強い分離レベルでは `40001` となり得る）。
ネイティブ外部キーと隣接関係の保守は引き続き動作する。

`RETURN p`、`ELEMENTS(p)`、`NODES(p)`、`EDGES(p)` で `MATCH` の固定長・対応済みの量化パスや
名前付き部分パスの値を型付きで返せる。`GROUP_ELEMENTS(g)`、`GROUP_PATHS(leg)` と
[グループのプロパティ射影](phase_2b_paths_ja.md#グループ変数)は順序付き配列を返す。
経路選択と入力ページングの後、
結果を生成する SQL は元の MATCH のスナップショットとコマンド ID を使い、
呼出し元の ACL・RLS の下で順序付きの要素を取得する。後続の挿入やトリガーによる変更は
返す要素の値に反映しない。射影時に要素が欠けていれば、短いリストを返さず `42501`
で失敗する。横方向集約も元の MATCH のスナップショットを使う。
グループ化と縦方向の `COUNT` では、型付き射影なしでリストの同一性を使える。

`p`、`ELEMENTS(p)`、`NODES(p)`、`EDGES(p)` は、単一ノードや自己ループを含む名前付き作成パスにも使える。
要素の探索順とエッジの保存方向は維持する。段階実行では、再利用するノードには MATCH 時の行、
新規要素にはネイティブ `RETURNING` の行を使い、AFTER trigger の後で新規要素を再読取りしない。
単一 SQL 文のエッジ INSERT では、trigger が端点を書き換えても実際の `RETURNING` のエッジを使い、
その端点は文のスナップショットと呼出し元の ACL・RLS の下で取得する。
いずれかの端点がそのスナップショットから見えなければ、ノードを含む射影は `42501` で失敗する。

挿入行は INSERT WITH CHECK を満たし、**SELECT RLS でも可視**でなければならない。
RETURN が `PATH_LENGTH(p)` のような定数だけの場合も同じとする。
ポリシー違反は空の成功結果で書込みを残さず、エラーとなる。
従来の単一 SQL 文の経路では、BEFORE trigger が挿入を抑止した行は計数も返却もしないが、
その ID 予約は残り得る。段階実行では、trigger が要素を抑止するか
エッジの端点を書き換えると文全体が失敗する（`27000`）。
失敗や rollback による sequence の欠番は正常とする。

既存の VOLATILE Snapshot、読取り専用トランザクションの制限、
`max_rows` と `max_mutations` を適用する。
更新件数は新規のグラフ要素だけを数え、照合済み要素、予約行や trigger の作業は含めない。
文エラーと savepoint rollback は挿入要素と予約を両方取り消す。
確定した ID は削除後も再利用しない。MVCC、WAL、`wal_level = logical` での動作は
ネイティブストレージのものを維持する。

`query_insert`、`query_pattern_insert`、`query_insert_rls`、`storage_query_insert` は、
束縛行数の判定、厳密な上限、パス束縛、プロパティのコピー、rollback、呼出し元 ACL／RLS、並行する端点削除と
量化探索の状態数上限、スナップショットの一貫性を検査する。
