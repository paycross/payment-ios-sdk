# Localizing the PayCross iOS sheet

This page is also on the developer portal, at <https://developers.pay-cross.com/guides/ios/languages/>.

The payment sheet ships **English and French**. This file lists every string it
draws, says what each one paints, and gives the rule that decides which language
a shopper sees.

## Languages

| Language | Tag | Where it comes from |
|---|---|---|
| English | `en` | `Sources/PayCross/Resources/en.lproj/Localizable.strings` |
| French | `fr` | `Sources/PayCross/Resources/fr.lproj/Localizable.strings` |

Both files carry the same 32 keys. A test fails the build if one ever gains a key
the other lacks, or if a translation drops a `%@`.

## Which language a shopper sees

Three sources, in order of preference:

1. `PayCrossAPI.configure(locale:)` — the merchant's own choice.
2. The checkout session's `locale`, as the server sent it.
3. The shopper's device preferences, most preferred first.

They are matched **one candidate at a time**: exact tag first (`fr`), then
primary subtag (`fr-CA` → `fr`). The first candidate naming a language the SDK
ships wins. A candidate it cannot speak is **passed over**, not treated as the
final answer, so a merchant asking for German over a French session gets the
French sheet. When nothing matches, the sheet is English.

Case does not matter and `_` is accepted in place of `-`, so `FR_ca` resolves. A
tag that parses to nothing is skipped. No input to this makes it throw.

**The third rung is the shopper's own list, not your app's.** It is read from the
`AppleLanguages` preference, which is the ranked list the shopper set in
Settings, unfiltered. The obvious call, `Locale.preferredLanguages`, answers with
that list intersected with the **host app's** localizations first: an app shipping
only `Base.lproj` reported `["en"]` on a phone set to French, and the French this
SDK ships could not be reached from the device at all. The sheet's words are the
SDK's, so what the app around it is translated into does not decide them.

An app that writes `AppleLanguages` into its own defaults — the usual way to
offer an in-app language switch — shadows the global list, and the sheet follows
that app's choice. Overriding the words is a separate matter, below.

**The rung only runs when the two above it have matched nothing, and today one
of them always matches.** The API fills a session's `locale` with `en` when the
merchant sets none, so a session created without one resolves to English before
the device is ever asked: a French shopper on a French phone reads an English
sheet. Two ways round it, until the API stops defaulting the field: set the
session's `locale` to the language you want, or set `configure(locale:)` in the
app. Neither is the shopper's own choice, which is what the device rung is for
and what the pending API change restores.

```swift
// Nothing set: the session decides, else the device, else English.
PayCrossAPI.configure(environment: .sandbox)

// The merchant's app already knows the shopper reads French.
PayCrossAPI.configure(environment: .sandbox, locale: "fr")

// The SDK ships no German. The sheet falls through to the session's language,
// then to the device's, and is English only if neither speaks one it ships.
PayCrossAPI.configure(environment: .sandbox, locale: "de")
```

The language is resolved twice per payment: once before the sheet appears, from
the override and the device, and again the moment the session arrives, which is
the only source that can still change the answer. It is forgotten when the sheet
is dismissed.

## Amounts

The amount is formatted in the first tag somebody **asked for** — the override,
then the session — with its region intact. It is **not** clamped to the two
languages the SDK ships: Foundation writes currency for every locale, so a
merchant asking for `de-AT` gets Austrian digits under English labels.

A tag counts only if it is shaped like one: two or three letters, then any number
of short alphanumeric subtags. One that is not — `français`, `f-r`, `fr-`, `f` —
is passed over, so a typo cannot both pick the wrong words and misprint the
price.

**When neither the override nor the session asks for anything, the amount is
formatted with the shopper's own `Locale`** — their Region setting and their
explicit regional-format choices, which is what the SDK has always done. The
device's *language* list is not used to rebuild one, because it carries neither
of those: an `en_DE` phone shows `12,34 €` under English labels, and would have
shown `€12.34` if the language tag had been used instead.

