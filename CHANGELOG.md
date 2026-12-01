# Changelog

このファイルには、Mail Sentinel Dockerの主な変更内容を記録します。

バージョン番号は[Semantic Versioning](https://semver.org/)に準拠します。`0.x`は開発初期段階を表し、設定形式や動作が将来のリリースで変更される可能性があります。

## [Unreleased]

今後の変更はここに記録します。

## [0.1.9] - 2026-12-01

### 追加

- 信頼済みの受信境界が付与した `Authentication-Results` を使い、SPF・DMARCの結果をアカウント単位で迷惑メール判定に反映する任意設定を追加（#31）。両方が明示的に `fail` の場合はJunk移動の対象とし、片方だけが `fail` の場合は設定した点数を加える。認証結果の採用理由と最終判定をログに記録
- Fromヘッダー・件名・本文に含まれるUnicodeの方向上書き文字や一部の不可視文字を検出するSpamAssassinルールを追加（#27）
- 本番で使っていた、特定の送信元ドメインに6点を加算する暫定SpamAssassinルールを取り込み（#31）

### 依存関係の更新

- ローカル統合テスト用Roundcubeを `1.7.5-apache` から `1.7.7-apache` へ更新（#30）

### バージョンアップ時の注意

- workerとSpamAssassinのイメージを再ビルドし、コンテナを再作成してください。
- SPF・DMARC結果の利用は既定で無効です。有効化する場合は、対象フォルダーへのすべての配送・書き込み経路とIMAPのTLS証明書検証を確認し、[ユーザーガイド](docs/user-guide.md#46-受信時のspfdmarc結果を使う)に沿って対象アカウントを設定してください。
- 既存のローカル統合テスト環境では、[Roundcubeの更新手順](docs/greenmail-test.md#roundcubeとphpの更新確認)に沿ってイメージを取得し、コンテナを再作成してください。

## [0.1.8] - 2026-11-02

### 更新

- ローカル統合テスト用GreenMailを`2.1.14`から`2.1.15`へ更新（#24）。通常運用のworker・spamassassinには影響しない

## [0.1.7] - 2026-10-22

### セキュリティ

- テスト用Roundcubeを`1.7.4-apache`から`1.7.5-apache`へ更新（#22）。取得したarm64イメージで、CVE-2026-109618 / CVE-2026-109619の修正版であるPHP 8.4.27を確認
- 既存のテスト環境ではRoundcubeイメージをpullし、コンテナを再作成する。通常運用のworker・spamassassinには影響しない

## [0.1.6] - 2026-10-22

サイズ超過メールによる検査停滞を防ぎ、未検査メールの手動対応を支援するメンテナンスリリースです（#23）。

### 修正

- 本文取得前に`RFC822.SIZE`でサイズを確認し、サイズ超過メールの本文全取得を回避。部分取得と実サイズ確認も追加
- 保留状態、再試行時刻、巡回位置をアカウント別SQLiteへ保存し、失敗メールが処理枠を占有して後続の検査・学習を止める問題を修正
- IMAPキーワード方式とローカルDB方式の両方に対応し、再起動後も巡回を継続。DRY_RUNと本運用の保留・巡回状態を分離
- adminの状態DB初期化失敗を例外処理の対象とし、権限確認に必要な情報を構造化ログで通知

### 追加

- サイズ超過で未検査となったINBOXメールを手動確認用フォルダーへ移動する任意設定`IMAP_MANUAL_REVIEW`。未指定・空文字列の場合はINBOXで保留し、後続メールの検査を継続
- サイズ超過による未検査理由、UID、サイズ、検査上限、移動先・移動結果のログ。未検査メールには処理済みフラグを付与しない
- サイズ境界、FETCH応答形式、両処理済み方式、再起動、再試行、学習再開、DRY_RUNの回帰テストと、GreenMailを使った保留・退避の統合テスト

### ドキュメント

- 設定例とユーザーガイドに、手動確認フォルダー、保留・再評価、ログの確認方法を追加
- 運用Runbookに、アカウント名と追加Compose設定の指定方法、状態DBの所有者・権限の復旧手順を追記
- GreenMailによるサイズ超過メールの統合テスト手順を追加

### バージョンアップ時の注意

- workerとadminのイメージを再ビルドしてください。状態DBへ追加テーブルを作成するため、更新前に状態をバックアップしてください。既存の処理済み記録は維持します。
- 手動確認フォルダーを利用する場合は、アカウント設定へ`IMAP_MANUAL_REVIEW`を追加してください。移動対象はサイズ超過のINBOXメールのみで、通信・採点などの一時エラーや学習フォルダーのメールは移動しません。
- 移動には既存の安全な移動方式を使用します。フォルダー自動作成には`CREATE_MISSING_FOLDERS=true`が必要です。DRY_RUNでは作成・移動を行いません。
- 移動先未指定の保留メールは、検査上限の変更や移動先の設定後に検索対象期間内で再評価します。既に移動済みのメールを再検査する場合は、上限変更後にINBOXへ戻してください。

## [0.1.5] - 2026-10-20

IMAP接続の証明書検証と、導入・更新時の確認手順を整備したメンテナンスリリースです。

### 修正

- workerとadminのIMAP接続を共通化し、IMAPS・STARTTLSの両方でサーバー証明書の信頼性、有効期限、接続先ホスト名を検証（#21）
- TLS検証やSTARTTLSに失敗した場合は、認証情報を送信せず接続を中止。平文への自動切り替えは行わない

### 追加

- 標準の信頼済みCAへ独自CAのPEM証明書を追加する任意設定`IMAP_CA_FILE`
- worker・adminのTLS回帰テスト。未信頼・期限切れ・ホスト名不一致の証明書、独自CA、STARTTLS拒否、XOAUTH2、CA設定異常、明示的な平文テスト接続を確認

### ドキュメント

- クイックスタート、ユーザーガイド、運用Runbookに証明書検証、独自CAの設定、接続エラーの切り分け、更新・再診断手順を追記
- README、PoC手順、設計書、テスト手順を実装と整合

### バージョンアップ時の注意

- workerとadminのイメージを再ビルドし、通常運用と同じCompose上書きファイルを指定して起動前診断を実行してください。既存のサーバーでも証明書に不備がある場合は接続を拒否します。
- IMAPS／993番を使用するアカウントは`IMAP_TLS_MODE=implicit`のまま利用できます。今回の修正を適用するためにSTARTTLSへ変更する必要はありません。
- 公的CAの正常な証明書を使用する場合、通常は設定追加不要です。独自CAを使用する場合は、正しいCA証明書をworkerとadminへ読み取り専用でマウントし、対象アカウントへ`IMAP_CA_FILE`を設定してください。
- 証明書の期限切れ、ホスト名不一致、チェーン不備はサーバー設定や接続先を修正してください。検証の無効化や平文接続への変更で回避しないでください。詳細は[運用Runbook](docs/operations-runbook.md#imapのtls接続と証明書エラー)を参照してください。

## [0.1.4] - 2026-09-29

### 依存関係の更新

- ローカル統合テスト環境のGreenMailイメージを`2.1.13`から`2.1.14`へ更新（#19）

### ドキュメント

- コントリビューションガイドに公開コミュニケーションを原則として日本語で記載する方針を追加

### バージョンアップ時の注意

- 本番用worker・SpamAssassinの変更はありません。テスト環境でGreenMailを使用している場合は、更新先イメージを取得してGreenMailコンテナを再作成してください。

## [0.1.3] - 2026-09-13

### 依存関係の更新

- ローカル統合テスト環境のRoundcubeイメージを`1.7.3-apache`から`1.7.4-apache`へ更新（#17）

### バージョンアップ時の注意

- 本番用worker・SpamAssassinの変更はありません。テスト環境でRoundcubeを使用している場合は、更新先イメージを取得してRoundcubeコンテナを再作成してください。

## [0.1.2] - 2026-09-01

### 依存関係の更新

- ローカル統合テスト環境のGreenMailイメージを`2.1.12`から`2.1.13`へ更新（#16）

### バージョンアップ時の注意

- 本番用worker・SpamAssassinの変更はありません。テスト環境でGreenMailを使用している場合は、更新先イメージを取得してGreenMailコンテナを再作成してください。

## [0.1.1] - 2026-08-25

Mail Sentinel Dockerの安全なIMAP移動方式、更新通知、導入ドキュメントを強化したメンテナンスリリースです。

### 追加

- GitHub Releasesの最新安定版を定期確認し、更新可能なリリースを既存Webhookへ1回通知する仕組みを追加
- 稼働バージョンを起動ログ、永続状態、監査イベントへ記録し、障害調査時に確認できるよう改善
- `MOVE`非対応かつ`UIDPLUS`とユーザー定義キーワードを利用できるIMAPサーバー向けに、明示的な`IMAP_MOVE_FALLBACK=auto`で有効になる再開可能な`COPY`＋`UID EXPUNGE`フォールバックを追加
- 移動方式を起動前診断へ追加し、安全な方式がない本運用では起動を停止

### 改善

- 設定したJunkフォルダーをSpecial-Use自動検出より優先し、プロバイダー固有フォルダーを確実に選択
- メール件名、送信者、実フォルダー名、接続先を運用ログへ出さないよう移動関連ログを匿名化
- Gmailアプリパスワードの取得・設定手順をユーザーガイドへ追加
- 最短導入手順をまとめたクイックスタートとGitHub DiscussionsのQ&Aフォームを追加
- 脆弱性の非公開報告先、対応方針、サポート対象を定めたセキュリティポリシーを追加

### バージョンアップ時の注意

- イメージを再ビルドし、workerを再作成してから起動前診断を実行してください。
- `COPY`＋`UID EXPUNGE`フォールバックは自動では有効になりません。必要なアカウントだけ`IMAP_MOVE_FALLBACK=auto`を明示してください。
- 更新通知を使用する場合は汎用Webhookを設定し、`NOTIFICATION_UPDATE_ENABLED=true`を指定してください。

## [0.1.0] - 2026-08-23

Mail Sentinel Dockerの最初のPoCリリースです。既存のメール配送経路を変更せず、IMAPメールボックスをSpamAssassinで検査して迷惑メールをJunkフォルダーへ移動します。

### 主な機能

- 単一または複数のIMAPアカウントを定期監視
- SpamAssassinによるメールの採点とスパム判定
- スパムメールをJunkフォルダーへ移動
- 正常メールをINBOXに保持し、処理済み状態を記録
- IMAPキーワード非対応環境向けのSQLiteフォールバック
- `Learn-Ham`と`Learn-Spam`フォルダーによるフィードバック学習
- 既存メールを使ったBayes初期学習
- 既存INBOXを対象とする確認付き初期スキャン
- IMAP Special-Use、Modified UTF-7、`UTF8=ACCEPT`への互換対応
- パスワード、アプリパスワード、事前取得済みアクセストークンによるXOAUTH2認証
- 起動前診断とメールボックスを変更しないドライラン
- アカウント別プロセス、状態、ロック、再試行の分離
- JSON形式の運用ログ、障害通知、状態確認用管理コマンド
- SpamAssassinルールとBayesデータを含む永続データのバックアップ、検証、復元
- GreenMailとRoundcubeを利用したローカル統合テスト環境
- Docker Composeによるコンテナの構築、起動、永続化

### セキュリティと安全性

- IMAP認証情報をDocker Secretとして読み込み
- 通常コンテナを非root、読み取り専用ファイルシステム、Capability破棄、`no-new-privileges`で実行
- SpamAssassinサービスをホストへ直接公開しない構成
- ログ、通知、監査記録からメール本文、認証情報、完全なアカウント名を除外
- 初回導入向けの`DRY_RUN=true`初期設定
- メールを自動削除せず、判定不能または処理失敗時はINBOXへ残して再試行
- Secret scanningとDependabotの利用を想定した公開リポジトリ設定

### 既知の制約

- 本リリースはPoCであり、本番利用前のバックアップと環境ごとの検証が必要
- OAuth 2.0アクセストークンの取得、自動更新、再認可は未実装
- XOAUTH2では外部で事前取得したアクセストークンが必要
- Web管理画面は未実装
- メールの自動削除には未対応
- フィッシングやUnicode難読化メールに対する追加ルールは今後強化予定
- 複数利用者または組織を収容する場合のBayesデータ分離は未実装
- IMAPサーバーごとの仕様差について、導入先で互換性確認が必要

### 導入時の注意

実メールボックスへ接続する前にバックアップを取得し、最初は必ず`DRY_RUN=true`で起動してください。起動前診断、Junkフォルダー名、判定ログを確認した後に通常運転へ切り替えてください。

詳細な導入方法は[README](README.md)と[ユーザーガイド](docs/user-guide.md)を参照してください。

[Unreleased]: https://github.com/Shimahukuro/mail-sentinel-docker/compare/v0.1.9...HEAD
[0.1.9]: https://github.com/Shimahukuro/mail-sentinel-docker/compare/6b37ed757291bd86b7798a2a490f617cb645f9f9...v0.1.9
[0.1.8]: https://github.com/Shimahukuro/mail-sentinel-docker/compare/v0.1.7...6b37ed757291bd86b7798a2a490f617cb645f9f9
[0.1.7]: https://github.com/Shimahukuro/mail-sentinel-docker/compare/v0.1.6...v0.1.7
[0.1.6]: https://github.com/Shimahukuro/mail-sentinel-docker/compare/v0.1.5...v0.1.6
[0.1.5]: https://github.com/Shimahukuro/mail-sentinel-docker/compare/v0.1.4...v0.1.5
[0.1.4]: https://github.com/Shimahukuro/mail-sentinel-docker/compare/v0.1.3...v0.1.4
[0.1.3]: https://github.com/Shimahukuro/mail-sentinel-docker/compare/v0.1.2...v0.1.3
[0.1.2]: https://github.com/Shimahukuro/mail-sentinel-docker/compare/v0.1.1...v0.1.2
[0.1.1]: https://github.com/Shimahukuro/mail-sentinel-docker/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/Shimahukuro/mail-sentinel-docker/releases/tag/v0.1.0
