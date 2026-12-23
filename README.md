# PayCross iOS SDK

Card payments, 3-D Secure v2, saved cards and Apple Pay for iOS, as a drop-in
sheet. Your app hands it a payment session token and gets a result back.

## Install

### Swift Package Manager

```swift
.package(
    url: "https://github.com/paycross/payment-ios-sdk.git",
    .upToNextMinor(from: "0.10.0")
)
```

Add `PayCross` to your app target; `PayCrossCore` comes along transitively.
Requires iOS 16 and Swift 6.

## Quickstart

```swift
PayCrossAPI.configure(environment: .production,
                      applePayMerchantIdentifier: "merchant.example.com")

let sheet = PaymentSheet(sessionToken: token)
switch await sheet.present(from: viewController) {
case .succeeded(let transactionID, _, _, let savedCardToken): …
case .failed(_, let recovery) where recovery.isRetryable: …
case .failed: …
case .pending(let transactionID, _): … // Outcome unknown. Check your server.
case .cancelled(let transactionID): … // Dismissed. It may still complete. Check your server.
}
```

## Results

- `.pending` means the outcome is unknown. It also follows a Pay that got no answer, even if a later, different Pay is declined, and a 3-D Secure cancel whose status could not be read or is not final.
- A 3-D Secure cancel while the bank still waits for the customer is `.cancelled`, and that payment may still complete.
- A token already expired when the sheet opens gives `.pending`, with a `nil` id if none is known. Ask your server, then create a new session if nothing was paid.
- A sheet reopened for the same session while the bank is still waiting shows the form, not the old challenge. Closing it without paying gives `.pending` with the transaction id.
- Check your server on `.pending`, on `.cancelled` and after an app restart.

## Failed attempts

`onFailedAttempt` reports each failed payment attempt, also when the sheet stays open for a retry.

```swift
let sheet = PaymentSheet(sessionToken: token)
sheet.onFailedAttempt = { attempt in
    log(attempt.transactionID, attempt.recovery)
}
let result = await sheet.present(from: viewController)
```

- It is called on the main actor for each payment attempt that fails while the sheet is open.
- It is not the outcome of the payment: the `PaymentResult` and your server's webhook decide. The webhook is the source of truth.
- Do not fulfil or cancel an order, create a new session, or present anything from it.
- Set it before `present(from:)`.
- Attempts are not delivered later if the app is killed.
- A refused Pay, or one that could not leave the phone, has no transaction id. An unanswered Pay is not reported.
- A reopened sheet can report the last failed attempt again, so deduplicate by transaction id.

## Apple Pay

Apple Pay is on by default. The button is shown when all of these hold:

- `applePayMerchantIdentifier` is set and not blank.
- The session has loaded.
- The device can pay with a card in Wallet on Visa, Mastercard, American Express, Discover or JCB.
- The session does not set `wallets.apple_pay` to `false`.

Your app needs the Apple Pay capability for that merchant identifier. The country is the session's `merchant_country`, and `US` when the session omits it. The payment token is sent as `wallet_token`.

## Privacy

Apple's privacy labels, as both `PrivacyInfo.xcprivacy` files declare them:

| Data type | What it covers | Linked to the user | Used for tracking | Purpose |
| --- | --- | --- | --- | --- |
| Payment Info | Card number, expiry, security code, or the Apple Pay token | Yes | No | App Functionality |
| Name | Cardholder name, and a name the merchant asks for in a field group | Yes | No | App Functionality |
| Email Address | Only when the merchant asks for it in a field group | Yes | No | App Functionality |
| Phone Number | Only when the merchant asks for it in a field group | Yes | No | App Functionality |
| Physical Address | Billing address, only when the merchant asks for it in a field group | Yes | No | App Functionality |
| Other Data Types | Device type, OS version and model, screen size, time zone, language | Yes | No | App Functionality |

The submit request carries these objects and keys:

| Object | Fields |
| --- | --- |
| Request | `session`, `payment_method`, `card`, `wallet_token`, `browser_info`, `field_groups` |
| card | `saved_uuid`, `cardholder_name`, `pan`, `expire_year`, `expire_month`, `cvv`, `save` |
| wallet_token | `type`, `data`, `merchant_identifier` |
| browser_info | `user_agent`, `screen_width`, `screen_height`, `color_depth`, `timezone_offset`, `language`, `accept_header`, `java_enabled`, `javascript_enabled`, `device_type`, `device_os`, `device_model` |

The IP address is not sent; the server reads it from the request.

- Requests go over HTTPS to `https://checkout.pay-cross.com/api` (`.production`) or `https://checkout.test-pay-cross.com/api` (`.sandbox`).
- The `User-Agent` header is `PayCross-iOS/<version>`.
- No card data is kept on the device, and nothing is logged. The one `print` is a DEBUG-only contrast check.
- The SDK does not use the IDFA, IDFV, location, contacts, network state or analytics.
- Required-reason API `NSPrivacyAccessedAPICategoryUserDefaults`, reason `CA92.1`: PayCrossCore reads the device language list and writes nothing.

Merchant field groups can carry name, email, phone and billing address. They are sent under `field_groups` only when the merchant configures them.

## Accessibility

The payment sheet is designed to meet WCAG 2.1 level AA. That is a design goal checked by automated tests, not a certification.

- Cardholder Name, Card Number, MM/YY and CVV are spoken as `<label>, required`. Amount and group titles are headings.
- The saved-card radio glyph is hidden, and saved-card rows are at least 44 pt tall.
- The Apple Pay button says it is unavailable while a payment runs.
- The 3-D Secure screen is named "Card verification"; its opening and closing are announced, and its fingerprint step is hidden.
- "Processing payment..." is announced while a payment runs.
- The banner icon is hidden, and confirmation dialogs announce when they appear and when they go.
- Default colours meet 4.5:1 for text and 3:1 for borders, in light and dark mode. Merchant colours are not checked.

Not covered: the bank's 3-D Secure page and Apple's payment sheet.

## Documentation

- **[iOS guide](https://developers.pay-cross.com/guides/ios/)** — appearance, languages,
  saved cards, Apple Pay, test identifiers, accessibility and privacy labels.
- **API reference** —
  [`PayCross`](https://developers.pay-cross.com/reference/ios/paycross/documentation/paycross/) and
  [`PayCrossCore`](https://developers.pay-cross.com/reference/ios/paycrosscore/documentation/paycrosscore/).
- **[Changelog](https://developers.pay-cross.com/resources/changelogs/ios/)** —
  built from this repo's [`CHANGELOG.md`](CHANGELOG.md) at the latest released version.
- **[Support](https://developers.pay-cross.com/resources/support/)** — questions go to support@pay-cross.com.

Why the package is split in two, how to build it, and where it diverges from
Android on purpose are in [`docs/internal/DESIGN.md`](docs/internal/DESIGN.md).

## Contributing and security

`swift build` and `swift test` run on Linux without Xcode. Report a
vulnerability the way [`SECURITY.md`](SECURITY.md) describes, never as a public
issue.
