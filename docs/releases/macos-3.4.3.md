# macOS 3.4.3 — Fresh limits from another computer when local sign-in expires

<!--RU-->
**Свежие лимиты с другой машины остаются на карточке, даже если вход на этом Mac истёк.** Если тот же аккаунт успешно опрашивает другая машина набора, например VPS, карточка больше не показывает «Вход истёк» из-за старой ошибки входа в Codex или Claude Code на Mac. Видны проценты и время данных с другой машины. Если более свежих успешных данных нет, ошибка входа новее этих данных или её время неизвестно, подсказка войти заново остаётся.

**Как восстановить вход на этом Mac, если он нужен.** Запустите Codex или Claude Code в Терминале этого Mac — CLI обновит вход сам — либо войдите заново. Mac перепроверит вход по своему расписанию.

**Обновление.** Скачайте DMG со [страницы выпуска macOS 3.4.3](https://github.com/ArrivaRUS/claude-codex-limits/releases/tag/v3.4.3) или воспользуйтесь встроенным уведомлением об обновлении. Откройте `ClaudeCodexLimits-3.4.3.dmg` и перетащите приложение в **Applications**.

**Откат.** Установите DMG 3.4.2 со [страницы выпуска macOS 3.4.2](https://github.com/ArrivaRUS/claude-codex-limits/releases/tag/v3.4.2).

macOS 13+, Apple Silicon. Этот выпуск получает пометку Latest. Linux без изменений — 0.5.2.

DMG SHA-256: `42f3f66c2db8cf0ff68ce896397f5eed9ef64fc60fb17b959839d492374e684a`

<!--EN-->
**Fresh limits from another machine stay on the card even if sign-in on this Mac has expired.** When another machine in the set, such as a VPS, successfully reads the same account, the card no longer shows “Sign-in expired” because of an older Codex or Claude Code sign-in error on the Mac. It shows the percentages and the time of the data from the other machine. If there is no newer successful data, the sign-in error is newer than that data, or the error time is unknown, the prompt to sign in again remains.

**Restore sign-in on this Mac if you need it.** Start Codex or Claude Code in Terminal on this Mac — the CLI will renew sign-in itself — or sign in again. The Mac will check sign-in again on its own schedule.

**Update.** Download the DMG from the [macOS 3.4.3 release page](https://github.com/ArrivaRUS/claude-codex-limits/releases/tag/v3.4.3) or use the built-in update notification. Open `ClaudeCodexLimits-3.4.3.dmg` and drag the app into **Applications**.

**Rollback.** Install the 3.4.2 DMG from the [macOS 3.4.2 release page](https://github.com/ArrivaRUS/claude-codex-limits/releases/tag/v3.4.2).

macOS 13+, Apple Silicon. This release is marked Latest. Linux is unchanged at 0.5.2.

DMG SHA-256: `42f3f66c2db8cf0ff68ce896397f5eed9ef64fc60fb17b959839d492374e684a`
