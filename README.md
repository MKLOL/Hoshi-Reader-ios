<div align="center">

# Sui Manga

![Language](https://img.shields.io/github/languages/top/Manhhao/Hoshi-Reader)
![Platform](https://img.shields.io/badge/platform-iOS-lightgrey)
![License](https://img.shields.io/github/license/Manhhao/Hoshi-Reader)

Sui Manga is a Japanese manga and EPUB reader. Its welcome screen offers JMdict English definitions and Jiten word frequencies for offline lookup. The included three-page comic, *The Bookmark Cat*, teaches bubble selection, copying, word lookup and importing Mokuro manga. Choose a folder, ZIP or CBZ with page images and their matching `.mokuro` text file. The sample and its glossary work offline.

The iOS app is based on [Hoshi Reader](https://github.com/Manhhao/Hoshi-Reader). See the [App Store checklist](docs/APP_STORE_CHECKLIST.md) for the release scope and remaining signing and submission work.

## Features

<div align="left">

- **Vertical** (縦書き) and horizontal (横書き) text
- Yomitan-like pop-up dictionary with **deinflection support**
- Support for **all** Yomitan term, frequency and pitch dictionaries
- **Audio support** for Yomitan online and **local audio** sources made for Ankiconnect Android
- **AnkiMobile integration** with one-click mining
- Support for all core handlebars used by [Lapis](https://github.com/donkuri/lapis)
- **Optional iCloud reading statistics**
- **Reading statistics**
- Dictionary search
- Bookshelves
- Custom themes, fonts and css

</div>
</div>

## Development

1. Clone with `--recurse-submodules`, or run `git submodule update --init` after cloning.
2. Install Rust 1.85 or newer. Run `rustup target add aarch64-apple-ios aarch64-apple-ios-sim` on Apple Silicon. For Intel simulators, add `x86_64-apple-ios`.
3. Run `bash tools/prepare-hoshi-core.sh` to fetch the locked Rust dependencies.
4. Open `Hoshi Reader.xcodeproj` in Xcode.

The Android submodule pins the source for Hoshi Core, which Xcode builds for the
selected destination. To adopt a tested shared-core change, update the submodule
revision and run step 3 again.

## Contributing

If you're planning on contributing a feature or significant change, please open an issue or message me on Discord first. I can't guarantee I'll accept every PR or feature, as I try to keep the project aligned with my own ideas.

## Libraries

| Name | License |
| :--- | :--- |
| [hoshidicts](https://github.com/Manhhao/hoshidicts) | GPLv3 |
| [EPUBKit](https://github.com/witekbobrowski/EPUBKit) | MIT |
| [SwiftUI Introspect](https://github.com/siteline/swiftui-introspect) | MIT |

## Attribution

| Name | Description | License |
| :--- | :--- | :--- |
| [Ankiconnect Android](https://github.com/KamWithK/AnkiconnectAndroid) | Local Audio implementation | GPLv3 |
| [Yomitan](https://github.com/yomidevs/yomitan) | Various code from pop-up dictionary | GPLv3 |
| [ッツ Ebook Reader](https://github.com/ttu-ttu/ebook-reader) | Statistics | BSD-3 |
| [JMdict for Yomitan](https://github.com/yomidevs/jmdict-yomitan) | Recommended term dictionary | CC-BY-SA-4.0 |
| [Jiten frequency lists](https://jiten.moe/frequency-dictionaries) | Recommended frequency dictionary | CC BY-SA 4.0 |
| [Kanji alive](https://github.com/kanjialive/kanji-data-media) | Default audio source | CC-BY-4.0 |
| [Tofugu/WaniKani Audio](https://github.com/tofugu/japanese-vocabulary-pronunciation-audio) | Default audio source | CC-BY-SA-4.0 |

## Issues

Report fork-specific issues to the Sui Manga maintainer.

## Special Thanks

* **[TheMoeWay](https://learnjapanese.moe/)** - Enabling me to start learning real Japanese through immersion.
* **[Yomitan](https://github.com/yomidevs/yomitan)** - For serving as an invaluable tool and the primary inspiration for the pop-up dictionary.
* **[Ankiconnect Android](https://github.com/KamWithK/AnkiconnectAndroid)** - For providing a great mining experience on Android, which this project aims to replicate.
* **[ッツ Ebook Reader](https://github.com/ttu-ttu/ebook-reader)** - Inspiring the core reading experience.
* **[星街すいせい (Hoshimachi Suisei)](https://www.youtube.com/@HoshimachiSuisei)** - For being my motivation behind learning Japanese and giving the project a name (星読み).

## License

Distributed under the GNU General Public License v3.0. See [LICENSE](LICENSE) for more information.