`_` is read as `-` throughout, on both halves, so a merchant handing over
`Locale.current.identifier` and getting `fr_FR` gets French words and French
digits rather than one of each.

A well-formed tag for a language the SDK ships no strings for, such as `frr`,
gives English words and still formats the amount as itself.

| Override | Session | Words | Amount |
|---|---|---|---|
| — | — | English or the device's | the shopper's own `Locale` |
| — | `fr-CH` | French | Swiss French |
| `fr` | — | French | French |
| `de-AT` | — | English | Austrian |
| `français` | `de-DE` | English | German |

The region matters here where it does not for the words: `fr-CH` and `fr-FR` are
one language and two number formats.

## Overriding the words

Define any of these keys in your **own** app's `Localizable.strings` and your
wording replaces ours for that one label. Every key is prefixed `paycross_`, so
an override happens because you asked for it and never by accident.

**An explicit `locale:` does not switch overrides off.** They answer different
questions: one says which language, the other says which words. Your bundle is
searched first whatever language the sheet resolved to.

**Your overrides come out in the sheet's language, not the device's.** Your
`<language>.lproj` for whatever the sheet resolved to is read first, so an app
shipping English and French overrides gives the French ones to a French sheet
even on an English phone. Ship no `.lproj` for that language and your app's own
default wording is used instead, which is what an English-only app gets in both
languages.

Localizing the sheet into a language the SDK does not ship is the same mechanism:
supply the keys you want, in your app's `.lproj` for that language.

## Every key

`%@` marks a value the SDK substitutes at runtime. **An override of a key that
carries one must keep it**, or the card, amount or field name it names is lost.

Only a literal `%@` is substituted. Any other percent in your override — `%d`,
`%s`, `%1$@` — is left exactly as you wrote it and is never read as a format
specifier, so the worst a typo costs you is a label with a `%d` in it.

### The card form

| Key | What it paints | `%@` |
|---|---|---|
| `paycross_total` | Caption above the amount | |
| `paycross_pay_amount` | The Pay button | the formatted amount |
| `paycross_or_pay_with_card` | Separator between the Apple Pay button and the fields | |
| `paycross_cardholder_name` | Label above the cardholder name field | |
| `paycross_name_on_card` | Placeholder inside that field | |
| `paycross_card_number` | Label above the card number field | |
| `paycross_expiry_label` | Label above the expiry field | |
| `paycross_cvv` | Label above the security code field | |
| `paycross_save_this_card` | The toggle offering to store the card | |
| `paycross_keyboard_done` | Button above the numeric keypad | |

`paycross_expiry_label` is translated (`MM/YY` → `MM/AA`) but the field still
takes `MM/YY` digits in every language. It is a hint, not a format.

### Stored cards

| Key | What it paints | `%@` |
|---|---|---|
| `paycross_use_a_new_card` | The row that switches back to card entry | |
| `paycross_remove_card` | VoiceOver label on a row's delete button | the row, e.g. `Visa •••• 1111` |
| `paycross_remove_card_title` | Title of the delete confirmation | |
| `paycross_remove_card_message` | Body of that confirmation | the row being deleted |
| `paycross_remove_card_confirm` | The button that deletes | |
| `paycross_remove_card_failed` | Shown when the delete failed | |

### The sheet itself

| Key | What it paints |
|---|---|
| `paycross_payment` | Title of the sheet, and of the 3-D Secure screen over it |
| `paycross_cancel` | The cancel button, and the one on the 3-D Secure screen |
| `paycross_cancel_payment_title` | Title of the cancel confirmation |
| `paycross_cancel_payment_yes` | Confirms the cancellation |
| `paycross_cancel_payment_continue` | Dismisses it and keeps paying |
| `paycross_cancel_payment_message` | Body of the cancel confirmation |
| `paycross_session_expired` | Shown when the session can take no more payments |
| `paycross_processing` | VoiceOver announcement when a payment starts processing |
| `paycross_threeds_title` | VoiceOver name of the 3-D Secure screen over the sheet |

### Errors

