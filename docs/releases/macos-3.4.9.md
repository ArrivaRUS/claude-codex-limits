# macOS 3.4.9 — Refresh GitHub sync and retry sooner

<!--RU-->
**Кнопка «Обновить сейчас» теперь сразу запускает и полную синхронизацию с GitHub.** Она обходит собственную паузу приложения после ошибки GitHub, но соблюдает срок ожидания, назначенный GitHub. Новая синхронизация запускается не чаще раза в 5 секунд и только после завершения предыдущей.

Если GitHub не ответил при продлении входа, приложение само повторяет попытку с паузами примерно 10 секунд, 30 секунд и минуту, затем реже, вместо ожидания до 10 минут перед первым повтором. В этом случае приложение просит войти заново, только если GitHub явно отклонил вход или не удалось получить ответ после всех повторов.

Надпись «Ответ продления недоступен; проверяем сохранённый вход» заменена на «GitHub не ответил. Повторяем сами или по кнопке.».

После успешного обновления карточка больше не пишет «GitHub проверен» и время: сразу видно её обычное состояние.

**Обновление.** Скачайте DMG со [страницы выпуска macOS 3.4.9](https://github.com/ArrivaRUS/claude-codex-limits/releases/tag/v3.4.9) или воспользуйтесь встроенным уведомлением об обновлении. Откройте `ClaudeCodexLimits-3.4.9.dmg` и перетащите приложение в **Applications**.

**Откат.** Установите DMG 3.4.8 со [страницы выпуска macOS 3.4.8](https://github.com/ArrivaRUS/claude-codex-limits/releases/tag/v3.4.8).

macOS 13+, Apple Silicon. Этот выпуск получает пометку Latest. Linux без изменений — 0.5.2.

DMG SHA-256: `087235ab83fccbdd382bb6608d16b5dcbddbcfff79d4321a76e077bf97996401`

<!--EN-->
**Refresh now also starts a full GitHub sync immediately.** It bypasses the app's own pause after a GitHub error, while respecting any retry deadline set by GitHub. Another click cannot start a second sync while one is running; syncs must start at least 5 seconds apart.

If GitHub does not reply when renewing sign-in, the app retries automatically with pauses of about 10 seconds, 30 seconds and a minute, then less often, instead of waiting up to 10 minutes before the first retry. In this situation, it asks you to sign in again only if GitHub explicitly rejects the sign-in or no reply is available after all retries.

The message “Renewal response is unavailable; checking saved sign-in.” is now “No reply from GitHub. Retrying; or click Refresh.”

After a successful refresh, a card no longer says “GitHub checked” with a time; its usual status shows at once.

**Update.** Download the DMG from the [macOS 3.4.9 release page](https://github.com/ArrivaRUS/claude-codex-limits/releases/tag/v3.4.9) or use the built-in update notification. Open `ClaudeCodexLimits-3.4.9.dmg` and drag the app into **Applications**.

**Rollback.** Install the 3.4.8 DMG from the [macOS 3.4.8 release page](https://github.com/ArrivaRUS/claude-codex-limits/releases/tag/v3.4.8).

macOS 13+, Apple Silicon. This release is marked Latest. Linux is unchanged at 0.5.2.

DMG SHA-256: `087235ab83fccbdd382bb6608d16b5dcbddbcfff79d4321a76e077bf97996401`
