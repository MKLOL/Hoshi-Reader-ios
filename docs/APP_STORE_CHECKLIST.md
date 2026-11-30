# Sui Manga App Store submission

Release candidate 1.2.0 (12) · iOS 18 or later · iPhone and iPad · `com.ristache.sui`

## Three remaining tasks

- [ ] **Clear the public release.** Confirm permission to distribute the fork, its bundled libraries and the Android artwork under the applicable licences and Apple’s terms. Arrange access to the exact corresponding source and build instructions for the binary you ship. Confirm rights to any podcasts, audio, transcripts and cover art accessible with a reviewer or customer token. Use a review library containing only material you can distribute. The bundled tutorial supplies the artwork used in the store screenshots. [Project licence](../LICENSE) · [Source and attributions](../README.md) · [Apple’s intellectual property rules](https://developer.apple.com/app-store/review/guidelines/#intellectual-property)
- [ ] **Sign and test one build.** Register `com.ristache.sui` for the paid team, associate `iCloud.com.ristache.sui`, deploy the CloudKit schema, and validate a signed archive. The private zone is `ReadingStatistics`. Its record type is `ReadingStatisticsDay` with a Bytes field named `payload`. Upload to TestFlight and install the same build on an iPhone and iPad sharing an Apple Account. Enable statistics sync on both, read on both, reconnect after an offline session, and confirm the totals converge without double counting. Check sign-out/account switching, private token revocation, and a fresh offline tutorial. [Shipping instructions](TESTFLIGHT.md) · [CloudKit schema deployment](https://developer.apple.com/documentation/cloudkit/deploying-an-icloud-container-s-schema)
- [ ] **Complete the listing and submit.** Confirm the name is available in your App Store Connect account. Choose pricing and territories, complete the age-rating, rights, export and privacy questionnaires, and provide the required trader details if applicable. Use the screenshots and copy below. Enter a reachable reviewer contact and dedicated working review credentials through App Store Connect. Select the tested build and submit it. [App information](https://developer.apple.com/help/app-store-connect/reference/app-information/app-information/) · [App Review](https://developer.apple.com/app-store/review/guidelines/) · [Submission](https://developer.apple.com/help/app-store-connect/manage-submissions-to-app-review/submit-an-app/)

## Listing copy

| Field | English listing |
| --- | --- |
| Name | Sui Manga |
| Subtitle | Japanese Manga Reader |
| Primary category | Books |
| Keywords | Japanese,manga,dictionary,reader,Mokuro,furigana,offline,EPUB,CBZ,kanji,vocabulary |
| Support URL | https://dragos.games/sui-manga |
| Privacy policy URL | https://dragos.games/sui-manga/privacy |
| Support and privacy contact | ristachedragos@gmail.com |
| Screenshots | Three English-language portraits per device. Use the 1320 × 2868 PNGs for iPhone and the 2064 × 2752 PNGs for 13-inch iPad. |

Start with *The Bookmark Cat*, a three-page manga that teaches you to tap a speech bubble, reveal its Japanese text and look up a word. The sample includes its own offline glossary.

Bring your own Mokuro manga as a folder, ZIP or CBZ containing the page images and their matching text file. You can also read Japanese EPUBs. Download JMdict for English definitions and Jiten to see how common a word is. Once downloaded, both work offline.

Your bookshelf remembers where you stopped. Track reading time, pages and characters, and turn on iCloud in Statistics to keep reading totals across your Apple devices.

## Privacy questionnaire worksheet

The [privacy manifest](../PrivacyInfo.xcprivacy) and [public policy source](../PRIVACY.md) describe the candidate. The private library associates retained records with its library account and devices. Optional analytics group reports by a persistent random installation ID. Review the published services and terms for any enabled translation providers before attesting to the answers in App Store Connect. [Apple’s data definitions](https://developer.apple.com/app-store/app-privacy-details/)

| Purpose | Declared data categories | Linked | Tracking |
| --- | --- | --- | --- |
| App functionality | User ID, device ID, other user content, photos or videos, search history, product interaction, other usage data | Yes | No |
| Optional analytics | Device ID, product interaction, other usage data, other diagnostic data | Yes | No |

## Review notes

1. On first launch, choose **Download dictionaries → Continue to tutorial**, or **Continue without downloading** for the offline sample. Choose **Read sample manga**, tap the first speech bubble and try Copy. Swipe right to page two and tap **しおり** in the revealed text to see its definition. Replay the tutorial in Settings.
2. Open **Settings → About → Private access → Private library**. Enter the review token supplied in App Store Connect and tap **Connect**. Open Podcasts if enabled on that library. Disconnect to return to the public bookshelf. Keep this review library available throughout review.
3. **Settings → About → Private access → Translation provider** accepts the separate provider key. With the review key and sharing permission enabled, open the sample and select a bubble to test the provider. Supply a dedicated, limited reviewer credential for submitted provider functionality. Keep live credentials outside this document.
4. From **Books**, tap **Statistics** and enable iCloud to sync reading totals with another device on the same Apple Account. This works independently of private-library access.

Version 1.2.0 uses the Android 彗漫画 icon. The iOS app handles its own dictionary search. Online pronunciation uses sources supplied by the reader. This release ships a single app bundle.