| Key | What it paints | `%@` |
|---|---|---|
| `paycross_error_payment_failed` | Banner on the re-armed form after a retryable decline | |
| `paycross_error_network` | Banner when the submission never reached the server | |
| `paycross_error_submission_failed` | Banner when the server refused it and sent no sentence of its own | |
| `paycross_field_required` | A required server-driven field was left blank | the field's label |
| `paycross_field_invalid` | That field failed the server's pattern | the field's label |
| `paycross_field_max_length` | That field is longer than the server's `max_length` | the field's label, then the limit |

`paycross_field_max_length` is the one string the SDK ships that carries **two**
`%@`: the field's label first, then the limit. A translation that keeps only the
first still reads as a sentence and still leaves the shopper guessing how much
to delete, so keep both. Length is counted in UTF-16 code units, which is what
the Android SDK and the checkout page count, so one `max_length` means one limit
on every client.

All three of these are fallbacks. A `validation.messages` entry the checkout
session sends with the field — `required`, `pattern` or `max_length` — is
written for that one field and wins over the SDK's wording, in the language the
sheet resolved.

### Accessibility

| Key | What it paints | `%@` |
|---|---|---|
| `paycross_field_required_accessibility` | VoiceOver name of a required field: the four card fields and the server-driven fields marked required | the field's label |

Every field on the form is named to an assistive technology by the words of the
heading drawn above it, which for a server-driven field is the merchant's own
label and needs no key of its own. The heading element itself is hidden, because
it sits immediately before the control and would otherwise be a second stop
saying the same thing.

This one key is the wording around the name: the heading marks a required field
with a `*`, which VoiceOver either skips or spells out, so the spoken name
carries the word instead.

The server can send its own message for a field or a submission. When it does,
that message wins over both of ours. A field's own messages arrive in every
language the checkout renders and the sheet takes the one for the language it
resolved; a submission message is a single sentence and is shown as it was sent.

### Apple Pay

| Key | What it paints | `%@` |
|---|---|---|
| `paycross_apple_pay_not_configured` | The merchant has no Apple Pay merchant identifier | |
| `paycross_error_apple_pay_busy` | A second Apple Pay sheet was asked for while one was open | |
| `paycross_error_apple_pay_presentation` | Apple's sheet refused to present | the merchant identifier |
| `paycross_error_apple_pay_token` | Apple Pay returned a token the SDK could not read | |

`paycross_error_apple_pay_presentation` is written for whoever integrates the
SDK, not for a shopper: it names the app's Apple Pay entitlement and the merchant
identifier the SDK asked with. It is translated so no shopper meets raw English,
but the key still greps out of a French bug report.

## The strings the server draws

A field group's heading, each field's label and placeholder, each select option's
label and a field's own validation messages are rendered by the checkout API.
A select's placeholder is what its empty row draws before the shopper has chosen
anything; a field the API sends none for draws an em dash there.
They are not in either `.strings` file and `configure(locale:)` does not reword
them: they are the merchant's own copy, held by the API.

They arrive in every language the checkout renders, keyed by language tag, beside
the single value the API has always sent. The sheet reads the entry for the
language it resolved by the rule at the top of this page, so these strings and
the chrome around them are always in the same language. A session carrying only
the single value — every session minted before the API sent the maps — draws that
value whatever the language, which is what the sheet did for all of them before.

## Where these strings come from in the code

Most are looked up in the SwiftUI views through `L(key, englishFallback)`.

Six live in `PayCrossCore`, which is free of UIKit so it builds on Linux and
therefore cannot call `L` at all: `paycross_error_payment_failed`,
`paycross_error_network`, `paycross_error_submission_failed`,
`paycross_field_required`, `paycross_field_invalid` and
`paycross_field_max_length`. The sheet resolves those six on the main actor and
hands them to Core as a `FlowMessages` value before a payment starts.

One string on the sheet is never looked up here at all: the caption on the
toggle that offers an opt-in field group. That is the group's own heading, sent
by the checkout session in each language it renders, for the same reason a
field's label is — it names the merchant's group, in the merchant's words.
