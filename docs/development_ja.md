# 開発・テスト

## 基準環境

- Apple Silicon、macOS 26 以降。
- Apple Container 1.7.1 以降。
  [Apple 公式手順](https://github.com/apple/container)でインストールする。
- ホストの必要ツールは `make` と POSIX shell。
  ホストへの PostgreSQL、Docker、Compose の導入は不要。
- PostgreSQL 18.7、C、PGXS。開発用の既定ベースは公式 OCI イメージ
  `docker.io/library/postgres:18.7-bookworm`。
- PostgreSQL の Perl TAP モジュールと `libipc-run-perl` は
  ホストではなく開発イメージに導入する。

```sh
container system start --enable-kernel-install
make test
```

最初のコマンドはユーザーの Container サービスを起動し、
Apple 推奨 Linux カーネルをダウンロードする場合がある。
初回ビルドではベースイメージと Debian／PGDG の開発パッケージも取得する。
これらは共有の実行基盤・キャッシュであり、本プロジェクトからグローバルサービスを
停止したり、無関係なコンテナ・イメージを一括削除したりしない。

## コマンド

| コマンド | 動作 |
| --- | --- |
| `make help` | ローカルコマンドを表示。実行基盤とホスト PostgreSQL は不要 |
| `make image` | 拡張をインストールした開発イメージをビルドして保持 |
| `make test-base-image TEST_BASE_IMAGE=...` | 反復テスト用にツールチェーンだけのイメージを作成して保持 |
| `make test` | 新規の非公開クラスタで PGXS `installcheck` を実行。一時イメージは削除し、`TEST_BASE_IMAGE` を指定した場合は再利用 |
| `make test-formal-engine` | [版を固定した Lean](../formal/README.md) を使い、新規の非公開クラスタで参照モデルと実装の結果を比較 |
| `make test-unicode UNICODE_DATA_DIR=...` | Unicode 16.0 の正規化・完全な大小文字変換と `gql.request` の識別子境界・十進数字を検証 |
| `make test-uca UNICODE_DATA_DIR=...` | Trixie を使い、`gql.uca_compare` で ICU の CLDR 46 ルート照合の順序と Unicode 16.0 の正準等価性を検証 |
| `make bench-expand` | 作成した合成グラフで[2つの展開経路を比較測定](phase_2o_expand_benchmark_ja.md) |
| `make bench-rls` | 作成した合成グラフで[ノード・エッジ RLS のコストを測定](phase_2r_rls_benchmark_ja.md) |
| `make compare-images` / `make compare-smoke` | [Neo4j・Apache AGE の ARM64 環境](engine_comparison_ja.md)を準備し、同じ条件で最短経路を確認 |
| `make bench-patterns` | 3エンジンで[合成グラフの読み取りパターン](engine_comparison_ja.md#合成グラフの読み取りパターン比較)を比較測定 |
| `make bench-transactions` | 1・4・8接続で[グラフトランザクションのコミット性能](engine_comparison_ja.md#グラフトランザクションの並行性能)を比較測定 |
| `make bench-shortest` | pggql・Neo4j・Apache AGE の[有界最短経路のウォーム時レイテンシ](engine_comparison_ja.md#有界最短経路ベンチマーク)を測定 |
| `make bench-shortest-rls` | 同一ロールで、[pggql の最短経路 BFS に対するノード・エッジ RLS のコスト](engine_comparison_ja.md#固定端点bfsのrlsコスト)を測定。両方向の探索は `SHORTEST_DIRECTION=either` |
| `make psql` | ビルドし、新規の非公開クラスタに対話型 psql で接続 |
| `make shell` | ビルドし、非 root shell を起動。DB は自動起動しない |

状態上限と旧設定からの移行は[最短経路の公開仕様](phase_2d_shortest_ja.md#実行方式と資源制限)を参照。

`make test-unicode` では、公式の [Unicode 16.0.0 UCD](https://www.unicode.org/Public/16.0.0/ucd/) から
`DerivedCoreProperties.txt`、`NormalizationTest.txt`、`SpecialCasing.txt`、`UnicodeData.txt` をローカルの同じ
ディレクトリに置き、そのパスを `UNICODE_DATA_DIR` に指定する。Python 3.9 以降を使用し、
入力ファイルを固定の SHA-256 ダイジェストで検査する。XID ヘッダーを変更せずに再生成結果と
比較する。使い捨ての UTF-8 PostgreSQL クラスタで正規化と文脈によらない完全な大小文字変換を
検査する（U+0000 を含む文字列でも検査する）。また、各 XID 範囲の両端とその直前・直後の
文字を区切りなし別名の先頭・後続に置いた場合の受理・拒否を確認し、
十進数字の値を `UnicodeData.txt` と照合する。
UTS #10 の照合順序は対象外。

`make test-uca` では、Unicode 16.0 の `NormalizationTest.txt` と同じディレクトリに CLDR 46 の
[`CollationTest_CLDR_NON_IGNORABLE.txt`](https://raw.githubusercontent.com/unicode-org/cldr/release-46/common/uca/CollationTest_CLDR_NON_IGNORABLE.txt)
を置く。このターゲットでも入力ファイルの SHA-256 ダイジェストを検査する。
UCA の3レベルの重みに加え、使い捨て DB の既定の ICU 照合順序が異なっていても、
GQL がコードポイント順で比較することを確認する。
同期する3つの Unicode 規格・附属書にわたる検証には、ICU 76.1 を備えた PostgreSQL 18.7 Trixie を
基準とする。既定の Bookworm イメージは ICU データが古いため、この検証には使わない。

```sh
make test-base-image TEST_BASE_IMAGE=pggql-test-base:pg18-trixie \
  PG_IMAGE=docker.io/library/postgres:18.7-trixie
make test test-unicode test-uca UNICODE_DATA_DIR=/path/to/data \
  TEST_BASE_IMAGE=pggql-test-base:pg18-trixie
```

ICU 対応の PostgreSQL に対してネイティブビルドする場合は、対応する ICU の開発用ヘッダーと
ライブラリ（Debian では `libicu-dev`）も必要。開発イメージでは自動で導入する。

`make psql` では `CREATE EXTENSION pg_gql;` を実行してから `gql.version()` を呼ぶ。
`\q` で終了すると、クラスタを停止してコンテナを削除する。
今回の雛形には永続的な開発 DB を設けていない。

`make shell` で使う開発イメージには、ビルド時点のソースが入る。
バイナリと回帰試験出力はコンテナ内に置く。
失敗時はサーバーログ、SQL／isolation の差分、TAP ログの末尾を表示し、非ゼロで終了する。
対話的に調査するときは `make shell` の後に以下を実行する。

```sh
sh tools/test-container.sh
```

shell を終了するまでコンテナを保持する。回帰試験出力は
`/workspace/results/`、`output_iso/`、`tmp_check/log/` にある。
差分は `regression.diffs` または `output_iso/regression.diffs` に出力する。
テストランナーと TAP 基盤は試験失敗時にも DB を停止する。

## 分離と資源

テストゲストの VM 資源は既定で 2 CPU、2 GiB。

```sh
make test CPUS=4 MEMORY=4g
make test TEST_BASE_IMAGE=pggql-test-base:pg18-bookworm
```

テストイメージのビルドでは既存の BuildKit の CPU・メモリ割り当てを使う。
ビルダーが存在しない場合は Apple Container の既定値を使う。

### テストイメージの保持方針

`make test`、`make test-formal-engine`、`make test-unicode`、`make test-uca` は、
既定では実行ごとに固有の `pggql-test` タグでツールチェーンだけのイメージを作る。
現行のソースとテスト入力を読取り専用でマウントし、使い捨てゲスト内にコピーして
ビルド・インストールした後に `postgres` でテストする。テストの成否に関わらず、
ゲスト削除後に一時タグだけを削除する。強制終了などで後片付けできなかった場合は、
`container list -a` で該当ゲストがいないことを確認し、報告された一時タグを
完全指定して `container image delete` する。共有資源の一括削除は行わない。

反復検証では、PostgreSQL とディストリビューションの組み合わせごとに
`make test-base-image TEST_BASE_IMAGE=pggql-test-base:pg18-bookworm` などで
キャッシュを1件用意し、同じタグをテストに渡す。既存の互換開発イメージも指定できる。
この方式では指定したイメージが PostgreSQL と ICU のバージョンを決める。
`PG_IMAGE` はイメージをビルドするときだけ有効。再利用時は BuildKit を呼び出さず、
指定タグも削除しない。
`make image`、対話調査、ベンチマーク用のイメージは従来どおり保持する。
複数 worktree が保持用の開発イメージを作る場合は `IMAGE` タグを分ける。
テストゲスト名と一時タグは実行ごとに異なる。`container system df` ではイメージと
コンテナの使用量が別々に表示される。レイヤーは共有されたりビルダーキャッシュに残ったり
するため、タグ削除で表示サイズ分の空き容量が戻るとは限らない。

テストはイメージ内の `postgres` OS ユーザーで実行する。
ローカルソケット認証の `trust` は**使い捨ての非公開テスト VM 内のみ**に限定し、
TCP 待受けを無効化し、ポートや書込み可能なホストディレクトリを公開しない。
SQL／isolation クラスタはホスト認証を拒否し、TAP のレプリケーションには非公開 Unix socket を使う。
耐久性設定（`fsync`）は有効のままにする。
永続 DB や本番サーバーにこの設定を流用しない。

ルートの `Makefile` は Apple Container の入口、
`Makefile.pgxs` は拡張のネイティブビルド用。

```sh
make -f Makefile.pgxs
make -f Makefile.pgxs install
make -f Makefile.pgxs installcheck
```

これらには PostgreSQL 18.7 のサーバーヘッダー／PGXS が必要で、
`installcheck` には起動済みテストサーバーも必要。
複数バージョンがある場合は `PG_CONFIG` を指定する。
`installcheck` は回帰試験用 DB を作り直すため、本番サーバーに向けない。
通常の開発では `make test` を使用する。

## バージョンと再現性

`make image PG_IMAGE=...` でベースを変更できる。
PostgreSQL 18.7 かつ Debian ベースの Containerfile と互換なイメージのみを対象とする。
専用ストレージのソースで未監査のヘッダーを拒否し、ライブラリ初期化でも不一致の実行サーバーを拒否する。
パッチ単位のタグを指定しているが、レジストリのタグと APT リポジトリは
不変のロックではないため、パッケージ更新が入る場合がある。
リリースの再現性が必要な時点で、ベースと開発イメージの digest、
導入パッケージの版を記録し、APT snapshot の方針を定める。

```sh
container image inspect pggql-dev:pg18
container run --rm pggql-dev:pg18 dpkg-query -W
```

実行サーバーとヘッダーはともに PostgreSQL 18.7 に揃える。
`src/native/pg/` の適応したソースは PostgreSQL License と元の著作権通知を維持する。
更新時は必要な上流修正を統合し、専用形式／分離制御／復旧の受け入れ試験を再実行する。
バージョンガードを緩めるだけの更新は行わない。独自の統合コードは MIT を維持する。

## テストの拡張と CI

`bootstrap` 回帰試験は、拡張の作成、C ライブラリの読込み、
ライブラリと SQL のバージョン一致、削除を確認する。
`graphid` は[Phase 1a の型契約](phase_1a_graphid_ja.md)を対象とし、
索引統合、バイナリ COPY、不正入力の拒否を確認する。
これらはグラフストレージ、GQL、分離制御、障害復旧を確認する試験ではない。
追加の [Phase 1b 試験](phase_1b_reference_ja.md)ではテスト専用の heap 参照モデルに対し、
探索／整合性、分離制御の実行順序、障害復旧、論理 dump／restore を確認する。
その成功をネイティブグラフストレージの対応表明には使わない。
別の[インストール対象のネイティブストレージ試験](phase_1_storage_ja.md)で、
実際のグラフ API、AM、権限／RLS、有界隣接関係／Compaction、
参照モデルとの一致、並行処理、保守、資源エラーを扱う。
ディレクトリの試験は、疎な ID の格納、有界の分割／統合、
古い読者の保持、公開待ち中の新着を扱う。
`storage_native` は物理的な専用フレームと TOAST の所有先を調べ、
COPY、HOT／非 HOT 更新、speculative write、式索引／並行索引構築、
CLUSTER／VACUUM FULL、bitmap／TID／sample scan、実際の並列 worker、
JIT、不適合 DDL の拒否を扱う。
`test/t/002_storage.pl` はプロセスクラッシュ復旧、論理復元、`pg_basebackup`、
hot standby の読取り／昇格、archive PITR を追加し、
Chunk 公開、ディレクトリの分割／統合、RLS と、
replay／復元／standby を通した専用フレーム／TOAST の保持も扱う。
`wal_level = logical` では専用行の変更が論理デコード可能な heap 形式のタプルを格納し、
`test_decoding` で確認する。論理レプリケーションの購読側は未検証。
小規模な試験 VM によって、数億ノードの容量や性能数値を実証したとはみなさない。

[Phase 2a の query 試験](phase_2a_query_ja.md)は parser／analyzer／実行、
正確な資源境界、実際の tuplestore spill、エラー後の後始末を追加する。
ACL／RLS 試験も GQL の入口を扱い、`storage_query_visibility` は
専用エッジの置換／VACUUM に対する READ COMMITTED と古い Snapshot を扱う。
TAP は GQL のロック待ち取消し／再利用と TOAST 属性読取りを追加する。
[Phase 2b の `query_paths` 試験](phase_2b_paths_ja.md)は明示的なパスモード、
長さ0／循環／多重集合の規則、正確なホップ／状態数／引数数境界、TOAST 値、
実際の DISTINCT sort spill、循環クエリの取消しと同一 backend での再利用を追加する。
`storage_query_paths_visibility` で Snapshot／VACUUM の検証を複数ホップに拡張する。
[Phase 2c の `query_path_metadata` 試験](phase_2c_path_metadata_ja.md)は、
名前付きパス、順序付き配列、厳密な整数／配列変換、モード別のエッジ列、
配列 spill／DISTINCT を追加する。テナント／isolation 試験では、
可視な配列の完全一致と、置換／VACUUM を跨ぐ古い Snapshot の長さ／ID も検査する。
[Phase 2d の `query_shortest` 試験](phase_2d_shortest_ja.md)は端点対ごとの
ALL／ANY SHORTEST、同長経路／WHERE の順序、正確な状態数／出力上限、
spill／取消し後の後始末、RLS で隠れた短絡経路／中間ノードを追加する。
`storage_query_shortest_visibility` は置換／VACUUM と古い Snapshot を跨ぐ、
変化する最短長と配列を検査する。
[Phase 2e の更新試験](phase_2e_mutations_ja.md)は型付き SET／REMOVE／DELETE、
独立した更新件数／出力上限、部分書込み／DML 後のエラーの原子的な rollback、
trigger のイメージ、spill／取消し、invoker ACL／RLS での書込みを追加する。
連結固定長パターンでは複数照合、保存方向を問わないエッジ項、対象だけの射影も検査する。
SET ではプロパティの同時代入、欠損／null の削除、参照範囲も検査する。
`storage_query_mutations` は UPDATE の待機後の対象行の条件再検査、
コピー元の行の版、古い Snapshot の直列化失敗を検査する。
量化入力では DML 前の探索状態数上限、対象 ID の重複排除、最短経路の同着と WHERE の適用順、
不可視の近道の除外も検査する。並行試験では、対象行が再検査で不適格となっても最短経路を選び直さないことを確認する。
[Phase 2f の INSERT 試験](phase_2f_insert_ja.md)は、有向パターンの作成、
一括処理の独立した入力・更新・出力上限、型付きイメージ、束縛ごとの JSONB プロパティのコピー、savepoint rollback、
呼出し元の ACL／SELECT／INSERT ポリシーを扱う。量化入力では探索状態数の正確な上限、
同じ端点対への複数経路、長さ0、照合済みパスの射影を検査する。複数区間の入力では、
区間分割の重複排除、異なるグループ束縛、反復を含むパスの固定区間からのプロパティのコピーも検査する。
最短入力では同長経路、選択後の WHERE、束縛数上限、ディスクを使う整列、RLS で不可視の近道の除外を検査する。
並行試験では READ COMMITTED と
REPEATABLE READ での端点削除との競合（一括処理の採番前の失敗を含む）と、
照合済みエッジの並行削除後も、そのプロパティや選択済みの最短経路を保持することを確認する。
[Phase 2g のプロパティ型試験](phase_2g_property_types_ja.md)は、厳密なスカラー結果／引数型、
小数・桁あふれの拒否、小数の厳密な比較、ネイティブ TOAST、
量化パスの選択と WHERE の後の変換、RLS 可視の変換、書込み失敗時の rollback を扱う。
[Phase 2h のラベル試験](phase_2h_node_labels_ja.md)ではラベルの検証、ラベル式、索引付きの照合、
パス状態数上限、呼出し元の ACL／RLS を扱う。`storage_query_mutations` では並行更新後の
ラベル条件の再評価を検証する。保存試験ではラベルを COPY、書換え、
論理復元、スタンバイの WAL 再生、PITR で保持することを確認する。
[Phase 2i のプロパティ制約試験](phase_2i_property_constraints_ja.md)では SQL と GQL の
書込み、必須／任意の型、RLS、トランザクショナルな DDL を扱う。分離試験では
並行する修正・書込みと制約の検証を扱い、TAP では論理復元後の制約を確認する。
[Phase 2j の固定長パス試験](phase_2j_fixed_paths_ja.md)では向きの混在、変数の再利用、
読取り・書込み入力でのパスモード、エッジ数と出力の上限、各位置でのテナント可視性を扱う。
分離試験では Snapshot を跨ぐ
エッジ置換・VACUUM を確認する。
同じ SQL 試験で [Phase 2k の連結パターン](phase_2k_connected_patterns_ja.md) の
間接的な連結、パスごとの情報、出力の重複、上限、全分岐での RLS を確認する。
[Phase 2l の保存方向を問わないエッジ項](phase_2l_either_direction_ja.md) では、
両端点の並び、自己ループの件数、エッジ変数の共有、両方向の RLS を確認する。
[Phase 2m の WHERE の論理条件](phase_2m_boolean_where_ja.md) は読取り、パス、
最短経路、INSERT の試験で、優先順位、NULL、探索開始条件と状態数上限、
INSERT に必須の端点条件を確認する。
[Phase 2n の Chunk Expand](phase_2n_chunk_expand_ja.md) は両実行経路の結果と
RLS 時の切替えを確認し、Chunk Expand 有効時の Snapshot を跨ぐ Compaction と
空の隣接範囲の SSI 競合を扱う。
[Phase 2s の保存方向を問わない量化パス](phase_2b_paths_ja.md)では、両方の展開経路、
自己ループ、向きが混在する探索、パスモード、同長の最短経路、両方向の RLS と
Snapshot を跨ぐ Compaction を確認する。
[Phase 2t の SIMPLE パス](phase_2b_paths_ja.md)は、始点への復帰による閉路の終了、
エッジの逆向きの再訪、正確な状態数の上限を両方の展開経路で確認する。
[Phase 2u のノードのインライン条件](phase_2m_boolean_where_ja.md)は、固定長パターンの共有ノード、
量化パスの始点／終点、最短経路の選択順序、RLS を確認する。
[Phase 2w のエッジのインライン条件](phase_2m_boolean_where_ja.md#phase-2w-エッジのインライン条件)は、
エッジ変数の再利用、両方の展開経路でのホップごとの受理、RLS と正確な状態数上限のもとでの
最短経路の選択を確認する。
[機能・試験対応表](phase_2_features_ja.md)から、対応する ISO/IEC 39075:2024 機能・制限と受け入れ試験を参照できる。

既定の拡張バージョンは `1.0.0`（`sql/pg_gql--1.0.0.sql`）であり、`0.1.0` からの
アップグレードスクリプト（`sql/pg_gql--0.1.0--1.0.0.sql`）を備える。

SQL ケースは `test/sql/`、期待結果は `test/expected/` に追加し、
`Makefile.pgxs` に登録する。
isolation のテンプレートは `test/specs/` に置き、
spec の接頭辞に応じ、PGXS で `test/reference/graph.sql` または
`test/storage/graph.sql` を前置して `.spec` を生成する。
TAP は `test/t/` に置き、期待出力の空白はそのまま保存する。
今後の並行処理・ストレージ・復旧実装ごとに[設計レビュー](design_review_ja.md)の
検証を拡張し、heap 参照モデルの試験だけで検証済みとみなさない。

GitHub Actions による自動 CI/CD ワークフロー（`.github/workflows/`）は
`ubuntu-24.04` 上の Docker で実行され、PostgreSQL 18・19 の全回帰試験（`ci.yml`）、
静的解析・ASan/UBSan・CodeQL・Gitleaks（`security.yml`）、リリースゲートおよび
`.deb` / PGXN パッケージ生成（`release.yml`）、Docker Hub へのマルチアーキテクチャ
（`linux/amd64` / `linux/arm64`）自動公開（`docker-publish.yml`）を担う。
