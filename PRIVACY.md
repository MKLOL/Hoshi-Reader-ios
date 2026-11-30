# Sui Manga privacy policy

Updated November 30, 2026.

**Your library.** Imported books, dictionaries, reading history and the built-in tutorial are stored on your device. The sample and its glossary work offline.

**iCloud reading statistics.** If you enable iCloud in Statistics, Sui Manga uses your private iCloud database to merge daily and hourly reading counts and durations across devices. Records carry a hashed book identifier, dates, time zones and per-installation device identifiers. Book files, titles, device names, API keys, prompts, images and looked-up words are excluded. Turning off the feature stops future sync and removes its local cloud view. Turning it off does not delete your local reading history or records already in iCloud.

**Private library.** If you connect using a library token, Sui Manga can transfer books, covers, reading progress, preferences, statistics, reading activity, translation history and prompts to the service at dragos.games. Reading activity can include looked-up words and manga bubble text. Translation history can include the selected image crop. Other devices using the same library token can access the synced data. Disconnecting removes the active token from this device and stops new transfers. Previously downloaded books remain in the library. Disconnecting and deleting the app do not delete that library on the server. Contact the person who issued your token about removing hosted material.

**Translation providers.** If you configure a provider and grant permission, the app sends the selected text or cropped page image, relevant context and prompt to that provider when you request translation. Provider keys are stored in the device Keychain. Stored translations can be read locally.

**Dictionaries, audio and Anki.** Downloading or updating a dictionary contacts its source. When you play online pronunciation or include online audio in an Anki export, the word and reading go to the selected audio service. The default online service uses a Cloudflare Worker. Anki receives the fields you choose to export.

**Usage reporting.** Optional reporting starts disabled for new installations. When enabled, it sends a random installation identifier, app and OS versions, hardware family, screen size, language, library and dictionary counts, and selected reading and sync settings to dragos.games. It excludes book titles, text, words, names and credentials. The first report waits at least 20 hours. You may turn reporting off in Settings → Advanced to cancel future reports and discard the local identifier. The service’s retention window is 400 days for activity and for installation records since their last report.

**Diagnostics.** Crash information, call stacks and reader reload events stay on the device unless you share a report yourself through Diagnostics. Sui Manga uses no advertising or cross-app tracking.
