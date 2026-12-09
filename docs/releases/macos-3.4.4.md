# macOS 3.4.4 — Sign-in help for other computers and subscription prices

<!--RU-->
**Карточка с другой машины, которой нужен вход, открывает инструкцию в панели.** Нажмите на такую карточку Claude Code или Codex: появится экран «Вход на <машина>» с командами и кнопками «Скопировать». Выполняйте команды в терминале той машины, например по SSH. Для Claude Code это `claude auth login`, затем `claude auth status`; если истёкший вход может продлить сам CLI при запуске, сначала запустите `claude`, выйдите через `/exit` и, если он попросит войти заново, выполните `claude auth login`. Для Codex — `codex login --device-auth`, затем `codex login status`. Карточка обновится сама после следующего опроса на той машине; кнопки «Обновить» на этом экране нет.

**В Настройках обновлён выбор цены подписки Codex.** Для Codex доступны $20, $100, $200 и $500 в месяц, для Claude Code по-прежнему $20, $100 и $200. Выберите цену своей подписки для расчётов в деньгах в расширенном виде. Если раньше для Codex были сохранены $8, расчёты продолжат использовать $8, но ни одна кнопка цены не будет подсвечена — выберите цену заново в Настройках.

**Обновление.** Скачайте DMG со [страницы выпуска macOS 3.4.4](https://github.com/ArrivaRUS/claude-codex-limits/releases/tag/v3.4.4) или воспользуйтесь встроенным уведомлением об обновлении. Откройте `ClaudeCodexLimits-3.4.4.dmg` и перетащите приложение в **Applications**.

**Откат.** Установите DMG 3.4.3 со [страницы выпуска macOS 3.4.3](https://github.com/ArrivaRUS/claude-codex-limits/releases/tag/v3.4.3).

macOS 13+, Apple Silicon. Этот выпуск получает пометку Latest. Linux без изменений — 0.5.2.

DMG SHA-256: `<SHA>`

<!--EN-->
**A card from another machine that needs sign-in opens instructions in the panel.** Click that Claude Code or Codex card to see “Sign in on &lt;machine&gt;” with commands and Copy buttons. Run the commands in a terminal on that machine, for example over SSH. For Claude Code, use `claude auth login`, then `claude auth status`; if the CLI can renew the expired sign-in when it starts, first run `claude`, quit with `/exit` and, if it asks you to sign in again, run `claude auth login`. For Codex, use `codex login --device-auth`, then `codex login status`. The card updates automatically after the next poll on that machine; this screen has no Refresh button.

**Settings now offers updated Codex subscription prices.** Codex offers $20, $100, $200 and $500 per month; Claude Code keeps $20, $100 and $200. Select your subscription price for the money calculations in Advanced view. If you previously saved $8 for Codex, calculations still use $8 but no price button is highlighted — select your price again in Settings.

**Update.** Download the DMG from the [macOS 3.4.4 release page](https://github.com/ArrivaRUS/claude-codex-limits/releases/tag/v3.4.4) or use the built-in update notification. Open `ClaudeCodexLimits-3.4.4.dmg` and drag the app into **Applications**.

**Rollback.** Install the 3.4.3 DMG from the [macOS 3.4.3 release page](https://github.com/ArrivaRUS/claude-codex-limits/releases/tag/v3.4.3).

macOS 13+, Apple Silicon. This release is marked Latest. Linux is unchanged at 0.5.2.

DMG SHA-256: `<SHA>`
