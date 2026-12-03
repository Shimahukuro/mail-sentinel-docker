# SpamAssassin 標準ルールの更新と切戻し

既存の Linux 運用では `mail-sentinel-update-rules.timer` が毎日 04:00 JST に `mail-sentinel-update-rules.service` を起動する。オンデマンドの更新も同じサービスを起動する。

```sh
systemctl start mail-sentinel-update-rules.service
journalctl -u mail-sentinel-update-rules.service -n 80
```

サービスはプロジェクトを `WorkingDirectory` とし、既存の `ExecStart` で `/run/lock/mail-sentinel-backup.lock` を最大 300 秒待ってから `/usr/local/sbin/mail-sentinel-update-rules` を実行する。`TimeoutStartSec=30min` を維持する。ラッパーの取得・検査・交換は最大 900 秒、`spamd` の終了猶予は最大 30 秒、起動とヘルス確認は最大 120 秒を目安とする。

systemd を使用しない環境では、Docker ホストから Python 3 でラッパーを実行する。`--project-directory` を省略すると現在のディレクトリを使用する。既定の Compose ファイルに加えて `config/docker-compose.accounts.yml` があれば読み込む。構成が異なる場合は `-f` を使用順に指定する。

```sh
flock --exclusive --wait 300 /run/lock/mail-sentinel-backup.lock \
  python3 scripts/mail-sentinel-update-rules --project-directory "$PWD" update
```

macOS・Windows などで `flock` を利用できないホストでは、排他制御を備えた実行元からラッパーを起動し、同じ排他制御でバックアップ、復元、Compose 変更も直列化する。ロックを共有できる実行元を用意するまで定期実行を構成しない。

## 更新時の動作

1. 稼働コンテナと同じイメージ ID から一時コンテナを作り、ルールボリュームだけを接続する。SpamAssassin の内部バージョンとサイト設定のダイジェストを照合する。
2. `/var/lib/spamassassin/<内部版>/` の現行ルールを同一ボリューム内に複製する。SpamAssassin 4.0.1 の場合は `4.000001`。`sa-update` は既定の公式チャネルと GPG 署名検証で候補を取得する。更新不要なら交換せず終了する。
3. 候補ディレクトリとサイト設定を明示して lint する。lint の Bayes は無効。検査後、候補と現行ルールの SHA-256 および現行マーカーを記録する。非空ディレクトリ同士の原子的な交換をボリュームがサポートする場合に限り、候補を公開する。
4. 稼働中の `spamd` の起動世代を確認して終了を要求する。Docker の `unless-stopped` ポリシーで再起動し、同じ公開先の SHA-256 とヘルス状態を確認する。管理者が停止したサービスは停止したままにする。
5. 反映を確認した UTC 時刻を `mail-sentinel-rules-updated-at` に記録する。`admin status` の `spamassassin_rules_updated_at` はこの適用時刻を表示する。更新不要時の確認記録はサービスログで確認する。

失敗時はサービスログと `docker compose logs spamassassin` を確認する。`SpamAssassin startup` のパス、チャネル版、SHA-256、起動世代を照合できる。異常終了からの復旧は次回の取得前に実行される。取得を伴わずに復旧を行う場合は、下記の `recover` を使用する。

## 本番配備と初回移行

