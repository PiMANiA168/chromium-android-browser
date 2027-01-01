# chromium-android-browser

Android向けにChromiumからビルドする個人用ブラウザー（開発中）。

## 目標

- 拡張機能サポート（Cromiteを参考に）
- ページと同時表示できるDevTools（ドック表示）
- ページのソース表示
- Google翻訳によるページ翻訳（自分のAPIキー入力式）
- マテリアルデザイン
- ホームページとCSSカスタマイズ（同梱拡張機能で実装予定）

## ビルド

GitHub Actions（公開リポジトリの標準ランナー）でビルドする。
Chromiumのソースは履歴なしで取得し、sccacheのキャッシュをジョブ間で引き継ぐ。

- ワークフロー: `.github/workflows/build.yml`（手動実行）
- `mode=probe`: ソース取得と `gn gen` まで。ディスク使用量と所要時間を実測する
- `mode=build`: `chrome_public_apk`（arm64）までビルドし、APKを成果物として保存する
- Chromiumバージョンはワークフロー入力で指定する（既定値はCromite安定版のベース）

## 構成

- `args.gn` — GNビルド引数（release、シンボルなし、ThinLTO/PGOなし）
- `patches/` — Chromium本体へのパッチ（最小限に絞る）
- `extensions/` — 同梱拡張機能（ホームページ、翻訳、CSSカスタマイズ等）
- `scripts/` — ビルド用スクリプト

## 注意

- アプリ名・パッケージ名・署名鍵は未確定（現在のパッケージ名は仮）。
  署名鍵を変えると更新インストールができなくなるため、正式ビルド前に固定する。
- APIキー等の秘密情報はリポジトリに入れない（GitHub Secretsで管理）。
