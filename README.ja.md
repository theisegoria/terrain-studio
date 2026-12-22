<img src="Resources/IconArtwork/Previews/Default-128.png" width="112" alt="">

# Terrain Studio

川、湖、洞窟、植生のある侵食地形をMacで作り、ゲームで読み込めるファイルとして書き出します。

[English](README.md) · この日本語版は、日本語話者による確認がまだ済んでいません。

## 入手方法

ダウンロード版はまだありません。最初の版は0.2.0で、このリポジトリのReleasesページで公開する予定です。それまではXcode 27でソースからビルドしてください。

```sh
git clone https://github.com/theisegoria/terrain-studio.git
cd terrain-studio
./script/build_and_run.sh
```

Appleシリコン搭載のMacとmacOS 27が必要です。オフラインで動作し、アカウントは不要です。

## 最初の2分

1. アプリを開き、⌥⌘Gで地形ギャラリーを表示します。同じシードから作った5種類の地形を比べ、1つ選びます。
2. ⇧⌘Bを押し、斜面をドラッグして尾根を描きます。侵食と排水はバックグラウンドで計算し直されます。
3. ⇧⌘Eで書き出し、名前を付けます。

## 書き出されるもの

`.terrain`で終わるフォルダです。各ファイルを説明する`manifest.json`、1 mごとの標高（センチメートル単位、符号なし16ビット）、排水データ、確認用の`scene.gltf`が入ります。設定に応じて、水深、植物と岩の位置、洞窟も含まれます。形式は[BUNDLE_FORMAT.md](docs/BUNDLE_FORMAT.md)（英語）にあります。

## 制限

- 侵食と水の計算はゲーム向けの推定です。工学や防災の目的には使えません。
- メッシュは地面を65 × 65で間引いたものです。洞窟がある場合は、洞窟を含む表面になります。
- 植物と岩は位置と種類だけを書き出します。モデルは含まれません。
- 特定のゲームエンジン向けの書き出しはまだなく、エンジン内での動作も確認していません。

## ライセンス

[Apache License 2.0](LICENSE) · [NOTICE](NOTICE) · [Third-party notices](THIRD_PARTY_NOTICES.md)
