# AGENTS.md

このリポジトリで作業するエージェント向けのガイドラインです。

## 作業前に読むもの

- `README.md`（公開向けの説明。API・対応表・エコー除去の仕組み）
- `lib/speaker_aec.dart`（Dart の契約。ここが正典）
- `tasks/`（残っている作業。1 タスク 1 ファイル。無ければ残りは無い）
- `CHANGELOG.md`
- `darwin/speaker_aec/Sources/SpeakerCore/third_party/webrtc-aec3/README.md`（同梱した AEC3 の出どころと変更点）

Spirits Garden の中で育てたパッケージを、そこから写して公開の形にした（2026-12-20）。以後はここが所有し、元とは同期しない。

## 設計の決まり

- 約束は「アプリの音の出口を 1 つにし、鳴らしたものそのものを参照にしてマイクのエコーを消す」。**マイクは開かない。**
  録音と権限は呼び出し側が持ち、PCM を `capture` に渡す。48 kHz・モノラル・PCM16 で入出力する
- 声は 4 本（`SpeakerAec.voices`）を混ぜる。再生スレッドは短いコピーのロックしか取らない。AEC3 は `capture` の呼び出しで走る
- Android は AEC3 を推さない。通話の経路（`USAGE_VOICE_COMMUNICATION`・`MODE_IN_COMMUNICATION`）で鳴らし、OS のエコー除去に任せる
  （受話口・スピーカーとも、こちらのほうが相手の声が残る）。通話のモードは他のアプリの音量キーと Bluetooth の経路を変えるので、
  声が鳴っている間（と 3 秒）と `hold(true)` の間だけ持つ。`capture` は Android でも動く（AEC3 は入れてある）
- 受話口とスピーカーの切り替えはスマホだけ。ヘッドセットが選択に勝ち、選択は外れたら戻る。選択は `start`・`stop` をまたいで残す
- ほかの部品が出口を動かしたら、選択へ戻す。`audioplayers` に `isSpeakerphoneOn: true`（Android）・`defaultToSpeaker`（iOS）を渡して鳴らすと、
  OS の通信の出口がスピーカーへ動く。Android は `OnCommunicationDeviceChangedListener`、iOS は `AVAudioSessionRouteChangeNotification` で
  見つけて受話口へかけ直す（iOS は 0.3 秒に 1 回まで）。戻るまでの間はスピーカーから鳴る（Pixel 6 で約 0.7 秒）。`output` は選択と
  つながっている機器から計算した値を返し、戻す途中の一瞬の値を Dart へ出さない。近接センサーだけは OS の実際の出口で決める
- **ネイティブの芯は 1 か所。** ミキサー・AEC3 の C API・同梱の AEC3 は `darwin/speaker_aec/Sources/SpeakerCore` に置く
  （Swift Package Manager はパッケージの外のファイルを compile できないため）。Android と Windows は `native/CMakeLists.txt` を通して
  同じファイルを build する。シンボリックリンクと、プラットフォームごとの写しを作らない
- Apple は `sharedDarwinSource`。`SpeakerAecPlugin.mm` は iOS と macOS で 1 つ。SPM（`Package.swift`）と CocoaPods（`speaker_aec.podspec`）の両方を保つ。
  podspec では AEC3 の header を `source_files` に入れない（CocoaPods が 1 つの場所へ平らに並べ、`aec3/block.h` が大文字小文字を区別しない
  ファイルシステムで `<Block.h>` を隠す）。`.mm` は Flutter の module を自動で link しないので、`Flutter`・`FlutterMacOS` を明示する
- 同梱の AEC3 は `tool/prepare_aec3.py` が固定の revision（sha256 で確認）から作ったものだけ。手で直さない。直すなら script を直して
  作り直し、差分が script の変更どおりかを見る。アーキテクチャごとのファイル（`*_avx2.cc`・`*_sse*.cc`・`*_neon.cc`）は
  `#if` で囲み、AVX2 は `#pragma clang attribute` で有効にする。これで 1 つの一覧が arm64 と x86_64（macOS のユニバーサル、
  iOS simulator の x86_64）の両方で build できる。GCC（Linux の probe）は CMake が `-mavx2 -mfma` を渡す
