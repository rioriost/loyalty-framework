# Loyalty Framework — Multi-Tenant Member Points & Loyalty SaaS Platform

[![CI & 3-Way Differential Verification](https://github.com/rioriost/loyalty-framework/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/rioriost/loyalty-framework/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-0d4a46.svg)](./LICENSE)
[![Formal Verification: Lean 4](https://img.shields.io/badge/Formal%20Proofs-Lean%204%20(0%20sorry)-1e6b52.svg)](./formal/LoyaltySpec/Theorems.lean)
[![Database: Azure HorizonDB PG17](https://img.shields.io/badge/Database-Azure%20HorizonDB%20(PostgreSQL%2017)-2b7a78.svg)](./db/migrations/)
[![Repository](https://img.shields.io/badge/GitHub-rioriost%2Floyalty--framework-181717.svg)](https://github.com/rioriost/loyalty-framework/)

**`github.com/rioriost/loyalty-framework`** は、小売・カード・通信・外食などの企業向けに**会員ポイント・ロイヤルティシステムをマルチテナントSaaSとして提供するためのリファレンスアーキテクチャ＆フルスタック実装フレームワーク**です（MITライセンス）。

Oracle Database（PL/SQLストアドプロシージャ）等で個別開発されてきたレガシーなポイントシステムを、**Azure HorizonDB（PostgreSQL 17互換）** 上へ安全に移行し、**Lean 4 形式証明によって会計・残高の不変条件（Invariants）が数理的に保証されたSaaS基盤**として展開できます。

**実装・検証の範囲:** 認証付き台帳APIは同一DBトランザクション内にOutboxを保存し、別プロセスのリレーが設定済みのHTTPS受信先へ配送します。ポータルのサンプル、PII復号、AI、QR、Fabric、Service Busアダプターと期限失効ワーカーはデモまたは設計段階です。Lean 4の証明対象は仕様モデルであり、実API・実クラウドの動作保証とは別です。HorizonDBへの本番リリース条件は[4.3節](#43-horizondb-リリースゲート)を参照してください。

![会員ポイントウォレット Webアプリ ＆ POS/EC取引シミュレータ](./docs/images/dashboard.webp)

---

## 1. このフレームワークが解決する問題と設計の特徴

### 解決する5つの本質的課題（Why Loyalty Framework?）

会員ポイント基盤をSaaSとして構築・運用する事業者や、OracleからクラウドネイティブDBへの移行を担うアーキテクトは、常に以下の5つの壁に直面します。

1. **複雑な有効期限・部分返品・失効後の会計破綻リスク**
   - 「最短有効期限ロットからの自動消費（FEFO）」「複数回の分割返品における逆順返還（LIFO）」「**返品時点で既に有効期限が切れているポイントの扱い（復活させると不正延命、無視すると台帳不一致）**」「**付与ポイントを別決済で使い切った後の購買キャンセル（マイナス残高／Clawback不足額の発生）**」が重なると、従来の手続き型コードやPL/SQLではエッジケースで残高不整合や二重返還バグが頻発します。
2. **SaaSテナントごとの分離要件（セキュリティ vs コスト）の二極化**
   - 大手流通・カード会社（Tier-1）は「他社と物理・クラスタ分離されたDBと顧客管理鍵（CMK）による暗号化」を必須要件とする一方、中堅・SMBテナント（Tier-2）は「初期費用ゼロ・数分での即時利用開始」を求めます。単一のSaaSコードベースで両者を同時に満たす必要があります。
3. **個人情報（PII）漏洩・内部不正・特権アクセス監査の壁**
   - カスタマーサポート（CS）業務での会員検索によるPII大量閲覧リスクや、DB管理者による証跡なき残高改ざんを防ぐため、ポイント台帳と個人情報の完全分離・動的マスキング・職務分掌（SoD）が求められます。
4. **大規模キャンペーン時のホットウォレット競合と台帳肥大化**
   - 秒間数千件の決済集中時における単一ウォレットのロック競合や、数億行に達するポイント台帳のパーティション管理・期限切れスイープ処理の遅延を排除する必要があります。
5. **分析基盤（Microsoft Fabric）との分断と、生成AIのハルシネーション**
   - OLTPへの分析クエリ負荷を避けつつリアルタイムに「会計上のポイント引当金（未消化残高）」を把握したいという財務要件や、AIを業務に導入する際の「誤ったポイント計算・根拠のないCS回答」を防ぐガードレールが必要です。

---

### 本リポジトリの5大設計特徴（Key Architectural Highlights）

| # | 設計の柱 | アーキテクチャ上の特徴と実装アプローチ |
|---|---|---|
| **1** | **Lean 4 形式証明 × 3方向差分テストによる数理的厳密性** | ポイント台帳を「追記型（Append-Only）仕訳帳」として定義し、5つの重要不変条件（①ロット保存則・非負、②FEFO未失効全順序、③部分返還上限と期限後中立性（`+N`/`-N` 同時記録による残高不変）、④Clawback会計恒等式、⑤冪等キー再送保護）を **Lean 4 で機械証明（`sorry` ゼロ）**。さらに **Lean 4 実行オラクル・Rustコア・DBエンジンの3者に10,000シードのランダム取引列を流し込む差分検証（Differential Testing）** をCIに組み込んでいます。 |
| **2** | **選べるハイブリッド・マルチテナント分離（Deployment Stamps [デフォルト] / Shared RLS [選択可能]）** | SaaS事業者はテナント契約時に分離方式を選択可能。**デフォルトの `DeploymentStamp` 方式**はテナント専用のAzureリソースグループ＋独立HorizonDBクラスタ＋専有Key Vault CMKをプロビジョニングし、ノイジーネイバーとデータ混在を物理遮断。**選択可能な `SharedRls` 方式**は共有クラスタ上で `FORCE ROW LEVEL SECURITY` と `SET LOCAL app.current_tenant_id` により全128パーティション子表まで強固に論理分離します。 |
| **3** | **ゼロトラストPII保護・動的マスキング・改ざん不能監査証跡** | 台帳スキーマ（`loyalty_ledger`）には無意味な `wallet_id`（UUID）のみを格納し、氏名・メール・電話番号は別スキーマ（`member_pii`）で **Azure Key Vault テナント別CMKによるAEADエンベロープ暗号化**。CSロールには **PostgreSQL Anonymizer (`anon`)** による動的マスキングをDB層で強制し、特権監査ロールが復号・閲覧する際は **Azure Confidential Ledger** へ改ざん不能な監査レシートを記録します。 |
| **4** | **HorizonDB（PostgreSQL 17）高速分散設計 × Microsoft Fabric OneLake 連携** | `wallet_id` の **128ハッシュパーティション × 月次レンジパーティション**、ホットウォレット向け **16 Sub-wallet スロット分散**、`FOR UPDATE SKIP LOCKED` による非ブロッキング失効スイープを実装。さらに **Microsoft Fabric OneLake Mirroring（ゼロETL CDC）** により、OLTPに負荷をかけずポイント引当金（Point Liability）集計や施策の因果推論をリアルタイム実行します。 |
| **5** | **ハルシネーションを排除した「ガードレール付きAI省力化」** | **「金銭・ポイント数の確定計算にLLMを一切介在させない」** 原則を徹底。AIは ① Oracle PL/SQL移行時の不一致パターンのクラスタリング診断、② 自然言語からの型付きキャンペーンDSL生成（＋Fabric OneLake過去データによる予算超過シミュレーション）、③ **`pg_diskann` ベクトル検索で会員の実取引ロット（`lot_entry`）を根拠引用するCS回答ドラフト生成** の3領域に限定して省力化を実現します。 |

---

## 2. SaaS事業者から見たシステム全体像（3層ポータル＆API構成）

本リポジトリは、SaaS事業者がそのままマルチテナントサービスとして運営できるよう、**3つのロール別Webポータル**と**ステートレスAPI / BFF**を備えています。

```
┌─────────────────────────────────────────────────────────────────────────────────────┐
│                          SaaS Control Plane & Multi-Tenant BFF                      │
│  ┌─────────────────────────┐  ┌─────────────────────────┐  ┌─────────────────────┐  │
│  │ ① SaaS事業者ポータル      │  │ ② テナント運営ポータル    │  │ ③ 会員向けWebアプリ   │  │
│  │   (/control-plane/)     │  │   (/tenant-admin/)      │  │   (/member-app/)    │  │
│  │ ・テナント新規作成         │  │ ・会員検索/FEFOロット確認 │  │ ・ISO QR/1Dバーコード│  │
│  │ ・分離方式選択             │  │ ・PIIマスキング/復号監査  │  │ ・60秒HMACワンタイム │  │
│  │   - DeploymentStamp(既定)│  │ ・pg_diskann AI CS回答  │  │ ・有効期限3色バケット│  │
│  │   - SharedRls(選択可)    │  │ ・Clawback要審査債権決裁  │  │ ・ランク進捗/クーポン│  │
│  │ ・128シャード/SLO/Fabric │  │ ・AIキャンペーンDSL/試算  │  │ ・POS/ECシミュレータ │  │
│  └────────────┬────────────┘  └────────────┬────────────┘  └──────────┬──────────┘  │
└───────────────┼────────────────────────────┼──────────────────────────┼─────────────┘
                │                            │                          │
                ▼                            ▼                          ▼
┌─────────────────────────────────────────────────────────────────────────────────────┐
│           Tenant Routing Layer (X-Tenant-Id -> Stamp Endpoint or Shared RLS)        │
├──────────────────────────────────────────┬──────────────────────────────────────────┤
│   [Default] Deployment Stamps (Tier-1)   │     [Selectable] Shared Pool RLS (Tier-2)│
│  ・Dedicated RG + HorizonDB Cluster      │  ・Shared HorizonDB Cluster              │
│  ・Dedicated Azure Key Vault CMK         │  ・FORCE ROW LEVEL SECURITY on 128 parts │
│  ・Complete Noisy-Neighbor Isolation     │  ・Transaction-scoped app.current_tenant │
└──────────────────────────────────────────┴──────────────────────────────────────────┘
```

### SaaS事業者の主要オペレーションと提供価値

1. **テナント・オンボーディングとティア別プラン設計（`/control-plane/`）**
   - **Enterprise Stamp プラン（デフォルト：`DEPLOYMENT_STAMP`）**: 金融・大手小売向け。Bicepモジュール（`infra/bicep/modules/deployment-stamp.bicep`）により専有HorizonDBクラスタ・Key Vault CMK・VNet統合を自動展開し、テナントカタログへ専用エンドポイントを登録します。
   - **Standard Shared プラン（選択可能：`SHARED_RLS`）**: 中堅・マルチブランド実証向け。共有クラスタ上に数秒でプロビジョニングし、RLSポリシー（`db/migrations/003_rls.sql`）でテナント境界を強制します。
2. **テナント運営者（加盟店・ブランド担当者）への管理ポータル提供（`/tenant-admin/`）**
   - 会員ごとのFEFOポイントロット内訳、不変台帳（`ledger_tx` / `lot_entry`）の追跡、使い切り後返品で発生した要審査案件（`review_case`）の承認・免除（職務分掌チェック付き）、AIによるCS回答ドラフト作成、キャンペーンDSLの生成とFabric OneLake試算をブラウザから完結できます。
3. **エンドユーザー（会員）向けデジタル会員証Webアプリ提供（`/member-app/`）**
   - 国内主要ポイントアプリ（Vポイント、楽天PointClub、dポイント、MGRe等）のUXパターンと **Apple Human Interface Guidelines (HIG)** の段階的開示・タブバー設計原則を取り入れたスマートフォンUI。
   - **ISO/IEC 18004 準拠の2次元QRコードSVG ＋ Code-128 1次元バーコードSVG**（60秒ローテーションHMAC署名付きワンタイムトークン）、3色有効期限バケットバー、会員ランク進捗、ワンタップ獲得クーポン、および右ペインの **POS/EC/基準時計リアルタイムシミュレータ** を備えています。
4. **Oracle既存顧客の段階的マイグレーション提供（`migration/oracle/`）**
   - 既存のOracle `PKG_POINT_CALC` からルールを抽出し、旧DBの取引履歴を再生して**個別ロットと有効期限別の集計が1ポイントの誤差もなく一致するか**を照合します。`reconcile_lots.sql` はロットと元取引の対応違い、空の会員スナップショット、未解決例外、例外フラグ付きウォレットの残高差も不合格にします。[切替前照合](migration/oracle/README.md)では、最終SCNでOracle側から取得した件数とSQL照合の両方を検証します。合格だけでは切替できません。最終SCNの原本と、移行済みキーでの再送・切替をまたぐ返品の実証が必要です。

---

## 3. 設計・実装ドキュメント総合インデックス（Documentation Index）

本リポジトリのすべての設計根拠・アーキテクチャ図・状態遷移表・実装計画・API契約は以下のファイルに体系化されています。**まずは `docs/loyalty-system-design.html` をブラウザで開いてご覧ください。**

### A. コア設計書・実装計画書（`docs/`）

| ドキュメント | 対象読者 | 概要と収録セクション |
|---|---|---|
| **[`docs/loyalty-system-design.html`](./docs/loyalty-system-design.html)**<br>*(システム基本・詳細設計書)* | SaaS事業者、アーキテクト、セキュリティ監査担当 | **本フレームワークのマスター設計書（SVG図解・状態遷移表・一次資料リンク付き）**<br>• **[01 業務範囲と制度の設定](./docs/loyalty-system-design.html#scope)**: ポイント付与・FEFO利用・LIFO部分返品・失効・Clawbackの業務定義<br>• **[02 Azure・Microsoft Fabric構成とデータの責任](./docs/loyalty-system-design.html#architecture)**: Container Apps, HorizonDB, Service Bus, Key Vault, Confidential Ledger, Fabric OneLake の責務分担<br>• **[03 台帳とデータモデル](./docs/loyalty-system-design.html#ledger)**: 追記型台帳（`ledger_tx`, `point_lot`, `lot_entry`, `return_consumption_link`, `review_case`）とPII分離モデル<br>• **[04 期限別残高を取引で追う](./docs/loyalty-system-design.html#example)**: 7/01付与〜7/20 FEFO消費〜7/25部分返還〜8/01失効〜8/03期限後返還（`+40/-40`）の完全トレース表<br>• **[05 APIとトランザクション](./docs/loyalty-system-design.html#api)**: 冪等キー制御、ロック順序規約、Sub-walletスロット、エラー規約<br>• **[06 3層マルチテナントWeb UI設計とデモ](./docs/loyalty-system-design.html#ui)**: Control Plane / Tenant Admin / Member PWA の画面設計と60秒HMAC QR仕様<br>• **[07 テナント分離・可用性・運用](./docs/loyalty-system-design.html#ops)**: `DeploymentStamp`（デフォルト）と `SharedRls`（選択可）の比較、128パーティション、SLO/DR設計<br>• **[08 Oracleからの移行とAI支援](./docs/loyalty-system-design.html#migration)**: Oracleスキーマ変換、ロット残高突合、AI例外クラスタリング、AIガードレール<br>• **[09 Lean 4形式検証とリリース計画](./docs/loyalty-system-design.html#quality)**: 5大定理の証明構成と3-Way Differential Testing |
| **[`docs/implementation-plan.html`](./docs/implementation-plan.html)**<br>*(並列サブエージェント実装計画書)* | 開発リード、コントリビュータ、AIエージェント | **契約駆動（Contract-First）による並列開発・品質ゲート設計書**<br>• **[01 並列化の設計原則](./docs/implementation-plan.html#h-strategy)**: `contracts/` を単一真実源（SSOT）とする疎結合開発<br>• **[02 サブエージェント編成と役割分担](./docs/implementation-plan.html#h-roster)**: SA-1（Lean 4）〜SA-6（CI/SecOps）の責務定義<br>• **[03 リポジトリ構造と排他的所有権マップ](./docs/implementation-plan.html#h-repo)**: コンフリクトゼロを保証するディレクトリ境界<br>• **[04 Wave別実行工程](./docs/implementation-plan.html#h-waves)** / **[05 トラック別重要実装仕様](./docs/implementation-plan.html#h-tracks)** / **[06 品質ゲート](./docs/implementation-plan.html#h-gates)** |
| **[`docs/loyalty-demo-app.html`](./docs/loyalty-demo-app.html)**<br>*(スタンドアロン3層UIプロトタイプ)* | プリセールス、プロダクトマネージャー | サーバー起動なしでブラウザ単体で3層ポータル（SaaS事業者・テナント運営・会員アプリ）と第4章の取引シナリオを体験できる単一HTMLプロトタイプ。 |
| **[`docs/loyalty-framework-quality-plan.html`](./docs/loyalty-framework-quality-plan.html)**<br>*(品質改善計画・検証証跡)* | QA、SRE、形式検証エンジニア | 10,000シードの仕様差分、実PostgreSQL上の認証・再起動・20並列競合、実ソース変異とTLCの検証。[4.3節](#43-horizondb-リリースゲート)に本番条件を記載。 |

---

### B. インターフェース契約・単一真実源（`contracts/`）

すべてのモジュール（Lean 4 / Rust / SQL / BFF / Web UI）が準拠するスキーマ・API契約です。

| ファイル | 内容 |
|---|---|
| **[`contracts/domain-schema.json`](./contracts/domain-schema.json)** | ドメインモデルのJSON Schema（`TenantIsolationMode`, `LedgerCommandRequest`, `LedgerCommandResponse`, `LotDelta`, `ReviewCase`, `WalletView` 等） |
| **[`contracts/openapi-cp-v1.yaml`](./contracts/openapi-cp-v1.yaml)** | **SaaS Control Plane API (OpenAPI 3.1)**: テナント作成・分離モード指定（`DEPLOYMENT_STAMP` デフォルト / `SHARED_RLS` 選択可）、シャード健全性、Fabric OneLake同期メトリクス |
| **[`contracts/openapi-loyalty-v1.yaml`](./contracts/openapi-loyalty-v1.yaml)** | **Loyalty Data Plane API (OpenAPI 3.1)**: ポイント獲得（`/v1/earns`）、FEFO利用（`/v1/redemptions`）、部分返品・Clawback（`/v1/returns`）、手動調整（`/v1/adjustments`）。PII・AI・QRの契約はデモのみ。 |
| **[`contracts/sql-contract.sql`](./contracts/sql-contract.sql)** | HorizonDB / PostgreSQL 17 論理テーブル・カラム・制約の標準SQL契約 |
| **[`contracts/diff-trace-protocol.json`](./contracts/diff-trace-protocol.json)** | Lean 4 オラクル・Rustエンジン・DBエンジン間で入出力と5大不変条件フラグを比較するための共通JSONトレース規約 |

---

### C. ソースコード＆インフラ構成インデックス（Codebase Index）

| ディレクトリ / 主要ファイル | 技術スタック | 役割と実装ハイライト |
|---|---|---|
| **`formal/`**<br>├ [`LoyaltySpec/State.lean`](./formal/LoyaltySpec/State.lean)<br>├ [`LoyaltySpec/Theorems.lean`](./formal/LoyaltySpec/Theorems.lean)<br>├ [`Main.lean`](./formal/Main.lean)<br>└ [`tla/OutboxWorkerLease.tla`](./formal/tla/OutboxWorkerLease.tla) | **Lean 4** (`v4.15.0+`) / **TLA+** | **形式仕様・機械証明・実行可能オラクル・TLA+分散仕様**<br>• FEFO消費、LIFO部分返還、期限後即時失効相殺、Clawback負債計上、冪等キー衝突拒否の純粋関数仕様と定理証明（`sorry` ゼロ）<br>• `--version` / `--batch-jsonl` 対応の `loyalty-oracle` 実行バイナリと、Transactional Outbox / Worker Lease の TLA+ 形式仕様 |
| **`crates/`**<br>├ [`loyalty-core/`](./crates/loyalty-core/src/lib.rs)<br>├ [`loyalty-api/`](./crates/loyalty-api/src/lib.rs)<br>├ [`loyalty-api/src/repository/`](./crates/loyalty-api/src/repository/mod.rs)<br>└ [`loyalty-worker/`](./crates/loyalty-worker/src/relay.rs) | **Rust** (`Edition 2021`, `Axum 0.8`, `Tokio`, `tokio-postgres`) | `loyalty-core`: 台帳モデルと `core-oracle` CLI。`loyalty-api`: 署名済みテナント認可、実PostgreSQLのRLS、冪等処理、台帳・Outbox永続化。`loyalty-worker`: PostgreSQL上でリースを取り、HTTPSで配送するOutboxリレー。 |
| **`db/`**<br>├ [`migrations/001_ledger.sql`](./db/migrations/001_ledger.sql)<br>├ [`migrations/002_partitions.sql`](./db/migrations/002_partitions.sql)<br>├ [`migrations/003_rls.sql`](./db/migrations/003_rls.sql)<br>├ [`migrations/004_pii_anon.sql`](./db/migrations/004_pii_anon.sql)<br>├ [`migrations/005_pg_trace_oracle.sql`](./db/migrations/005_pg_trace_oracle.sql)<br>└ [`tests/01_pgtap_rls_and_partitions.sql`](./db/tests/01_pgtap_rls_and_partitions.sql) | **PostgreSQL 17 / HorizonDB SQL** | **データベーススキーマ・パーティション・RLS・動的マスキング・実PL/pgSQL台帳オラクル**<br>• `001`: 追記型台帳（更新・削除禁止トリガー、非負CHECK制約、Sub-wallet 16スロット）<br>• `002`: `wallet_id` 128ハッシュパーティション × 月次レンジパーティション<br>• `003`: `SharedRls` テナント向け `FORCE ROW LEVEL SECURITY` ポリシー<br>• `004`: `member_pii` 分離と `PostgreSQL Anonymizer (anon)` マスキングルール<br>• `005`: 実PostgreSQL 17上で動作するPL/pgSQL台帳実行・差分トレース評価関数（`loyalty.exec_single_command_pg`, `loyalty.eval_trace_pg`） |
| **`web/`**<br>├ [`bff/server.mjs`](./web/bff/server.mjs) & [`bff/demo-server.mjs`](./web/bff/demo-server.mjs)<br>├ [`control-plane/`](./web/control-plane/index.html)<br>├ [`tenant-admin/`](./web/tenant-admin/index.html)<br>├ [`member-app/`](./web/member-app/index.html)<br>└ [`e2e/run_e2e_tests.mjs`](./web/e2e/run_e2e_tests.mjs) | **Node.js (ESM) / Vanilla JS / HTML5 / SVG** | **3層マルチテナントWebポータル＆Fail-Fast本番BFF / 分離デモサーバー**<br>• `bff/server.mjs`: 本番用Fail-Fastプロキシ（Rust APIへの接続必須、障害時は `502`/`504` を返し代替台帳へ一切書き込まない）<br>• `bff/demo-server.mjs`: スタンドアロンUI評価・デモ専用のインメモリサーバー<br>• `member-app/`: ISO/IEC 18004 Version 4-L 2次元QRコードSVGエンコーダ＋Code-128 1次元バーコードSVG、Apple-inspired 5タブスマホUI、POS/EC取引シミュレータ |
| **`infra/`**<br>├ [`main.bicep`](./infra/main.bicep) & [`bicep/`](./infra/bicep/main.bicep)<br>├ [`ai/005_ai_diskann.sql`](./infra/ai/005_ai_diskann.sql)<br>└ [`fabric/onelake-rls.sql`](./infra/fabric/onelake-rls.sql) | **Azure Bicep / `azd` / SQL** | **クラウドインフラ（IaC）・AI ベクトル検索・Microsoft Fabric連携**<br>• Azure Container Apps + HorizonDB + Key Vault + Application Insights の `azd` 構成<br>• `DeploymentStamp`（専用RG/Cluster）と `SharedRls` のBicepモジュール<br>• `pg_diskann` ベクトルインデックス定義と Fabric OneLake 引当金分析ビュー |
| **`migration/oracle/`**<br>├ [`PKG_POINT_CALC.sql`](./migration/oracle/PKG_POINT_CALC.sql)<br>├ [`extract_plsql_rules.py`](./migration/oracle/extract_plsql_rules.py)<br>├ [`reconcile_lots.sql`](./migration/oracle/reconcile_lots.sql)<br>└ [`ai_exception_clustering.py`](./migration/oracle/ai_exception_clustering.py) | **PL/SQL / Python / SQL** | **Oracle Database からの段階的移行・残高検証ツール群**<br>• レガシーOracle PL/SQLパッケージからのルール抽出、履歴リプレイによるロット生成、会員・有効期限別残高の完全一致突合クエリ、不一致例外のAIクラスタリング |
| **`tests/`**<br>├ [`diff-harness/run_diff_10k.py`](./tests/diff-harness/run_diff_10k.py)<br>├ [`property/run_property_and_mutation_suite.py`](./tests/property/run_property_and_mutation_suite.py)<br>├ [`penetration/run_penetration_suite.py`](./tests/penetration/run_penetration_suite.py)<br>└ [`load/run_concurrency_stress.py`](./tests/load/run_concurrency_stress.py) | **Python** | **実3方向差分検証・Property/Mutation/TLA+検査・ペネトレーション・高並列負荷テスト**<br>• 実Lean 4バイナリ × 実Rustバイナリ × 実PostgreSQL 17 の10,000シード完全一致検証（`--no-fallback`）<br>• 境界値Property検査・ドメイン変異100% Kill検証（`counterexamples.json`）・TLA+有限状態モデル検査<br>• クロステナントRLS突破・PII漏洩・職務分掌バイパス・冪等キー改ざん防止の侵入テスト |

---

## 4. クイックスタート（ローカル起動・検証・Azureデプロイ）

### 4.1 3層Webポータル＆APIのローカル起動（Node.js 20+ / Rust）

本番モードは、マイグレーション適用済みの PostgreSQL 17 とトークン発行元が必須です。`PG_DSN`（または `DATABASE_URL`）は Unix ソケットまたは `sslmode=require` の TCP 接続を指定します。DBログインには `loyalty_app_role` への `SET ROLE` 権限のみを付与し、DBオーナーやスーパーユーザーは使用しません。

```bash
# 新規DBに管理用接続 PG_ADMIN_DSN で適用
(
  set -e
  for migration in db/migrations/*.sql; do
    psql "$PG_ADMIN_DSN" -X -v ON_ERROR_STOP=1 -f "$migration"
  done
)

# 本番モード: PG_DSN、LOYALTY_AUTH_HS256_KEY、LOYALTY_AUTH_ISSUER、
# LOYALTY_AUTH_AUDIENCE、TENANT_ID を事前に設定
LOYALTY_API_BIND=127.0.0.1:8081 cargo run --locked -p loyalty-api
# 別ターミナルで本番BFFを起動
RUST_API_URL=http://127.0.0.1:8081 node web/bff/server.mjs

# デモのみ: 上記とは別に起動。DB・発行元は不要
PORT=8080 node web/bff/demo-server.mjs
```

既定の `ISOLATION_MODE=DeploymentStamp` は設定した `TENANT_ID` に固定されます。`SharedRls` は署名済み `tenant_id` を利用し、`X-Tenant-Id` は省略可能です。不一致は拒否されます。トークンは HS256 で署名し、`iss`、`aud`、`exp`、`sub`、`tenant_id`、`roles` を含めます。署名鍵は32バイト以上で、発行元とAPIにのみ配布します。`loyalty.read` は読取、`loyalty.write` は取引、`loyalty.adjust` は署名済みの別担当者承認付き調整、`loyalty.review` は審査決裁用です。書き込み結果が不明な場合は同一 `Idempotency-Key` と同一ペイロードで再送します。保持期限切れのレシートはエラーになり、再実行されません。旧マイグレーションで欠けている台帳・Outboxは自動補完されません。既存DBは移行前に原本と照合してください。

デモサーバーのポータルには以下のURLでアクセスできます（サンプルUIは本番JWTを発行しません）。
- **ポータルランチャー**: `http://127.0.0.1:8080/`
- **① SaaS事業者ポータル（Control Plane）**: `http://127.0.0.1:8080/control-plane/`
- **② テナント運営ポータル（Tenant Admin）**: `http://127.0.0.1:8080/tenant-admin/`
- **③ 会員向けWebアプリ＆POS/ECシミュレータ（Member App）**: `http://127.0.0.1:8080/member-app/`

### 4.2 自動テスト・形式証明・実3方向差分検証の実行

```bash
# 1. BFF本番Fail-Fast障害注入（502/504/409）＆ デモ分離E2Eテストスイート
node web/e2e/run_e2e_tests.mjs

# 2. Rust単体・DB統合、実HTTPでの再起動確認（使い捨ての PostgreSQL 17 を使用）
# SQLマイグレーションと db/seed/seed_tenants_and_members.sql を適用しておく
TEST_DATABASE_URL="$PG_ADMIN_DSN" cargo test --locked --workspace
cargo build --release --locked --workspace
# 使い捨てDBの PG_DSN はAPI用、OUTBOX_WORKER_DSN は専用リレー用のログインを指定
LEDGER_E2E_API_BINARY=./target/release/loyalty-api LEDGER_E2E_PG_DSN="$PG_DSN" \
  OUTBOX_E2E_WORKER_BINARY=./target/release/loyalty-worker OUTBOX_E2E_PG_DSN="$OUTBOX_WORKER_DSN" \
  node web/e2e/run_e2e_tests.mjs

# 3. Lean 4 の証明と本番実装の適合検証（要 Lean 4 / elan、Cargo、Node.js 22、OpenSSL CLI）
# 使い捨てDB専用。合成データを書き込み、照合用の別DBを作成するため管理者権限が必要。
# 4.3節の検証用Oracleを起動し、LOYALTY_LEGACY_ORACLE_DSN と LOYALTY_LEGACY_ORACLE_PASSWORD を設定する。
# 未カバーの仕様があれば不合格。進捗確認だけなら --report-only を追加する。
PROOF_DIR="$(mktemp -d)"
python3 -m venv "$PROOF_DIR/python"
"$PROOF_DIR/python/bin/python" -m pip install -r tests/staging-receiver/requirements.txt
npm install --prefix "$PROOF_DIR/azurite" --ignore-scripts --no-audit --no-fund azurite@3.35.0
(cd formal && lake build >&2 && lake env lean LoyaltySpec/ReleaseProofs.lean) > "$PROOF_DIR/lean-proofs.json"
PATH="$PROOF_DIR/azurite/node_modules/.bin:$PATH" \
  "$PROOF_DIR/python/bin/python" tests/property/check_release_conformance.py --pg-dsn "$PG_ADMIN_DSN" \
  --proofs "$PROOF_DIR/lean-proofs.json" --evidence-out "$PROOF_DIR/lean-release-conformance.json"

# 4. モデル差分（Lean CLI × Rust CLI × PostgreSQL SQL関数、本番HTTPとは別）
# すべてのマイグレーションを適用してから、setup_trace_oracle.sql を使い捨ての検証用DBでのみ適用
# 差分ハーネスはマイグレーションを自動適用しない
psql "$PG_ADMIN_DSN" -X -v ON_ERROR_STOP=1 -f db/tests/setup_trace_oracle.sql
python3 tests/diff-harness/run_diff_10k.py --seeds 10000 --no-fallback --pg-dsn "$PG_ADMIN_DSN"

# 5. 境界値、実Rustソース変異、TLCによる有限状態の安全性検査（JARはCIと同じもの）
python3 tests/property/run_property_and_mutation_suite.py --pg-dsn "$PG_ADMIN_DSN" --tlc-jar "$TLC_JAR"

# 6. PostgreSQLサーバー側に pgTAP をインストールした上で実行
python3 db/tests/verify_db_contracts.py --require-postgresql --pg-dsn "$PG_ADMIN_DSN"
```

### 4.3 HorizonDB リリースゲート

`azure.yaml` は[隔離ステージング](infra/staging/README.md)専用です。旧Bicepの定期JobはHTTPSリレーを起動する構成ではなく、本番用として使わないでください。本番には承認済みのデプロイ定義、継続稼働するリレー、DB接続、トークン発行元・鍵、テナント設定、Outbox受信先が必要です。ローカル検証だけではリリースできません。

**必須のソースゲート (`Lean release gate`):** 公開・昇格する候補のコミット SHA そのものに対して、[CI](.github/workflows/ci.yml) の `main` への push または `main` 上の手動実行が成功していることを確認し、合格した実行回の `lean-release-conformance-attempt-<番号>` 証跡を保存します。PRや開発ブランチの実行、ローカルの合格では代用できません。[`main` の保護手順](infra/staging/README.md#required-github-branch-protection)に従い、GitHub Actionsの必須チェックと **Require a pull request before merging** を管理者も含めて強制し、バイパスを許可しないでください。承認は任意で、無効の場合もPRポリシーの承認数は明示的に `0` とします。承認が必須の場合は、新しいコミットで古い承認を取り消してください。ソースゲートはこの保護と、候補SHAが `main` の現在の先端またはその祖先であることを確認できない場合、合格証跡を発行しません。本番公開ワークフローを追加する場合はこのCIを `workflow_call` で同じSHAに対して実行し、公開ジョブをその成功に依存させます。現在は本番公開ワークフローはありません。

[Lean検査](formal/LoyaltySpec/ReleaseProofs.lean)は必須定理と推移的公理依存を検査し、`propext`・`Classical.choice`・`Quot.sound` 以外（`sorryAx` を含む）を拒否します。[適合検証](tests/property/check_release_conformance.py)は各定理を境界ケースに対応付け、実Lean・リリースビルドのRustコア・PostgreSQL 17の本番 `loyalty.post_wallet_command`（アプリロール）の結果とDBの台帳・Outbox等を照合します。証明、対応ケース、実装結果のいずれかが欠ければ不合格です。10,000シードの厳密差分、変異・TLC、実pgTAP、実HTTP/BFF統合も必須です。Leanが証明するのは仕様上の命題であり、実装や実クラウドの等価性を証明するものではありません。

台帳以外も、本番BFFの上流ルーティング・障害応答、実キャンペーン残高、コミットと重なる本番APIのウォレット参照、JWT・テナント認可、HTTPSリレーのリース・配送確認とパーティション保持をLeanモデルと照合します。キャンペーンのシャード計算とJWTの暗号検証はモデルの前提であり、Leanで証明したものではありません。

台帳投稿の原子性は別のDB接続から確認します。正常コミットでは残高・ロット・取引・審査・Outboxがそろい、明示的なロールバックやOutboxの書き込み失敗では未コミットの変更が見えないことを確認します。

同じウォレットへの同時投稿は、2本のDB接続で実際にロック待ちを発生させ、確定順に付与・消費を計算するLeanモデルと、残高・連番・確定した台帳の一致を確認します。

固定幅の境界は本番SQLとAPIで確認し、`BIGINT` 範囲を超える投稿のロールバックも検証します。期限切れロットへの返還は、上限付き失効処理で残っていた未処理ポイントを消さず、次回の失効処理に引き継ぎます。

取引IDと冪等キーは必須です。投稿前のロット検査は、空・省略時も実行時と同じロットIDを使います。旧候補のDBでは本番切替前に更新済みの005・006を順に再適用し、過去の空IDに由来する重複参照やレシートを台帳と突合してください。再適用は既存データを自動修復しません。007適用後に002だけを再適用するとOutboxの保持保護が上書きされるため、行わないでください。

履歴再生の適合検査は、検証用DBの復旧点から記録済みの業務時刻で再投稿し、Leanと台帳・ロット・Outbox・冪等記録を照合します。現在時刻では期限切れになる消費と、破損・並べ替えられたジャーナルの拒否も検証します。論理復旧点を使うこの検査は、実環境でのWAL復旧やRPO/RTOの測定を代替しません。

マイグレーション008は台帳・リレーとPII保管庫の権限を分離します。サポート用ビューは事前にマスクされた表示値を使い、ブラインドインデックスを常に伏せます。原本へのアクセスと消去は監査ロールに限定します。証明は権限とSQL投影が対象で、暗号方式や入力時のマスキング品質は対象外です。

マイグレーション009は子パーティションへの直接権限を取り除きます。本番DBは切替前に009まで適用してください。以降は管理ロールで `loyalty.provision_ledger_partition` を使って期間開始前に作成します。手動で `ATTACH PARTITION` する場合は同一トランザクション内で、対象と全子孫に `loyalty.restrict_ledger_partition_access` を適用します。親のRLSとOutboxリレーの運用は変わりません。

調整APIは、従来の実行者JWTとは別に、`loyalty.adjust.approve` 権限を持つ別の主体の承認JWTを `X-Adjustment-Approval` で要求します。承認は同一テナント、実行者、調整内容全体に束縛され、有効期間は最大300秒です。一方のトークンだけでは投稿できません。既存の発行元は[API契約](contracts/openapi-loyalty-v1.yaml)に従って承認トークンを発行する必要があります。デモ管理画面の起案者・承認者ID入力は、本番用の承認取得フローではありません。

受信側の適合検査はステージング受信機とディスク永続化Azuriteを使用し、再起動後の最初の受領時刻の保持と、保存障害時に2xxを返さないことを確認します。本番Azure Tableの可用性や永続性は別途ステージングで確認します。

Oracle移行ルールの適合検査は、保存済みPL/SQLを実Oracleで実行し、二段階切り捨て、既存の付与記録の保持、月末最終有効日から翌月1日00:00 JSTへの変換をLeanと実PostgreSQLの移行処理に照合します。CIはダイジェストで固定したOracle Free Liteをポート非公開の内部ネットワークで起動し、Oracleなしではゲートを通しません。

ローカルでは承認済みの使い捨てOracle 19c/23.x PDBに、`CREATE SESSION` と `CREATE PROCEDURE` のみを持つ空の `LEGACY_LOYALTY` ユーザーを用意します。SQL*Plus（または `LOYALTY_LEGACY_ORACLE_SQLPLUS` で指定した実行ファイル）、`LOYALTY_LEGACY_ORACLE_DSN`（`//127.0.0.1:ポート/サービス名`）、`LOYALTY_LEGACY_ORACLE_PASSWORD` を設定してから適合検査を実行してください。移行ルールだけを検証する場合は `python3 tests/property/legacy_rule_release_conformance.py --pg-dsn "$PG_ADMIN_DSN"` を使用できます。

**Lean対象仕様のカバー率は100%必須です。** 分母は[本番仕様の検証項目一覧](formal/release-obligations.json)です。Leanで命題化できる規則は、モデルや検証手段が未実装でも分母に残します。基準の30項目が一覧から欠落した場合もゲートは失敗し、新規項目は分母に加算されます。各項目はカーネル検査済みの定理と、本番実装に対する対応ケースの両方が通った場合のみ分子に含めます。未カバー項目は証跡の `framework_coverage.uncovered` に記録され、`Lean release gate` は不合格になります。仕様や実装の変更時は一覧と対応証跡を同時にレビューしてください。実環境の性能、外部サービスの稼働、運用承認はこの割合の対象外ですが、別途リリース判定に必要です。

**台帳コマンドの適合率も100%必須です。** 実DBの `post_wallet_command` のディスパッチ、台帳のトランザクション種別制約、Leanの `Command` コンストラクタを照合します。各種別を対応する定理の境界ケースで新規に成功させ、結果とDBの副作用の一致を確認します。証跡の `command_coverage` はこの検査の内訳であり、フレームワーク全体の割合や全入力のSQL等価証明ではありません。

**Outboxリレー:** マイグレーション007適用後、専用のDBログインに `loyalty_outbox_role` への `SET ROLE` 権限だけを付与します。ワーカー用 `PG_DSN`、`OUTBOX_DELIVERY_URL`（HTTPS）、`OUTBOX_DELIVERY_TOKEN`（受信先のBearerトークン）を設定し、`LOYALTY_WORKER_MODE=outbox cargo run --release --locked -p loyalty-worker` で常駐させます。社内CAを使用する受信先には `OUTBOX_DELIVERY_CA_FILE` で信頼するCAのPEMファイルを指定できます。TLSのホスト名検証は有効のままです。`ISOLATION_MODE=DeploymentStamp`（既定）では `TENANT_ID` が必須です。`SharedRls` ではテナントを順に巡回するため、受信先は全対象テナントを扱う権限が必要です。インメモリ版は `LOYALTY_WORKER_MODE=demo` でのみ起動します。

受信先には `tenant_id`、`event_id`、`wallet_id`、`wallet_seq`、`event_type`、`payload` をJSONで送ります。受信先は `Idempotency-Key` を永続的に重複排除し、記録できた場合にのみ2xxを返す必要があります。タイムアウトや非2xxは、30秒のリース失効後に同じキーで再送されます。到達順は保証しません。順序が必要な受信先は `wallet_seq` で並べ替え、欠番を照合してください。60秒のゲートは受信先の2xxまでを計測し、その後の処理は保証しません。

```bash
# 100万ウォレットをシード済みの専用検証環境で実施
# LEDGER_BASE_URL、LEDGER_BEARER_TOKEN を設定。呼び出しは実データを書き込む
LOAD_RUN_ID=release-001-hot k6 run tests/load/k6_hot_wallet_20x.js
LOAD_RUN_ID=release-001 LOAD_EXTERNAL_FIXTURE=1 LOAD_FIXTURE_ID="$FRESH_FIXTURE_ID" \
  k6 run tests/load/k6_stamp_300tps.js
# SQL側のOutbox件数と配送確認時刻を検証（受信側証跡とは別）
psql "$PG_DSN" -X -v tenant_id="$LOAD_TENANT_ID" -v load_run_id=release-001 \
  -v expected_writes=270000 -f tests/load/verify_outbox_slo.sql
```

正式負荷試験では、300 cmd/s × 900秒で新規コミット270,000件・欠落0件、p95/p99はEarn 80/150 ms、Redeem 120/220 ms、残高照会25/50 ms以下が必要です。OutboxゲートではSQL側の確認に加え、全イベントを受信側の永続証跡と突合します。欠落、60秒超の到達または配送確認、古い未送信は不合格です。[専用ステージングでの負荷・配送検証手順](tests/load/README.md)を参照してください。

マイグレーション007は台帳スキーマの所有者で適用してください。全テナントの配送ルーティングとパーティション保持確認に必要な読み取りはこの所有者に限定し、API・配送ログインには所有権を与えません。SQLiteシミュレーションは性能証跡に使いません。[ローカルPITR演習](tests/load/README.md#local-physical-pitr-rehearsal)で実PostgreSQLのWAL復元・再送・受信側の重複排除を確認できます。本番受信先への配送、HorizonDBのPITR復旧後の再送・照合、Oracle原本とのロット残高突合は、対象環境で別途検証が必要です。

**リリース判定:** 同じソースリビジョンと公開OCIダイジェストに紐づくスキャン・性能・配送証跡を保存してください。[イメージゲート](infra/staging/README.md#deployment-order)はソース証跡と6イメージの公開ダイジェストを照合し、High/Criticalが残る場合は自動合格を出しません。検出事項を解消するか、別途正式な例外承認を得てください。[HorizonDBの復旧演習](tests/load/README.md#same-region-horizondb-staging-pitr-drill)では信頼できる取引ジャーナルを使用し、期限をまたぐ取引を当時の業務時刻で再現し、残高・台帳・受信証跡を突合して承認済みのRPO/RTO基準と照合します。Oracle移行時は承認済み最終SCNと業務ID対応表を使用し、[切替前照合](migration/oracle/README.md)に合格してから切替を判断します。証跡の欠落、未承認の例外、本番構成・受信先・切替の未承認は、いずれもリリース不可です。

---

## 5. ライセンス（License）

本プロジェクトは **[MIT License](./LICENSE)** の下で公開されています。商用SaaS構築・自社システムへの組み込み・改変・再配布を含め、自由にご利用いただけます。