1. 承認された保守時間帯にタイマーを一時停止し、進行中の更新サービスが終了したことを確認する。更新・バックアップ共通の `flock` で排他し、[バックアップ手順](operations-runbook.md#バックアップ)でアーカイブを作成・検証する。既存のホストラッパーと稼働イメージの ID も保存する。`admin status` の時刻、標準ディレクトリとボリューム直下の両チャネル版を記録する。
2. 承認済みコミットから `docker compose build spamassassin` でイメージを用意する。`docker compose exec -T spamassassin dpkg-query -W spamassassin spamc spamd` と、`docker run --rm --network none --pull never --entrypoint dpkg-query IMAGE -W spamassassin spamc spamd` の出力を比較する。`IMAGE` は新イメージを指す。差があれば同じバージョンのイメージを用意するまで保留する。
3. 共通ロック内で `docker compose up -d --no-deps --force-recreate --wait spamassassin` を実行する。ヘルス状態と起動ログで事前に記録した標準ディレクトリの版を確認する。ルールボリューム直下に旧方式で配置されたチャネルがあれば、その位置で保全する。
4. 同じロック内で `install -m 0755 scripts/mail-sentinel-update-rules /usr/local/sbin/mail-sentinel-update-rules` を実行する。既存の unit とタイマー設定を維持する。ロックを解放してから既存の更新サービスを手動で一度起動する。
5. 初回は標準ディレクトリの現行版を基に公式チャネルから取得する。公開パス、起動ログ、`healthy`、`admin status` を照合する。更新不要なら従来の版とマーカーを維持する。旧方式で書かれたマーカーは初回適用が成功するまで当時の意味を持つため、版の確定には起動ログを使用する。確認後、タイマーを開始し、次回の 04:00 JST を確認する。

Compose の起動・ログ確認には導入時と同じ `-f` 指定を付ける。既存サービスが運用者判断で停止中の場合は、その状態を維持し、次の稼働予定に合わせて移行する。

## 復旧と切戻し

新版の起動・ヘルス確認が失敗した場合は、ジャーナルに切戻しを記録して旧版を公開先へ戻す。稼働中なら旧版の再読込とヘルスを確認し、停止中ならディスクだけを復元する。旧版の確認も失敗した場合はジャーナルが残る。原因を解消し、共通ロックの下で `recover` を実行して残りの処理を続ける。

反映成功後に異常が見つかった場合はタイマーを一時停止し、プロジェクトディレクトリで次を実行する。直前の適用前ルールを戻し、既存マーカーも当時の状態に復元する。

```sh
flock --exclusive --wait 300 /run/lock/mail-sentinel-backup.lock \
  /usr/local/sbin/mail-sentinel-update-rules rollback
```

未完了の処理だけを復旧する場合は次を使用する。

```sh
flock --exclusive --wait 300 /run/lock/mail-sentinel-backup.lock \
  /usr/local/sbin/mail-sentinel-update-rules recover
```

復旧後は起動ログのチャネル版と `healthy`、`admin status` を確認する。ラッパーやイメージの配備自体を戻す場合は、先にルールの切戻しを完了し、保存したイメージとラッパーを共通ロック内で復元する。旧ラッパーを使う期間はタイマーを停止したままにする。バックアップからの復旧が必要な場合は、検証済みアーカイブのルールデータを別の隔離ボリュームへ取り出して検証する。ルールの切戻しに伴う Bayes データの復元は不要。

## 対応する構成

- 更新・切戻しには単一の Compose `spamassassin` コンテナ、`restart: unless-stopped`、Docker ヘルスチェック、ボリュームへの書き込み権限が必要。ラッパーは同じイメージのサイト設定を使用する。独自サイト設定を使う場合はイメージに含め、更新時と稼働時で一致させる。
- 標準の名前付きボリュームを推奨する。bind mount を使用する場合は、初期の公式チャネル一式を内部版ディレクトリに用意する。パッケージ内のルールへのフォールバックは `spamd` の起動に使用できるが、自動更新を行うには公式チャネル一式が必要。
- ルールボリュームに作業用候補と直前版を収める容量を確保する。原子的な非空ディレクトリ交換が使えない場合、更新は旧版を保持したまま失敗する。共有・分散ストレージや bind mount では、実際に導入する構成で事前検証する。
- 同じルールボリュームを複数の Compose プロジェクトから更新しない。`.mail-sentinel-rules` 以下の復旧情報を、手動編集、公開先のファイルコピー、異なる世代のバックアップとの混在から保護する。

## 隔離試験の再現

イメージを用意した後、プロジェクトディレクトリから実行する。`IMAGE` には手元の SpamAssassin 4.0.1 イメージを指定する。匿名ボリュームはイメージ内の初期データで作成され、コンテナ終了時に削除される。

```sh
python3 -m unittest discover -s tests -p test_rule_update.py

docker run --rm --pull never --network none --read-only --cap-drop ALL \
  --security-opt no-new-privileges \
  --tmpfs /tmp:exec,size=32m,mode=1777 --tmpfs /run:size=1m,mode=0755 \
  -v /var/lib/spamassassin -v /var/lib/mail-sentinel \
  -v "$PWD/spamassassin/update-rules.sh:/test/update-rules.sh:ro" \
  -v "$PWD/spamassassin/local.cf:/etc/spamassassin/local.cf:ro" \
  -v "$PWD/tests/test_rule_update_container.sh:/test/test_rule_update_container.sh:ro" \
  -v "$PWD/tests/greenmail/messages:/test/messages:ro" \
  --entrypoint /bin/bash "$IMAGE" /test/test_rule_update_container.sh
```

取得段階では署名済み取得の終了結果を模擬し、構文検査・ディレクトリ交換・採点には実際の SpamAssassin と Docker ボリュームを使用する。