- Windows は、Flutter がアプリの下に置くリンク（`windows/flutter/ephemeral/.plugin_symlinks/speaker_aec`）を通さず、リンクの先（pub のキャッシュ）から
  芯を組む（`native/CMakeLists.txt`）。通すと、深いフォルダのアプリで AEC3 のいちばん深いファイルが 260 文字を超え、MSVC のコンパイラは
  `LongPathsEnabled` でも開けない（C1083）。CMake の `REAL_PATH` はこのリンク（先が `\??\C:\…`）を解かないので `READ_SYMLINK` で読む（0.1.1）
- Android の ABI は Flutter が出す 3 つ（`armeabi-v7a`・`arm64-v8a`・`x86_64`）。`build.gradle` は Groovy のまま
  （Flutter の native 入りプラグインの template と同じく、`flutter.compileSdkVersion`・`flutter.ndkVersion` をアプリに合わせて読むため）
- Web と Linux は対象外（`SpeakerAec.supported` が false）
- 認証値・個人環境のパス・特定のアプリの事情（Spirits の言葉）を公開物に混ぜない。公開の文と commit メッセージは英語

## 検証

- `flutter analyze` と `flutter test`（Dart の契約と MethodChannel の写像）
- `bash tool/mixer_probe.sh`（ハードウェアなし。エコーが 15 dB 以上下がり、近い声の下がりが 6 dB 未満で exit 0）。x86_64 の経路は
  Mac なら `cmake -S native -B <dir> -DAEC_BUILD_PROBE=ON -DCMAKE_OSX_ARCHITECTURES=x86_64` で build し、`arch -x86_64` で流せる
- `python3 tool/prepare_aec3.py` の後に `git status` が空（同梱の AEC3 が script どおり）
- `example/` の build: `flutter build macos --release`（ユニバーサル）、`flutter build ios --no-codesign`、
  `flutter build ios --simulator --no-codesign`、`flutter build apk --release`、Windows では `flutter build windows`。
  Windows は浅いフォルダだけで確かめない。アプリを深いフォルダ（リンクを通したパスが 260 文字を超える所）に置いた写しでも組む（0.1.0 は浅い所でだけ確かめ、使う側の深い checkout で止まった）。
  CocoaPods を確かめるときは、example の写しの pubspec に `flutter: config: enable-swift-package-manager: false` を書いて build する
  （全体の `flutter config` は変えない）
- 実機の音（エコーの下がり・受話口の切り替え）は example で確かめる。iOS の bundle id は `jp.kiarina.speakerAecExample`、
  Android は `jp.kiarina.speaker_aec_example`
- CI のビルド成功だけで実機の動作を主張しない
- example の「echo test」は、静かな 2 秒と、3 秒の音を鳴らしている間のマイクの大きさを比べる。Android は `voiceCommunication`（OS の除去の後）、
  ほかは素の音と AEC3 の後を出す。Pixel 6 の 0.1.0（2026-12-20）: スピーカー -46.0 → -42.1 dB、受話口 -48.2 → -48.7 dB（受話口では鳴らした音が
  ほとんど入らない）。近接の wake lock は `adb shell dumpsys power` の `speaker_aec:earpiece`、出口は `dumpsys audio` の `setCommunicationDevice` で見る。
  マイクの大きさを毎フレーム描き直すので `uiautomator dump` は `could not get idle state` で止まる。押す位置は `screencap` の画像から取る

## 公開

0.1.0 を 2026-12-20 に公開した（tag `v0.1.0`。publisher の `kiarina.dev` への移しはオーナーがサイトで行った）。同日に Windows のパスの長さの直しで 0.1.1（tag `v0.1.1`）。最初の使い手は Spirits Garden（`speaker_aec: ^0.1.0`）。
pub.dev への公開は取り消せない（discontinue しかできない）。公開の前に名前・version・公開内容・対応範囲をオーナーに示し、
`flutter pub publish --dry-run` の結果を見せる。**`.pubignore` があると `.gitignore` は見られない。** build の生成物も `.pubignore` に書く。
dry-run は commit 直前の作業ツリーで、`Total compressed archive size` を見る。publisher は `kiarina.dev`（pub.dev のサイトで付ける）。
新しい版を出すときは `pubspec.yaml`・`darwin/speaker_aec.podspec` の version と CHANGELOG を揃え、公開した commit に
`git tag -a v<版> -m "speaker_aec <版>"` を打って push する（手元の git は `tag.gpgsign` が有効で、`-m` の無い `git tag` は止まる）。
