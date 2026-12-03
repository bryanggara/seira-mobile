# Maestro flows, seira-mobile Android (D-34)

Written against `seira-mobile` tip `5e2a059` (read from the app source).
**None of these flows had been run on a device when written.** Treat every selector as "matches the code", not "proven on a device".

## Files

| Scenario | Client (chat-only) | Admin (comparison) | What is proven |
|---|---|---|---|
| Activity tab (D-30) | `activity-client.yaml` | `activity-admin.yaml` | client: "Couldn't load the activity." + "Try again"; admin: neither |
| Send an image | `send-image-client.yaml` | `send-image-admin.yaml` | client: scope error text, nothing sent; admin: no scope error |
| Department memory | `team-memory-client.yaml` | `team-memory-admin.yaml` | client: "Couldn't load the notes." + "Try again"; admin: "Add a note" visible |
| Connected apps | `connected-apps-client.yaml` | `connected-apps-admin.yaml` | client: row present, screen shows scope error; admin: no error |

`assets/test-image.png` is a self-made 64x64 checkerboard PNG (no photo, no personal data).
Screenshots are named `client-*` / `admin-*` so the artifact folder sorts by session.

## Run

```bash
maestro test -e APP_ID=bot.seira.companion -e BOT_NAME="<bot name>" flows/<file>.yaml
```

Use `bot.seira.companion.preview` if the preview build is installed (`app/build.gradle.kts:130,167`).
Run the client flows on the client-paired state and the admin flows on the admin-paired state (see below), never mixed.

## Assumptions about the starting state (the harness provides)

1. App installed, **already paired**, and open on the home roster. No pairing UI is driven by the flows (`launchApp` with `clearState: false`).
2. Two pairing states, restorable separately (two AVD snapshots, or re-pair between runs):
   - **client**: session with scope `client` only (chat).
   - **admin**: session with scope `admin` + `client`.
   The server default-denies routes outside `CLIENT_ALLOW` (`server/request-auth.ts:370-600`, `requiredScope` ~602), which is what the client flows rely on.
3. At least **one bot** exists, with an ASCII name without spaces ideally, passed as `BOT_NAME`. It must be visible on the home roster/team rail so `tapOn: "${BOT_NAME}"` finds it (`TeamRail.kt:188-193`). Chat-open check is `Talk with <bot>` and the header name pill is `Open <bot>` (`ChatHeader.kt:240`); the "Message <bot>" hint is not in the accessibility tree.
4. The local server has **no LLM key**. Flows never wait for a model reply. Image-send admin flow only asserts the absence of the scope error.
5. Emulator has the Google photo picker available (API 33+; plan says API 35). `addMedia` places the PNG in the gallery before the picker opens.
6. The app UI language is English (selectors are English text).
7. A department exists or not: not required. "Department memory" is a drawer row that always shows (`HomeDrawer.kt:163`).

## Known weak spots (check first when a flow fails)

- **No resource-id selectors.** `testTagsAsResourceId` is not enabled anywhere in `android/` (grep empty), so Compose `testTag`s cannot be matched by Maestro. Every selector is text or contentDescription (Maestro matches both).
- **Retry label is "Try again", not "Retry".** `ProfileNotice` uses `mobile_try_again_042c862e` (`ProfileComponents.kt:209`, `strings.xml:276`).
- **System photo picker** is not our UI. `send-image-*.yaml` picks by screen position (`point: 20%,30%`) and an optional "Add" button. Adjust once on a real emulator.
- **Scope error text** (`.*admin scope.*`) comes from the server (`forbidden: this session lacks the admin scope`), not from `android/`. If the server wording changes the client assertions need the new text.
- The bot name appears twice (roster, chat header); the profile step uses `index: 0` which may hit the wrong one. If so, replace with a point tap on the header pill (`ChatHeader.kt:189`).
- Expected results come from reading code and the server allow-list. A pass on the client flows is the first real reproduction.

## Selector sources (all at `5e2a059`, prefix `android/app/src/main/`)

| Text | Where |
|---|---|
| "Open menu" | `kotlin/bot/seira/companion/ui/home/HomeTopBar.kt:61`, `res/values/strings_shell.xml:3` |
| "Department memory" | `ui/home/HomeDrawer.kt:163`, `strings_shell.xml:20` |
| "Connected apps" | `ui/home/HomeDrawer.kt:175`, `strings_settings.xml:21` |
| "Talk with <bot>" | `ui/ChatComposer.kt:535`, `strings_chat.xml:9` |
| "Open <bot>" (name pill) | `ui/ChatHeader.kt:240`, `strings_chat2.xml:5` |
| "More" (plus button) | `ui/ChatComposer.kt:403`, `strings.xml:564` |
| "Photos" | `ui/ChatPlusSheet.kt:270`, `strings_chat.xml:15` |
| "Send" | `ui/ChatComposer.kt:538`, `strings.xml:241` |
| "Activity" tab, "Today" | `ui/profile/BotProfileScreen.kt:107`, `ui/profile/ActivityTab.kt:70`, `strings_profile.xml:4,7` |
| "Couldn't load the activity." | `ui/profile/ActivityTab.kt:72`, `strings_profile.xml:9` |
| "Couldn't load the notes." | `ui/team/TeamMemoryScreen.kt:160`, `strings_profile.xml:78` |
| "Add a note" | `ui/team/TeamMemoryScreen.kt:195`, `strings_profile.xml:79` |
| "Try again" | `ui/profile/ProfileComponents.kt:200-209`, `strings.xml:276` |
| Image pre-check (client 403) | `core/src/main/kotlin/bot/seira/companion/core/Session.kt:1777-1786` |
