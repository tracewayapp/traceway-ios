# Traceway iOS SDK

Error tracking, session context and session replay for iOS apps, built on the
official [OpenTelemetry Swift](https://github.com/open-telemetry/opentelemetry-swift)
SDK. Exceptions and crashes arrive with their stack traces, the breadcrumbs
that led up to them and, with replay on (the default), a wireframe replay of the
last seconds on screen.
What is collected is controlled from the Traceway dashboard over
[OpAMP](https://opentelemetry.io/docs/specs/opamp/), per app version, user or
device, without a release.

Needs a Traceway server with OTLP/OpAMP support for iOS projects (Traceway
Cloud has it); on an older server stay on 0.1.x (see
[Migrating from 0.1.x](#migrating-from-01x)).

## Features

- Uncaught `NSException`s and fatal signals (Swift traps, `fatalError`, bad
  memory access, stack overflows), symbolicated server-side from your
  uploaded dSYMs
- **Exit reasons**: crashes MetricKit saw that the in-process handlers could
  not record, watchdog terminations (`0x8badf00d`), and a count of likely
  out-of-memory exits
- **App hangs as issues**: a main thread blocked for 2 s is an `AppHang`
  issue with the main thread's stack, also when the hang ended the app
- **Log capture**: what the app logs with `NSLog`, `os_log` and `Logger`
  (iOS 15+), and `print` output when you opt in
- **OpenTelemetry inside**: every record is an OpenTelemetry log record or span
  made with `opentelemetry-swift`, and leaves through its OTLP/HTTP exporters
- **Ring buffer**: logs, requests, navigation, taps and custom events stay on
  the device and are uploaded only when something goes wrong
- **Remote config over OpAMP**: signal modes, sample rates, triggers and
  captures from the project's **Data Collection** page; or the same settings
  in the app with `collection:`
- **Captures on demand**, from the dashboard or from a recording trigger on the
  device (a journey of taps, screens and log lines)
- **Wireframe session replay**: the view hierarchy recorded as an HTML
  wireframe and replayed in the dashboard's rrweb player; small, cheap, and
  never a screenshot. The pictures image views show can be included, on
  Wi-Fi only or always, set from the dashboard
- **Taps that name the view**: every tap is recorded with a CSS-like selector
  (`UIButton#pay`, `UIButton[text="Delete"]`, a SwiftUI view's
  `.tracewayIdentifier("pay")`) that click steps of recording triggers match
- **Issues with their screen**: exceptions and messages carry the screen, its
  route template, the screen before it and the window size
- **Interactions**: a span for one user action (`checkout`) that the requests
  and issues inside it belong to
- **App performance metrics**: app start, screen display times, slow and
  frozen frames, hangs, crashes, memory and requests as OTLP metrics, with the
  Android and Flutter SDKs' names, plus metrics of your own
- Network requests as client spans with the official URLSession
  instrumentation, and W3C `traceparent` propagation to your backend
- Sessions, with the breadcrumb timeline of each one
- **Any OpenTelemetry backend**: send logs, spans and metrics to an OpenTelemetry
  Collector, Grafana, Honeycomb or any OTLP/HTTP receiver, next to Traceway or
  without it
- Telemetry that failed to send is kept on disk (up to 200 batches, for a
  day) and retried with a backoff: 10 s after a failure, doubling to 5 minutes,
  or as long as the server's `Retry-After` asks; issues are written to disk
  before they are sent

## Requirements

- iOS 13.0+
- Xcode 26.4+ (Swift 6.3). The OpenTelemetry Swift packages need Swift 6, and
  the `swift-log` release SwiftPM resolves for them needs the Swift 6.3
  compiler.
- Works in Swift 6 language mode without `@preconcurrency`: the SDK's types are
  `Sendable`, `beforeCapture` is a `@Sendable` closure, and an interaction's
  async `run` stays on the caller's actor.

## Installation

In Xcode: **File → Add Package Dependencies…**, enter
`https://github.com/tracewayapp/traceway-ios`, choose the Dependency Rule
**Up to Next Major Version** from 2.2.0, and add the **Traceway** library to
your app target.

In a `Package.swift`:

```swift
.package(url: "https://github.com/tracewayapp/traceway-ios.git", from: "2.3.0"),
```

The package identity is `traceway-ios` and the library product is `Traceway`,
so a target needs the explicit form:

```swift
.target(
    name: "MyApp",
    dependencies: [.product(name: "Traceway", package: "traceway-ios")]
),
```

The package brings in
`opentelemetry-swift-core`, `opentelemetry-swift` and `swift-protobuf`;
SwiftPM also resolves (but does not build) the gRPC and NIO packages
`opentelemetry-swift` declares.

## Quick start

Start the SDK as early as possible: in your `App` initializer (SwiftUI) or
`application(_:didFinishLaunchingWithOptions:)` (UIKit). These are the three
pieces the project's Connection page shows.

**1. `Traceway.xcconfig`**, with the project token. Keep it out of version
control, and set it as the app target's configuration file (Project → Info →
Configurations), or `#include? "Traceway.xcconfig"` from the one you use:

```
// "//" starts a comment here, so a URL is written as https:/$()/host.
TRACEWAY_TOKEN = YOUR_TOKEN
```

**2. `Info.plist`** passes the build setting to the app:

```xml
<key>TracewayToken</key>
<string>$(TRACEWAY_TOKEN)</string>
```

**3. Start the SDK**, reading it:

```swift
import SwiftUI
import Traceway

@main
struct MyApp: App {
    init() {
        let info = Bundle.main.infoDictionary
        Traceway.initialize(
            token: info?["TracewayToken"] as? String ?? "",
            options: TracewayOptions(
                screenCapture: true
            )
        )
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
```

The token is on the project's Connection page. It goes to Traceway Cloud
(`https://cloud.tracewayapp.com`); a self-hosted server adds
`baseUrl: info?["TracewayURL"] as? String ?? ""`, with
`TRACEWAY_URL = https:/$()/traceway.mycompany.com` in `Traceway.xcconfig` and
`<key>TracewayURL</key><string>$(TRACEWAY_URL)</string>` in `Info.plist`. A
`baseUrl` without a scheme gets `https://`, and a blank one is Traceway Cloud.

Settings the SDK cannot use do not take the app down: `initialize` returns
nil, logs one `[Traceway] not started: …` line saying why (an empty token, a
URL that is not HTTP(S)), and the app runs without the SDK. Without a token at
all, it can run [standalone](#standalone-without-traceway), sending only to
another OpenTelemetry provider.

UIKit view controllers are recorded as screens without code. A SwiftUI app
names its screens: add `.tracewayScreen("/home")` to each screen's root view,
or call `Traceway.recordNavigation` from your router (see
[Naming screens](#naming-screens)). Without it, issues carry no screen.

`initialize` does not hold up the launch. On the calling thread it installs
the crash and exception handlers and the UIKit hooks, and makes the tracer;
then it returns. Reading the SDK's state and what earlier runs left (their
crashes, a fatal hang, unsent records) and setting up the uploads happen on
the SDK's own queue. What the app records right after `initialize` is handled
after that start, in order, so nothing is lost; `Traceway.tracer` and
interactions work right away. `Traceway.currentSessionId` and
`Traceway.instanceId` are the only calls that wait for the start, and only
when they are read before it is done.

**Check it**: run the app with `TracewayOptions(debug: true)` and call
`Traceway.captureMessage("Traceway works")`. It shows under **Issues** within
seconds, and the Xcode console logs `[Traceway] started (2.2.0) for
https://cloud.tracewayapp.com: …`. Without `debug`, the console still says
when the token is rejected, when the server does not take iOS 2.x telemetry,
and when a call came before `initialize`.

## Manual capture

### Errors and messages

```swift
do {
    try checkout()
} catch {
    Traceway.captureException(error, attributes: ["order": order.id])
}

Traceway.captureMessage("User completed checkout")
```

Both are issues (signals `errors` and `messages`) and stream at once. Each
carries the screen it happened on: `app.screen.name`, `app.screen.route` (see
[Naming screens](#naming-screens)), `app.screen.previous`,
`app.screen.duration_ms` (how long the screen had been shown) and `viewport`
(the window size in points, `390x844`). An exception carries the stack of the
caller.

Network noise is not reported: `TracewayOptions.defaultIgnoreErrors` drops URL
errors -1001 (timed out), -1003 (host not found), -1004 (cannot connect),
-1005 (connection lost) and -1009 (offline), "The network connection was
lost", "The Internet connection appears to be offline", and anything matching
`/timeout/i`, `/status code (of )?4\d{2}/` or `/failed: 4\d{2}/`. Patterns
match the first line `Type: message` (an `NSError` is
`NSURLErrorDomain: The request timed out. (code -1001)`), never the stack.
`ignoreErrors` replaces the list; `beforeCapture` sees every issue and drops
it by returning false:

```swift
TracewayOptions(
    ignoreErrors: TracewayOptions.defaultIgnoreErrors + ["CancellationError", .regex(#"^Shop\.Retry"#)],
    beforeCapture: { captured in
        // captured.error, .type, .message, .isMessage, .attributes, .stackTrace
        captured.attributes["app.screen.name"] != "/debug"
    }
)
```

A string matches as a substring, `.regex` with search semantics. A
`beforeCapture` that throws keeps the issue (and logs why with `debug`). Crashes
(uncaught `NSException`s and the fatal signals the signal handler recorded) end
the process, are always reported and pass through neither.

### Logs

```swift
Traceway.log("Loaded 12 items")
Traceway.log("Cache miss", level: .warn, attributes: ["cache": "images"])
```

A log line is an OpenTelemetry log record without an event name (signal
`console`), with the severity of its `TracewayLogLevel` (`trace`, `debug`,
`info`, `warn`, `error`, `fatal`), `log.source: api` and your attributes. The
console's `minSeverity` setting (`info` by default) drops lines below it.

#### Automatic log capture

On iOS 15 and later the SDK also reads what the app itself logs through the
unified log (`NSLog`, `os_log`, `Logger`), with
`OSLogStore(scope: .currentProcessIdentifier)`. The SDK polls once a minute.
With `recordAllSessions: true`, the first poll runs after 15 seconds so
short sessions can send startup logs while the app is still active.
Later polls keep the one-minute interval. The SDK also reads the log
when the app goes to the background and before recording an exception.
A `captureMessage` does not wait for a read.

An exception waits at most half a second for that read, and
exceptions captured while a read runs share it; lines found later still go
out as breadcrumbs. The background flush can wait up to three seconds for
the same read before handing off pending records and ending its background
task. If the OS suspends or kills the process before the read finishes,
unread lines can be lost. Each line is a console record with `log.source: oslog`, its
level as severity (`debug`, `info` for info and notice, `error`, `fatal` for
a fault) and `oslog.subsystem` / `oslog.category` when set. The system
frameworks' entries (`com.apple.*` subsystems) and the SDK's own lines are
left out; a line keeps at most 16 KiB, a read at most the newest 1,000 lines
(both hold while the log is read, so a burst never sits in memory whole).

`print` does not reach the unified log. With `captureStdout: true` the SDK
tees standard output and standard error: file descriptors 1 and 2 point at a
pipe, a thread of the SDK writes every byte to the original destination
first and then records each line (`log.source: stdout`, severity `info`;
`stderr`, severity `error`). It never holds the writer up: lines wait on a
queue of their own, at most 1,000 at a time, and past that they are dropped
(never the bytes). Off by default, as it redirects the process's
descriptors; standard output becomes line buffered. Shutdown restores both
descriptors, except one the app has pointed somewhere else itself since
(`freopen`, `dup2`): that one is left as the app set it. A later client must
opt in again to collect new lines.

All of it is the `console` signal: the remote `signals.console` settings
(mode, `minSeverity`, `sampleRate`) apply exactly as to `Traceway.log`, and
`captureLogs: false` turns all of it off. While the console is off the
unified log is not read at all, and what the app logged meanwhile is not read
when the console comes back on either.

If logs disappear during a burst, check Issues for
`traceway.review.reason=client_log_rate_limit`. Traceway limits ordinary
records per project and client IP, so devices sharing an IP can use the
same allowance. The issue shows the server’s limit in
`traceway.logs.limit_30s` and the number dropped from the triggering
batch in `traceway.logs.dropped`. The SDK does not retry a partially
accepted batch.

### Actions and events

```swift
// A named product event; triggers can match it by name.
Traceway.track("checkout_failed", attributes: ["reason": "card_declined"])

// A breadcrumb for the session timeline.
Traceway.recordAction(category: "cart", name: "add_item", data: ["sku": "SKU-123"])
```

`track` values that are strings, booleans and numbers keep their type.
`recordAction` sends `traceway.action.category`, `traceway.action.name` and
`traceway.action.data` (the data as JSON).

### Attributes and users

```swift
// Attached to every later record, and usable to target this user from the
// dashboard.
Traceway.setAttribute("user.id", user.id)
Traceway.setAttributes(["plan": "pro", "cohort": "early-access"])
Traceway.removeAttribute("cohort")
Traceway.clearAttributes()

// Send what is ready now.
Traceway.flush(timeout: 5)
```

There is no `setUser`: `user.id` is an attribute like any other. At most 64
attributes are kept. `Traceway.instanceId` (`service.instance.id`) and
`Traceway.currentSessionId` (`session.id`) name this installation and session.

A session ends after 15 minutes of inactivity or one hour in total. Leaving
the foreground counts as the last activity of a session that is still open.
Returning or restarting within both limits resumes the session.

With session reporting enabled, `Traceway.flush` and a move to the
background send `traceway.session.update` when the counters or global
attributes have changed. This includes removing `user.id` on sign-out.
With `persistToDisk` enabled, the SDK saves session attributes and counters
with the memory peak. If the process dies and the session expires, a launch
within 24 hours of its end can close it with `session.end` and its own saved
attributes. Keep secrets out of global attributes.

With `sessions: false`, the SDK keeps a session ID to correlate other
enabled signals and discards the saved session event. Turning reporting
back on at a later launch starts a fresh session, even inside the
inactivity window.

### Interactions

```swift
let checkout = Traceway.startInteraction("checkout", attributes: ["cart.items": cart.count])
do {
    try await checkout.run { try await api.placeOrder(cart) }
} catch {
    checkout.captureException(error)
}
checkout.end()
```

An interaction is a span (`traceway.interaction: true`, signal `custom`).
Requests started in its `run` are its child spans, and the exceptions,
messages and logs recorded there carry its trace and span id. An exception
captured through it, or `end(failed: true)`, marks it failed; a failed
interaction is sent with its exception, so the issue links to its trace, and
one that succeeds waits in the buffer like other spans. One started inside
another's `run` is its child; `traceId` and `spanId` name it. The async `run`
runs on the caller's actor (from a `@MainActor` view model it stays on the
main actor). Before `initialize` it records nothing and `run` still runs its
code.

### Your own spans

`Traceway.tracer` is the SDK's OpenTelemetry tracer (an `OpenTelemetryApi`
`Tracer`, nil before `initialize` and after `shutdown`). Its spans go through
Traceway with the session id and are children of the interaction whose `run`
they start in:

```swift
let span = Traceway.tracer?.spanBuilder(spanName: "render-invoice").startSpan()
defer { span?.end() }
```

Traceway never registers itself as the global OpenTelemetry
(`OpenTelemetry.instance`): an app with its own OpenTelemetry setup keeps it,
untouched, and what libraries record through the global providers is not
sent to Traceway.

## How collection works

Every record belongs to a *signal*, and each signal has a mode:

| Mode | Meaning |
|------|---------|
| `stream` | sent as soon as it is produced |
| `buffer` | kept in a ring buffer on the device (2 MiB / 10 minutes by default) until a trigger or a capture uploads it |
| `off` | dropped |

| Signal | Source | Default |
|--------|--------|---------|
| `errors` | crashes, uncaught `NSException`s, `Traceway.captureException` | stream |
| `messages` | `Traceway.captureMessage` | stream |
| `console` | `Traceway.log`, `NSLog` / `os_log` / `Logger` (iOS 15+), `print` with `captureStdout` | buffer |
| `network` | URLSession requests (client spans) | buffer |
| `navigation` | view controllers appearing, `Traceway.recordNavigation`, `.tracewayScreen` | buffer |
| `userActions` | taps (`browser.user_action.click`) | buffer |
| `custom` | `Traceway.recordAction`, `Traceway.track`, interactions, your own spans | buffer |
| replay | wireframe screen recording | buffer |

The built-in trigger fires on every exception: it uploads the buffered
breadcrumbs of the last 10 minutes and the replay of the last 30 seconds, at
most the frames the replay ring holds (`maxBufferFrames`). The exception is
handed to the exporter before those breadcrumbs, so a server that limits log
records per address admits it first. An app that never
throws sends only its session and control records (`session.start`,
`session.end`, `traceway.session.update`, `traceway.config.applied`) and its
metrics. Clips are rationed to one per 5
seconds and 20 per session; breadcrumbs are still sent for the exceptions in
between. Identical errors within a second collapse into one, and at most 60
errors a minute are sent; the next one carries `traceway.error.suppressed_count`.
A crash, and an issue of an earlier run, is never held to these two limits.

`recordAllSessions: true` streams every breadcrumb signal and the replay
instead. The signal names, modes, triggers and limits are the browser and
Flutter SDKs', so one rule can target all of them.

When the SDK drops data (the session's replay budget is used up, errors were
suppressed, replay segments failed to upload) it sends a
`traceway.collection.health` record with the counts, at most once a second at
first and backing off to once every five minutes; the session's first one
also updates the session.

A server that refuses the token or the address (HTTP 401, 403 or 404) is not
asked again with every batch: the refused batch is dropped, and for 1 minute
nothing is sent to that endpoint, and what would have been is dropped as the
refused batch was. The first upload after the pause shows whether the server
takes them again: each further refusal in a row doubles the pause, up to 30
minutes, and the first upload the server takes ends it. Logs, spans, metrics
and replay uploads each pause on their own. Batches already queued on disk
wait there, and a crash is still written to disk for a later upload. With
`debug` the console says it once per endpoint.

## Remote config

The SDK polls the server over OpAMP (plain HTTP, protobuf): at start, at the
interval the server sets (5 minutes by default, 60 seconds while a capture
targets the device), when the app returns to the foreground, and about 2
seconds after `Traceway.setAttribute` or a new session.
It applies the collection settings defined under **Project → Data Collection**:
signal modes and sample rates, buffer sizes, replay settings, extra triggers
and on-demand captures of one user or device.

- The `capture*` options (`captureMetrics` included), `screenCapture`,
  `replayImages` and `sessions` are **ceilings**: remote settings can lower
  what is collected but never raise it. With `captureNetwork: false` no rule
  can turn network capture on, and with `screenCapture: false` no rule,
  capture or trigger can record replay. `sampleRate`, `baselineSampleRate` and `recordAllSessions` are
  defaults a rule can change either way.
- The last applied settings are cached, so they are in effect from the first
  moment of the next start.
- `remoteConfig: false` never polls; standalone (no token) the SDK never polls
  either.

### Local config

`collection:` takes the same settings document a rule holds and lays it over
the built-in defaults. With `remoteConfig: true` the server's rules apply on
top of it; with `remoteConfig: false` it is the whole policy.

```swift
Traceway.initialize(
    token: token,
    options: TracewayOptions(
        screenCapture: true,
        collection: [
            "signals": ["network": ["mode": "stream"]],
            "replay": ["images": "always"],
            "buffer": ["maxAgeSeconds": 300],
            "triggers": [[
                "id": "checkout-failed-twice",
                "steps": [[
                    "match": ["key": "event.name", "op": "eq", "value": "checkout_failed"],
                    "count": 2, "periodSeconds": 60,
                ]],
                "actions": [[
                    "type": "capture", "durationSeconds": 300, "lookbackSeconds": 120, "replay": true,
                ]],
            ]],
        ],
        remoteConfig: false
    )
)
```

Values must be JSON types (strings, numbers, booleans, arrays and
dictionaries). A document that is not an object, or names another
`schemaVersion`, is ignored with a console warning, and the defaults apply; in
a valid one, unknown fields and malformed values are skipped one by one.

## Captures

A capture uploads what the device holds from its lookback window and then
streams the selected signals, and the replay when it asks for it, until it
ends. Records sent while a capture from the dashboard runs carry its id
(`traceway.capture.ids`).

- **From the dashboard**: the Capture button on a session or issue targets one
  installation (`service.instance.id`, see `Traceway.instanceId`), user
  (`user.id`) or session. The device starts it at its next poll.
- **From a trigger** (`{"type": "capture", ...}`): started on the device the
  moment the trigger fires. It survives app restarts until it ends; firing
  again only extends it.

While a capture streams replay, the recording leaves as consecutive segments
of 5 to 10 seconds that each start with a full snapshot. A window in which
nothing was recorded (the screen at rest and untouched) uploads nothing: a
still screen costs its first segment and then no data until it changes, is
touched or the app goes to the background (the replay shows it away), and the
segment after the pause starts with a full snapshot again, so it plays alone. An exception during a streaming capture still gets a clip
of its own.

### Recording triggers

Journeys of taps, screens and logs:

| Step | Matches |
|------|---------|
| `{"event": {"type": "click", "value": "<selector>"}}` | a tap on a view the selector matches, or inside one |
| `{"event": {"type": "navigation", "value": "/orders/{id}"}}` | arriving at a screen; `{id}` is one non-empty segment |
| `{"event": {"type": "log", "value": "Profile loaded", "mode": "contains"}}` | a `Traceway.log` line or a `captureMessage` (`exact` by default) |

Hover steps never match on iOS. Steps match in order, each within its
`withinSeconds` of the previous one; progress survives an app restart within
the session.

### Naming views

A click step takes a selector in CSS syntax. When a finger lifts, the SDK finds
the view it touched (the view UIKit's hit-testing returns and, below it, the
topmost visible subview under the finger, since labels and image views do not
take touches) and runs the selector over that view and its superviews up to the
window. A tap matches when the view under the finger or any superview matches,
the way a browser click matches its target or an ancestor. A tap lifts within
10 points of where it went down and before UIKit's long-press duration of
0.5 seconds.

| Selector | Matches a view that |
|----------|---------------------|
| `UIButton`, `CheckoutButton` | is of that class: module and generic arguments left out (`Shop.CheckoutButton<Int>` is `CheckoutButton`), any case; `*` is any view |
| `#pay` | has `accessibilityIdentifier` `pay` |
| `.button` | has that role, from its accessibility traits or its class: `button`, `link`, `header`, `image` (also any `UIImageView`), `textField` (`UITextField`, `UITextView`, the search field trait), `slider` (`UISlider`, the adjustable trait), `toggle` (`UISwitch`, iOS 17's toggle button trait), `selected` |
| `[key="42"]` | has `tag` 42 |
| `[identifier="pay"]` | has that `accessibilityIdentifier` |
| `[label="Delete"]` | has that `accessibilityLabel`: its own, else the first one directly below it while each view down there has a single subview (an icon button's image view) |
| `[text="Pay"]` | shows that text: a label's text or a button's title, else that of up to three labels under it joined by a space; never what is typed into a text field or text view |
| `[type="_Private"]` | is of a class that cannot be written as a tag |

```swift
payButton.accessibilityIdentifier = "pay"     // #pay, UIButton#pay
deleteButton.accessibilityLabel = "Delete"    // UIButton[label="Delete"]
payButton.setTitle("Pay now", for: .normal)   // UIButton[text="Pay now"]
cartView.accessibilityIdentifier = "cart"     // #cart UIButton: a button inside it

// SwiftUI
Button("Pay now") { pay() }
    .tracewayIdentifier("pay")                // #pay
```

- Attribute values take `=`, `^=` (starts with), `$=` (ends with), `*=`
  (contains), `~=` (one of its words) and `|=`. Quote a value that is not a
  plain name.
- A selector is at most 256 characters and cannot contain `:`, `,` or `\`,
  also inside a quoted value (the dashboard refuses it): pseudo-classes and
  selector lists are not available.
- Combinators are descendant (space), child (`>`), adjacent (`+`) and general
  (`~`) sibling, over the view hierarchy (siblings are subviews of the same
  superview, in order). A `UIButton` holds its title in a label and, with a
  configuration, background views: use `#cart UIButton`, not `>`, across them.
- Text-based selectors break when the copy changes or the app is localized;
  `accessibilityIdentifier`s, the handles UI tests already use, are stable.
- **SwiftUI** controls have no views of their own, and `.accessibilityIdentifier`
  on a SwiftUI view cannot be read: name them with `.tracewayIdentifier(_:)`.
  A tap inside a view named so is recorded as `#pay` (the innermost named view
  under the finger wins), and `#pay` or `[identifier="pay"]` match it.
  Without it, a tap on a SwiftUI control names the hosting view.
  `UIViewRepresentable` views are views like any other.
- `captureUserActions: false` turns taps, and click steps, off.

Every tap is recorded as `browser.user_action.click` with the selector of the
view that handled it (`browser.css_selector`), shown in a session's **Actions**:
copy it into a click step as it is, since the SDK only records a selector it
checked against the tapped view. The view that handled the tap is the nearest
control above the finger (a `UIControl`, a table or collection view cell, or a
view with its own tap or long-press recognizer; a view controller's root view
does not count), else the nearest label or image view, else the view under the
finger. Its selector is the first of these that exists and matches: an
`accessibilityIdentifier` (its own, a wrapper's up to six levels above, or one
inside it), its `tag`, the text it shows (up to 40 characters), its label, a
role, the class with the nearest identified superview in front
(`#cart UIButton`), and the class alone. The record also carries
`browser.tag_name`, `app.widget.name`, `app.widget.id`, `app.widget.text`,
`app.widget.label`, `app.screen.coordinate.x`, `app.screen.coordinate.y` and
`app.screen.name`. Text and labels inside a privacy mask or a secure text field
are never sent.

### Naming screens

A view controller that appears is recorded as `/` and its class name
(`/CheckoutViewController`). A `UIHostingController(rootView: ContentView())`
the app creates itself is recorded as its root view (`/ContentView`), but a
SwiftUI `App`'s window holds an `AnyView`, and `NavigationStack` and sheets use
SwiftUI's own controllers, so **a SwiftUI app records no screens by itself**:
its issues carry no screen and its screen metrics stay empty until it names
them (with `debug`, the console says so once). Containers (navigation, tab,
split and page controllers), child view controllers and the system's own
controllers are not screens.

SwiftUI views and routers report their screens themselves:

```swift
CheckoutView()
    .tracewayScreen("/checkout")

OrderView(order: order)
    .tracewayScreen("/orders/\(order.id)", route: "/orders/:id")

// or anywhere, with the route template when the router knows it:
Traceway.recordNavigation("/orders/\(order.id)", action: "push", from: "/orders", route: "/orders/:id")

// the route template of the current screen, until the next screen:
Traceway.setRoute("/orders/:id")
```

`.tracewayScreen` records a `push` the first time its view appears and a `pop`
when it comes back (after the screen on top of it closed), from the screen
shown before. Once any view is named this way, hosting controllers are no
longer recorded as screens of their own, so an explicit name is never
replaced by the hosting controller's a moment later. `route` is the template
the path was made from (`/orders/:id`, as the other Traceway SDKs write it):
passing it is the same as calling `setRoute(_:)` right after the navigation.

A navigation is a `browser.navigation` record with `url.full`,
`navigation.action` (`push`, `pop` or `replace`), `browser.navigation.type`,
`navigation.to`, `navigation.from`, `app.screen.name` and, while a route
template is set, `app.screen.route`. Issues carry the route too, and metrics
group the screen's display times, frames and hangs by it.
`recordNavigation(path, action: "remove")` records that a screen was taken
away without the user arriving anywhere, as on the other Traceway SDKs: the
record has an empty `url.full` and no `navigation.to`, and the current screen,
its route and the screen metrics stay as they are.

## Session replay

Session replay is on by default (`screenCapture` is `true`). The frames stay
on the device until an exception uploads the last of them as its clip, or a
capture, trigger or Data Collection rule streams the session. Recording still
costs capture work on the device when nothing is uploaded. To turn replay off,
so that no rule can turn it back on:

```swift
TracewayOptions(screenCapture: false)
```

### Wireframe

The replay is a wireframe only: no screenshot and no video of the screen is
ever recorded. When something on screen may have changed, at most `fps` times
a second (5 by default, at most 5) and less often when captures fall behind,
the SDK walks the app's
windows at the end of a run-loop pass and turns what they show into HTML;
the rest of the work runs off the main thread. A screen appearing, a pause in
typing (300 ms) and a scroll coming to rest get a capture at once, whatever
the pace. The SDK hears of a change from a layer property that changes,
layout, drawing, an animation added to a layer, or a touch. A layer changed
with its actions disabled (`CATransaction.setDisableActions(true)`, as a
progress ring or a chart updated from a timer may do) tells it nothing:
that change is in the replay with the next one that does, not at its own
time. The walks take at most 100 ms of the main thread a second: a walk
starts only while those of the last second took less, one walk reads at most
3,000 views (a larger screen is recorded cut off there), and a walk that
still took longer is paid back before the next one, so a 300 ms walk is
followed by none for three seconds. Views with their background
colors, gradients, corners, borders, shadows, opacity, clipping, transforms
and scroll positions; labels with their font size, weight, style and color,
alignment, line breaking and rich text runs; buttons, text fields and text
views; switches, sliders, segmented controls, steppers, progress views, page
controls and activity indicators drawn from their state; shape and text
layers. SF Symbols and template images keep their shape (monochrome symbols
in their tint, palette and multicolor symbols in their own colors). iOS 26's
Liquid Glass bars, buttons, alerts and sheets are drawn as frosted shapes.
What changes from one frame to the next becomes an rrweb mutation, so the
dashboard replays the session with the same player as a browser session,
taps and drags included. A frame is kept only when the screen changed.

- **Small and cheap.** No screen pixels are read: a clip or segment is JSON,
  from a few kilobytes for a simple screen to tens of kilobytes for a busy
  one (it opens with a full snapshot of the screen), gzipped for the upload,
  plus the pictures when they are included.
- **Not pixel-exact.** Text is drawn in the browser's system font, images are
  placeholders unless pictures are included, views that draw themselves
  (`draw(_:)`) are dashed outlines, and web views, maps, video, camera and
  Metal views are labeled placeholders.
- **SwiftUI** draws most of its content without views of its own. Its colors,
  shapes, gradients and symbols are recorded from its layers, and the UIKit
  controls it hosts as UIKit. Its text is readable only through accessibility,
  which iOS fills in while an assistive technology (VoiceOver, Voice Control,
  Switch Control) runs; otherwise each `Text` is a neutral bar where its lines
  are, the way masked text would be.
- **Privacy.** Text typed into fields is replaced with `*` unless remote
  settings set `replay.maskAllInputs: false`; secure fields always show
  bullets. The keyboard is a plain box, never its keys, and touches on it
  are recorded neither in the replay nor as taps. When remote settings turn
  `replay.maskAllInputs` back on or make `replay.images` stricter (`always`
  to `wifi` or `off`, `wifi` to `off`), the frames recorded before are
  dropped with the clips made of them that have not been sent yet, and the
  screen is captured again at once.

How well each kind of view converts is checked on every CI run by the
wireframe gallery (see [Testing](#testing)). [Docs/Wireframe.md](Docs/Wireframe.md)
describes the pipeline, node ids, stylesheet and limits.

Clips follow the same rules as breadcrumbs: the last `maxBufferFrames` frames
stay on the device, an exception uploads the clip of the last 30 seconds, and
captures stream the session as segments. A session uploads at most 50 MiB and
10,000 rrweb events of replay.

### Images

The pictures `UIImageView`s show, and the image layers SwiftUI uses for
photos, can be part of the replay. Never a screenshot of the window: only the
bitmap the view shows, downscaled to its displayed size (one pixel per
point): an opaque picture as JPEG at quality 0.45, at most 384 pixels a
side; one with see-through pixels always as PNG (a JPEG would replay it as a
black or white box), at most 192 pixels a side; at most 48 KiB each (else
tried once at half size, then dropped). A session sends at most 4 MiB of
pictures; past that, new ones stay placeholders. What counts are the
pictures that leave the device: a picture is counted once per session, the
first time a clip or segment that carries it is taken for upload, and not
when it is encoded, so a session that only buffers still has its whole
allowance when an error uploads a clip. It is not a cap on the bytes
uploaded: a counted picture is sent again in every clip and segment that
shows it, within the 128 KiB a clip allows and the 50 MiB a session
uploads. A capture holds up
to 128 pictures; a new one past that replaces the one shown longest ago. A picture
seen for the first time is encoded off the main thread: the frame that first
shows it has the placeholder, a later one the picture. Cells showing the same
picture share its style rule. Each playable clip or streamed segment allows
128 KiB of serialized PNG and JPEG data URLs, including glyphs. Every copy in a
snapshot or update counts. A clip carries the rules of the pictures it shows,
from its first frame on, not those of every picture still lingering from
earlier screens. Where a streamed segment would pass the limit (a grid being
scrolled), it ends at that frame and the next segment, with its own
allowance, starts there. A clip that still exceeds the limit (a single screen
with more pictures than that) contains the wireframe layout, text and
interactions with placeholders for its raster images.

| `replay.images` (setting) | Pictures |
|---|---|
| `off` | never: images are placeholders |
| `wifi` (default) | on an unmetered connection: not cellular, a personal hotspot or Low Data Mode |
| `always` | on any connection |

Set it in a rule's Signals tab on the dashboard, or in `collection`
(`"replay": ["images": "always"]`). `TracewayOptions.replayImages` (`.always`
by default) is the ceiling: `.off` keeps every image a placeholder whatever
the rules say. The connection is checked for each frame. Only pictures follow
the connection: everything else the SDK uploads (issues, logs, spans,
metrics, the replay's wireframe, the config poll) goes out on any connection,
cellular and Low Data Mode included. Images under a
traceway mask are never included, also while an animation (a push, a pop, a
sheet) moves the masked content. Session events carry `traceway.replay.images`
(the policy at session start) and `traceway.replay.image_bytes`.

### Privacy masks

```swift
// UIKit
cardNumberLabel.tracewayMask = .blank()          // a black box, nothing inside recorded
profileView.tracewayMask = .blur                 // layout kept, text as *, images as placeholders

// UIKit, without code (or in Interface Builder's Identity inspector)
balanceView.accessibilityIdentifier = "traceway-mask"    // as .blur
pinView.accessibilityIdentifier = "traceway-blank"       // as .blank()

// SwiftUI
Text(card.number).tracewayMask(.blank(color: .gray))
ProfileView().tracewayMask()                     // .blur
```

A masked view's text and label are also left out of recorded taps, and a
`traceway-mask` or `traceway-blank` identifier is not reported as the view's
id. These are the markers the other Traceway SDKs read as a CSS class, an
Android view tag and a Flutter key. SwiftUI's `accessibilityIdentifier` is not
readable from the view hierarchy, so SwiftUI masks with `.tracewayMask(_:)`.
The SDK looks for these SwiftUI masks among the first 6,000 views of a
window; a window with more is recorded masked as a whole (text as `*`,
images as placeholders), never unmasked where a mask was not looked for.
`tracewayPrivacyMask` (the property and the modifier) still works and is
deprecated.

### Replay on its own

`TracewayReplay` is the session replay without the rest of the SDK, for an
SDK that brings its own telemetry: the React Native SDK
(`@tracewayapp/react-native`) sends its logs and spans from JavaScript and
takes its replay from here, with this package as its dependency. It runs the wireframe recorder and uploads its
clips to `<baseUrl>/api/recordings`, and starts nothing else: no
OpenTelemetry, no remote config, no sessions, no crash, log or network
capture. The caller names the session, the replay mode and the moment to
upload.

```swift
TracewayReplay.start(options: TracewayReplayOptions(token: "YOUR_TOKEN"))    // false: not started
TracewayReplay.setSession("0b6f…")              // nil: the session ended
TracewayReplay.apply(mode: "buffer", maxAgeMs: 600_000, sessionSampled: true,
                     maskAllInputs: true, images: "wifi")
TracewayReplay.setScreenName("/checkout")
TracewayReplay.flush(lookbackMs: 30_000, exceptionId: "3d6f…") { made in }   // false: no clip
TracewayReplay.stats { counters in }            // traceway.collection.*, traceway.replay.*
TracewayReplay.drain(timeout: 5) { sent in }    // true: nothing left to send
TracewayReplay.onTap = { tap in }               // main thread: x, y, selector, tag, id, text, label
TracewayReplay.deviceAttributes()               // os.name, device.model, screen.resolution, …
TracewayReplay.stop()
```

- **Options**: `token`, `baseUrl` (Traceway Cloud when nil or blank,
  normalized like `Traceway.initialize`'s), `fps` (5), `maxBufferFrames`
  (150), `debug`, `persistToDisk` (true).
- **Nothing is recorded until `apply`** names a mode: `off`, `buffer` (the
  last frames stay on the device until `flush`) or `stream` (a segment every
  5 to 10 seconds, whatever `maxBufferFrames` is). `images` is `off`, `wifi`
  or `always`. An unknown mode or image policy is the strictest, `off`.
  `maxAgeMs` bounds every clip's lookback. A session that is not sampled,
  and the time without a session, never stream.
- **Sessions**: `setSession` with another id uploads the last segment of a
  streaming session and starts the segment indexes of the new one at 0. The
  same id continues where its indexes stopped, also after the app restarted:
  the counter of the last session and its replay budget (50 MiB, 10,000
  events, 4 MiB of pictures) are kept in
  `Application Support/traceway_replay/<key of token and server>`.
  If that counter is damaged, streaming waits for a new session id to
  avoid overwriting an earlier recording.
- **Any call, any time**: before `start`, after `stop`, twice, from any
  thread and with any arguments, a call does nothing it should not;
  completions run once, on a background queue.
- **In the background** a streaming session uploads what it has under a
  background task; `stop` uploads the last segment of a streaming session
  before it stops (one attempt). Uploads wait in memory only: a clip that
  was not sent when the process ends is lost. A server that refuses the
  token or the address (401, 403, 404) pauses them as it does in the SDK:
  1 minute, doubling to 30 minutes, until the first upload it takes.
- **Not together with `screenCapture`**: one recorder holds the screen per
  process, the one that started first. `start` returns false while a
  `Traceway.initialize` client with `screenCapture` (on by default) runs, and such a client
  started while `TracewayReplay` runs records no screen (the log says so
  once). A client without `screenCapture` and `TracewayReplay` run side by
  side.

The React Native package depends on this Swift package (its pod declares
it with React Native's `spm_dependency`) and calls nothing but
`TracewayReplay`; `TracewayReplay.sdkVersion` is the version it reports. In
the wireframe, React Native's views are read as what they show: see
[Docs/Wireframe.md](Docs/Wireframe.md#react-native).

## Network requests

Every URLSession request is recorded as a client span by the official
`URLSessionInstrumentation` of opentelemetry-swift, with the stable HTTP
semantic conventions (`http.request.method`, `url.full`,
`http.response.status_code`, `error.type`). The SDK's own requests are never
recorded.

`propagateTraceHeaderUrls` lists URL prefixes whose requests carry a W3C
`traceparent` header naming the request's span, so your backend's spans join
the app's trace in Traceway or any OpenTelemetry backend:

```swift
TracewayOptions(propagateTraceHeaderUrls: ["https://api.example.com"])
```

An entry that names a host matches that host only, on any port and whatever
the case of the host: `https://api.example.com` is not a prefix of
`https://api.example.com.other.net/`. With a path (`https://api.example.com/v1`)
it is a prefix of the URLs on that host. It is empty by default, because a
header a server does not expect can break a strict CORS or request-signature
check.

## App performance metrics

The SDK measures the app on the device and uploads the numbers as OTLP
metrics to `/api/otel/v1/metrics`: base-2 exponential histograms and counters
(delta temporality), one small payload every five minutes and when the app
goes to the background. Nothing is sent per observation, and no user, device
or session id is a dimension. The names, dimensions and thresholds are the
Android and Flutter SDKs', so the same dashboards and SLOs work for all three.

| Metric | What it measures |
|--------|------------------|
| `app.start.duration` (`start_type` `cold` / `warm` / `hot`) | Cold: from the process start (`kinfo_proc`; from `Traceway.initialize` when iOS prewarmed the process) to the first frame drawn while the app is active, only when the process was launched to show its UI. Warm: the first return of a process launched in the background, or a return that reconnects a scene. Hot: from any other return to the foreground to the next frame |
| `app.screen.ttid` (`screen`) | Time to initial display: from the moment a view controller begins to load (`viewDidLoad`, or `viewWillAppear` for a view loaded before) to the first frame after `viewDidAppear`; from the call for `recordNavigation` and `.tracewayScreen` |
| `app.screen.ttfd` (`screen`) | Time to full display: from the same start until the app calls `Traceway.reportFullyDisplayed()` |
| `app.frames.slow`, `app.frames.frozen` (with `.total`, by `screen`) | A `CADisplayLink` in the foreground: slow when a frame took more than one and a half frame durations at the display's rate, frozen at 700 ms or more |
| `app.hang`, `app.hang.duration` | The main thread ran nothing for 2 s or more while the app was in the foreground; not while a debugger is attached unless `reportHangsInDebug` is set |
| `app.crash` | Uncaught `NSException`s, fatal signals counted at the next start, and crashes only MetricKit saw (see [Exit reasons](#exit-reasons)) |
| `app.anr` | Watchdog terminations (`0x8badf00d`) MetricKit reported |
| `app.oom` | Runs that most likely ran out of memory in the foreground, counted at the next start (a heuristic, never an issue) |
| `app.session`, `app.user`, `app.user.affected` (`issue`) | Sessions; users counted once a day per installation, and once a day per problem they met (`crash`, `anr`, `hang`, `oom`, `slow_start`, `frozen_frames`, `failed_request`), so no id leaves the device |
| `app.memory.peak` | The process's peak physical footprint (`task_vm_info`, what the system's memory limit counts), once per session |
| `app.request.duration`, `app.request.bytes`, `app.request.failed` (`host`) | Every URLSession request the SDK records (up to 20 hosts, then `other`) |

A start counts the user as affected (`slow_start`) at 5 s cold, 2 s warm and
1.5 s hot. Screens are route templates when the app
[names them](#naming-screens), else paths with ids folded (`/orders/8841` →
`/orders/:id`); past 200 series in a payload the screen folds to `other`.
Resource dimensions are the app version, environment, OS and its major
version, form factor (`phone`, `tablet`, `desktop` for an iOS app on a Mac)
and a coarse device class from the RAM (`low` under 3 GB, `mid` under 6 GB,
`high`).

```swift
// The screen has what it loads: ends its time to full display.
Traceway.reportFullyDisplayed()

// App-defined metrics, charted like the built-in ones.
Traceway.metric("checkout.duration", value: 1234, dimensions: ["plan": "pro"])
Traceway.count("cart.add")
Traceway.setMetricDimension("experiment", "b") // `custom.experiment` on every metric
```

You can call `Traceway.metric` and `Traceway.count` as soon as initialization begins. The SDK takes a snapshot of the dimensions you pass with each call. It buffers up to 64 observations during startup, including built-in metrics, and applies the first session’s sampling settings.

Custom names are `[a-z][a-z0-9_.]`, up to 63 characters, outside `app.`,
`browser.`, `traceway.` and `custom.`, with at most two dimensions.
`metricDimensions` (up to two) sets `custom.<key>` from the start.

A payload is kept on the device until the server answered it, and one that
failed or was cut off by the app ending is sent once more (marked
`traceway.retry`) after the next upload that works or at the next start;
the server drops a copy it already has. Bodies stay under 60 KB (a larger
payload is split); a 400, 401, 403, 404, 413 or 422 is not retried, and
after a 401, 403 or 404 the uploads pause (see
[How collection works](#how-collection-works)).

`captureMetrics: false` turns it all off. A rule's `metrics` section switches
metrics off (`enabled`), samples sessions (`sampleRate`; counts are weighted
back by the server) or changes the upload interval (`flushSeconds`, 30–3600),
and a plan's `limits.metrics: "off"` turns them off for the organization.
With `telemetry`, metrics go to the receiver's `/v1/metrics` (or its
`metrics` endpoint) instead of Traceway.

## Setups

### Everything on Traceway

```swift
Traceway.initialize(
    token: token,
    options: TracewayOptions(serviceName: "shop-app", environment: "production")
)
```

The app polls Traceway for its collection settings, sends logs, request spans
and metrics to Traceway's OTLP endpoints, and uploads replays to the same
server. What it collects is changed on the project's **Data Collection** page.
A self-hosted server adds `baseUrl: "https://traceway.mycompany.com"`.

### Send telemetry to another OpenTelemetry provider

`telemetry` sends logs, spans and metrics to any OTLP/HTTP receiver: an
OpenTelemetry Collector, Grafana, Honeycomb, Datadog's or New Relic's OTLP
intake.

**Next to Traceway**: with a token, errors, replays, captures and remote config
stay on Traceway; ordinary logs, request spans and metrics go to the receiver:

```swift
Traceway.initialize(
    token: token,
    options: TracewayOptions(
        collection: ["signals": ["network": ["mode": "stream"]]],
        telemetry: TracewayTelemetry(
            url: "https://collector.example.com/otlp",
            headers: ["x-ingest-key": "app-ingest-key"]
        )
    )
)
```

The shared `url` gets `/v1/logs`, `/v1/traces` and `/v1/metrics` appended; a
`TracewayTelemetryEndpoint(url:headers:)` per signal (`logs`, `traces`,
`metrics`) is a complete URL, used as given; a blank `url` is unset.
Exceptions, messages and the SDK's session and control records still go to
Traceway, and only there, as do OpAMP and replays; ordinary logs, spans and
metrics go to the receiver. Both sides carry `session.id`. The Traceway token
is never sent to the receiver. Any key built into the app can be read out of
it: use an ingestion key that can only write.

#### Standalone, without Traceway

Without a token everything goes to the receiver:

```swift
Traceway.initialize(
    options: TracewayOptions(
        telemetry: TracewayTelemetry(url: "https://collector.example.com/otlp")
    )
)
```

No Traceway account or token is needed. `telemetry` must then have a `url` or
all three signal endpoints. Remote config, replay uploads and session records
are off; exceptions are OTLP log records with the event name `exception`, sent
to your collector.

## Options

In the order of `TracewayOptions(...)`, the same order as the other Traceway
mobile SDKs. `token` and `baseUrl` are parameters of `Traceway.initialize`,
not options. `TracewayOptions` is `Sendable` (a `static let` of it is fine in
Swift 6); `collection` must hold JSON values only.

| Option | Default | Description |
|--------|---------|-------------|
| `sampleRate` | `1.0` | Share of exceptions and messages that are reported |
| `debug` | `false` | Log SDK activity with `NSLog` |
| `version` | bundle version | Sent as `service.version` |
| `serviceName` | bundle identifier | Sent as `service.name` |
| `environment` | — | Sent as `deployment.environment.name` |
| `attributes` | `[:]` | Attributes attached to every record |
| `screenCapture` | `true` | Record a wireframe replay. A ceiling: `false` turns replay off and no rule can turn it on |
| `replayImages` | `.always` | Most the replay may do with pictures: `.off`, `.wifi`, `.always` (see [Images](#images)) |
| `fps` | `5` | Most wireframe captures per second (1–5; more is held to 5). The screen is captured only when it may have changed |
| `maxBufferFrames` | `150` | Frames in the replay ring; the upper bound of every clip. A streamed segment is 5 to 10 seconds whatever it is, so with fewer than 25 frames a segment of a screen that keeps changing holds only the last of them |
| `persistToDisk` | `true` | Keep state and undelivered telemetry on disk; record hard crashes |
| `captureLogs` | `true` | Record log lines: `Traceway.log`, the unified log (iOS 15+), and `print` with `captureStdout` |
| `captureNetwork` | `true` | Record URLSession requests |
| `captureNavigation` | `true` | Record screens |
| `captureUserActions` | `true` | Record taps and feed them to recording triggers |
| `captureMetrics` | `true` | Measure and upload app performance metrics (see [App performance metrics](#app-performance-metrics)) |
| `metricDimensions` | `[:]` | Up to two app-defined dimensions on every metric (`custom.<key>`) |
| `recordAllSessions` | `false` | Stream breadcrumbs and replay all the time |
| `collection` | — | Local collection settings (see [Local config](#local-config)) |
| `sessions` | `true` | Send session records (`session.start` / `session.end`) |
| `baselineSampleRate` | `0` | Share of sessions whose breadcrumbs stream continuously |
| `remoteConfig` | `true` | Poll for collection settings over OpAMP |
| `exportDelayMs` | `1000` | How long finished records wait to be sent as one batch |
| `telemetry` | — | Another OTLP/HTTP receiver (see [Send telemetry to another OpenTelemetry provider](#send-telemetry-to-another-opentelemetry-provider)) |
| `propagateTraceHeaderUrls` | `[]` | URL prefixes whose requests carry `traceparent`; an entry that names a host matches that host only |
| `ignoreErrors` | `nil` (`defaultIgnoreErrors`) | Issues not reported, matched against `Type: message` (see [Errors and messages](#errors-and-messages)) |
| `beforeCapture` | `nil` | Sees every exception and message; returning false drops it. A `@Sendable` closure, called on the thread that captured the issue (often not the main thread) |
| `captureExitReasons` | `true` | Report crashes and watchdog terminations only MetricKit saw, and count likely out-of-memory exits (see [Exit reasons](#exit-reasons)) |
| `captureAppHangs` | `true` | Report a main thread blocked for `appHangThresholdMs` as an `AppHang` issue (see [App hangs](#app-hangs)) |
| `appHangThresholdMs` | `2000` | How long the main thread must be blocked to be an `AppHang` (250–60,000) |
| `reportHangsInDebug` | `false` | Report hangs (`app.hang` and `AppHang` issues) while a debugger is attached too |
| `captureStdout` | `false` | Record `print` and other standard output / error lines (see [Automatic log capture](#automatic-log-capture)) |

## Crashes and symbolication

After `initialize`, the SDK records:

- **Uncaught `NSException`s**, on the crashing thread: written to disk and sent
  for up to two seconds before the app ends.
- **Fatal signals** (`SIGTRAP`, `SIGILL`, `SIGABRT`, `SIGSEGV`, `SIGBUS`,
  `SIGFPE`): written to disk by an async-signal-safe handler and reported on
  the **next launch**, with the session they happened in, under the app
  version that crashed.

An issue a later run reports for an earlier one (a fatal signal, a MetricKit
crash or watchdog termination, a hang the app died in) carries
`traceway.previous_run: true`, as on Android. It keeps the session it
happened in when that is known; otherwise it has none, rather than the
session of the run that reports it. It gets neither that run's capture ids
nor a replay clip of it, and no trigger of that run fires for it. The
breadcrumbs the earlier run left on disk are sent with it; the reporting
run's own are not.

With disk persistence enabled, the client installs signal handlers for its
project and receivers. Shutdown stops recording and restores the previous
signal actions where Traceway still owns them. A previous crash reporter
receives the original signal information and thread context, including for
software-raised signals.
The handler runs on an alternate signal stack (`sigaltstack`, 64 KiB, on the
main thread and the thread that starts the SDK; a thread's own alternate
stack is kept), so a stack overflow, which leaves no room on the crashing
stack, is still recorded. There is no Mach exception server: it would fight
debuggers and other crash reporters, and the signals already cover
`EXC_BAD_ACCESS`, `EXC_BAD_INSTRUCTION`, `EXC_ARITHMETIC` and
`EXC_BREAKPOINT`.

### Exit reasons

With `captureExitReasons` (on by default) the SDK also learns how earlier
runs ended:

- **MetricKit** (iOS 14+; delivered at the next launch from iOS 15): each
  `MXCrashDiagnostic` the in-process handlers did not already record (the
  same signal within a minute of MetricKit's window) becomes an issue of type
  `NativeCrash` (`SIGSEGV (EXC_BAD_ACCESS)`, or the uncaught Objective-C
  exception on iOS 17+), with the crashed thread's frames in the same wire
  format, under the app and OS version that crashed, `traceway.exit.*`
  attributes and `app.crash`. A watchdog termination (`0x8badf00d`, the
  system ended an app that did not respond in time) is an issue of type
  `WatchdogTermination` and counts `app.anr`; when it ended a hang the SDK
  already reported as fatal, it is only counted. The payload's JSON
  (`jsonRepresentation()`) is what is read.
- **Out of memory**: iOS says nothing when it ends an app for its memory. At
  the next start, a run that was in the foreground, recorded no crash or
  fatal hang, did not `shutdown`, `exit` or receive `willTerminate`, ran no
  debugger and had the same app version, build, OS version and boot counts
  one `app.oom`, unless MetricKit reports a crash within 20 seconds. A
  heuristic: a count, never an issue.

### App hangs

The watchdog behind `app.hang` also reports hangs as issues
(`captureAppHangs`, on by default). When the main thread has not answered
for `appHangThresholdMs` (2 s), the watchdog's thread suspends it, reads its
registers (`thread_get_state`), walks its frame records (at most 128, each
read checked with `vm_read_overwrite` to lie on the main thread's stack) and
resumes it at once; nothing is allocated or locked while it is suspended.
When the main thread answers again, the hang is one issue of type `AppHang`,
`Main thread blocked for 3.2 s`, with those frames (symbolicated like
crashes), the screen it happened on and `app.hang.fatal: false`. While the
main thread is blocked the hang is kept on disk: if the app is killed during
it (by the user or the system's watchdog), the next start reports it with
`app.hang.fatal: true` and `Main thread blocked for at least 12.3 s`. Hangs
in the background or while a debugger is attached are not reported (unless
`reportHangsInDebug`); a hang still under way when the app goes to the
background is dropped with its file, so it does not come back as a fatal one. `ignoreErrors` and `beforeCapture` see `AppHang`
issues like other exceptions.

The SDK itself never takes the app down: its sources keep no traps
(`try!`, force unwraps, unchecked conversions of numbers it is sent), the
values it hands Foundation are checked first, and what fails inside it (the
network, the server's settings, a callback of yours) is contained while the
app's own operation goes on.

Stack traces carry the binary images' UUIDs and offsets; the server
symbolicates crashes, `NativeCrash` and `AppHang` stacks against the dSYMs you
upload (see [Upload dSYMs](#upload-dsyms)). Until then they stay raw addresses.

When the **debugger is attached**, lldb catches these signals first, so test
crash capture without it: install from Xcode, stop, and launch the app from
the home screen, then relaunch after the crash.

### Upload dSYMs

[`Scripts/upload_symbols.sh`](Scripts/upload_symbols.sh) sends the build's
dSYMs to Traceway. A crash resolves only against the dSYMs of the exact build
it came from, so upload them for every build you ship.

1. **A Run Script phase**, last in the app target's Build Phases, that runs the
   script from the package checkout:

   ```sh
   "${BUILD_DIR%/Build/*}/SourcePackages/checkouts/traceway-ios/Scripts/upload_symbols.sh"
   ```

   (or a copy of the script in your repository, `"${SRCROOT}/Scripts/upload_symbols.sh"`).
2. **User Script Sandboxing → No** for the app target (Build Settings,
   `ENABLE_USER_SCRIPT_SANDBOXING = NO`). Xcode 15 and later turn it on for new
   projects, and then the script cannot read the package checkout or the dSYM
   folder (the build log says `Sandbox: bash deny file-read-data`). With it on,
   the phase must list `$(DWARF_DSYM_FOLDER_PATH)/$(DWARF_DSYM_FILE_NAME)` as an
   input file, and only the app's own dSYM is uploaded.
3. **The upload token** in the git-ignored `Traceway.xcconfig` from the
   [Quick start](#quick-start), or in CI's environment:

   ```
   TRACEWAY_UPLOAD_TOKEN = YOUR_UPLOAD_TOKEN
   ```

   Xcode hands build settings to scripts as environment variables (scheme
   environment variables do not reach build phases). The upload token is not the
   project token: it is on the Connection page (Symbol Upload), and
   `traceway setup` creates it. `Info.plist` does not reference it, so it never
   reaches the app. A self-hosted server's `TRACEWAY_URL` is read too; without
   it the script uploads to Traceway Cloud.
4. **Debug builds have no dSYM** (Debug Information Format is `DWARF`), and the
   script skips any build that is not Release. To symbolicate the crashes and
   hangs of Debug builds too, set Debug Information Format to **DWARF with
   dSYM File** for Debug and `TRACEWAY_UPLOAD_DEBUG = YES`.

The script never fails a build: a Release build without a token, no dSYM
found, or a failed upload (with its HTTP status) are Xcode build warnings
(`warning: traceway: …`). Nor does it hold one up: it gives a server 15
seconds to connect, ends an upload that stands still for a minute, and once
the server did not answer it leaves the other dSYMs of the build. From CI
after an archive:

```sh
TRACEWAY_UPLOAD_TOKEN="$TRACEWAY_UPLOAD_TOKEN" ./Scripts/upload_symbols.sh --dsym-dir build/MyApp.xcarchive/dSYMs
```

`--dry-run` lists what it would send.

## App Store privacy

The package ships a privacy manifest (`PrivacyInfo.xcprivacy`) that Xcode adds
to the app's privacy report. It declares no tracking and these required-reason
APIs: file timestamps of the SDK's own files (`C617.1`, to age out queued
records) and the system boot time (`35F9.1`, to measure durations and to tell a
reboot from an out-of-memory exit; neither leaves the device). For the App
Privacy details in App Store Connect, the data Traceway collects is, all for
app functionality, none for tracking:

| Data type | What the SDK sends | Turned off with |
|---|---|---|
| Crash data | crashes, exceptions, app hangs, exit reasons | — (the SDK's purpose) |
| Performance data | `app.*` metrics: app start, screen times, frames, hangs, memory, requests | `captureMetrics: false` |
| Other diagnostic data | log lines, request spans, session records | `captureLogs`, `captureNetwork`, `sessions: false` |
| Product interaction | taps, screens, the wireframe replay | `captureUserActions`, `captureNavigation`, `screenCapture: false` |
| Device ID | the installation id (`service.instance.id`), random, not the IDFV or IDFA | — |
| User ID | `user.id`, only when the app sets it (linked to the user) | not setting it |

The wireframe replay records what the screen shows (text fields are masked);
mask anything else private with a [traceway mask](#privacy-masks).

## What gets captured automatically

| What | Record | Signal |
|------|--------|--------|
| Uncaught `NSException`s, fatal signals | `exception` (`traceway.crash: true`) | `errors` |
| Crashes and watchdog terminations MetricKit saw | `exception` (`NativeCrash`, `WatchdogTermination`; `traceway.exit.source: metrickit`) | `errors` |
| A main thread blocked for 2 s | `exception` (`AppHang`, `app.hang.fatal`) | `errors` |
| `NSLog`, `os_log` and `Logger` lines (iOS 15+); `print` with `captureStdout` | log records (`log.source: oslog`, `stdout`, `stderr`) | `console` |
| View controllers appearing | `browser.navigation` | `navigation` |
| Taps | `browser.user_action.click` | `userActions` |
| URLSession requests | client spans | `network` |
| Sessions | `session.start`, `traceway.session.update`, `session.end` | the `sessions` option (on by default; off standalone) |
| Remote config, triggers, captures, dropped data | `traceway.config.applied`, `traceway.trigger.fired`, `traceway.capture.started`, `traceway.collection.health` | always sent |
| The screen, unless `screenCapture: false` | wireframe replay clips and segments | replay |
| App start, screens, frames, hangs, crashes, sessions, users, memory, requests | `app.*` OTLP metrics (see [App performance metrics](#app-performance-metrics)) | `metrics` settings |

Every record carries `session.id`; the resource carries `service.name`,
`service.version`, `service.instance.id`, `os.*`, `device.*` (model,
manufacturer, locale, form factor, physical or simulator), `screen.resolution`
and `screen.density`.

## Platform support

| Platform | Support |
|----------|---------|
| iOS 13+ (UIKit, SwiftUI) | everything above |
| iPadOS | as iOS; a trackpad pointer is replayed as a mouse |
| macOS, Linux | builds and runs the platform-neutral parts (tests, the e2e harness); no UIKit hooks, replay, URLSession instrumentation, MetricKit, or start, frame and hang measurements |
| App extensions (widgets, share, notification service) | not supported: the UIKit hooks need `UIApplication.shared`. Use Traceway in the containing app |

### Platform differences

The API has the names of the browser, Android and Flutter SDKs. Where iOS differs, it is for these reasons:

- **Start**: `Traceway.initialize(token:baseUrl:options:)`, because Swift keeps `Traceway.init(…)` for initializers. The browser and Android call it `init`, Flutter `run`; `token` and `baseUrl` (Traceway Cloud by default) are named as on the other SDKs, and are parameters as on Flutter (the browser and Android take them in the options). It returns the `TracewayClient`, or nil when the settings are invalid (logged, not thrown); no token starts standalone.
- **Frame rate**: at most 5 captures a second (`fps`, 5 by default, 1–5), and only when the screen may have changed, by the capture rules every Traceway mobile SDK follows. A screen appearing, a pause in typing and a scroll coming to rest get a capture at once, whatever the pace. The wireframe walk runs on the main thread, so the walks take at most 100 ms of it a second, and a walk that took longer is paid back before the next one (see [Wireframe](#wireframe)).
- **Masks** belong to views: the `UIView.tracewayMask` property and the SwiftUI modifier `.tracewayMask(_:)`. The marker that needs no code is the `accessibilityIdentifier` (`traceway-mask`, `traceway-blank`), where the browser uses CSS classes, Android `android:tag` / `testTag` and Flutter a `ValueKey`; it works for UIKit views only. `TracewayMaskMode.blank(color:)` takes a `UIColor`.
- **Seconds**: `flush(timeout:)` waits at most `timeout` seconds (`TimeInterval`, the Swift idiom; 10 by default, as on Android), where the browser, Android and Flutter take milliseconds. On the main thread it waits at most 2 seconds whatever the timeout, as on Android: a longer block is a hang the system may end the app for. `shutdown()` waits the same 2 seconds there (10 elsewhere) and finishes in the background; from the call on `Traceway`'s calls do nothing.
- **Exit reasons** come from MetricKit and a next-launch heuristic, where Android reads `ApplicationExitInfo`: a crash MetricKit saw is a `NativeCrash` issue only when the signal handler did not record it, a watchdog termination is `WatchdogTermination` (Android's ANR is `ApplicationNotResponding`), and out-of-memory exits are a heuristic count (`app.oom`) because iOS reports none. MetricKit delivers at the next launch on iOS 15+ and up to a day later on iOS 14.
- **Log capture**: the unified log (`log.source: oslog`, iOS 15+) where Android rewrites `android.util.Log` calls (`logcat`) with its Gradle plugin; `print` only through the opt-in `captureStdout` tee, which redirects file descriptors (Android captures `System.out`/`System.err` streams).
- **Properties**: `Traceway.instanceId` and `Traceway.currentSessionId` are static properties (`getInstanceId()` and `currentSessionId()` in the browser, `getInstanceId()` on Android and Flutter).
- **Errors carry no stack of their own**: `captureException(_:attributes:)` records the stack of the caller; an `NSException` is reported with its own when uncaught.
- **Navigation**: view controllers are reported without code; SwiftUI navigation and routers use `.tracewayScreen(_:route:)` or `recordNavigation(_:action:from:route:)` (arguments by label). SwiftUI controls are named for taps with `.tracewayIdentifier(_:)`, where Compose uses `testTag` and Flutter a key.
- **Objective-C**: the API is Swift-only. An Objective-C app adds one Swift file that calls it:

  ```swift
  import Foundation
  import Traceway

  @objc final class TracewayBridge: NSObject {
      @objc static func start(token: String) {
          Traceway.initialize(token: token, options: TracewayOptions(screenCapture: true))
      }

      @objc static func captureException(_ error: NSError) {
          Traceway.captureException(error)
      }
  }
  ```

  and calls `[TracewayBridge startWithToken:token]` from `application:didFinishLaunchingWithOptions:`.
- **Requests**: every `URLSession` request is recorded by opentelemetry-swift's `URLSessionInstrumentation`, with no interceptor to add (Android has `TracewayOkHttpInterceptor`).
- **SwiftUI text** shows as its words in replays only while an assistive technology runs (iOS fills in the accessibility elements then); otherwise each text is a neutral bar where it is drawn.
- **Replay**: wireframes only (no video), as on Android.

## Upgrading from a 2.0 pre-release

No 2.0 was released: 2.1.0 follows 0.1.0. This section is for apps that built
against the `v2` branch before 2.1.0, and it holds the connection-string rules
[Migrating from 0.1.x](#migrating-from-01x) refers to.

- **Start with a token**: `Traceway.initialize(token: "YOUR_TOKEN", options: …)`,
  with `baseUrl: "https://traceway.mycompany.com"` only for a self-hosted server
  (Traceway Cloud, `https://cloud.tracewayapp.com`, is the default). Keep the
  token out of the source with `Traceway.xcconfig` and `Info.plist` (see
  [Quick start](#quick-start)).
- **Connection strings still work**: `Traceway.initialize(connectionString:options:)`
  and `Traceway.start(connectionString:options:)` are deprecated and log one
  warning per process naming the new form. Every form of an old string is read
  the same way the other Traceway SDKs read it: whitespace around it trimmed,
  split at the first `@` into the token and the server, `https://` added when
  there is no scheme (`http://` for `localhost`, `127.0.0.1`, `10.0.2.2` and
  `[::1]`), a query, fragment and trailing slashes dropped, then an `/api/report`
  or `/api` at the end. `token@cloud.tracewayapp.com/api/report` starts exactly
  like `initialize(token: "token")`. A string it cannot read (no token, no
  HTTP(S) URL) logs one line and the SDK stays off; nothing throws.
- **No `/api/report`**: nothing in the SDK calls the old report endpoint, whatever URL
  it is given.
- **`TracewayOptions`**: `reportHangsInDebug` now comes after
  `appHangThresholdMs`, as on Android; `beforeCapture` is `@Sendable`.
- **OpenTelemetry**: Traceway no longer becomes the global OpenTelemetry
  provider when the app has none; make spans with `Traceway.tracer`.
- **SwiftUI**: `.tracewayScreen(_:route:)` records `pop` when a screen comes
  back and wins over hosting controllers; `.tracewayIdentifier(_:)` names taps.

## Migrating from 2.1

- **Session replay is on by default**: `screenCapture` now defaults to
  `true`, as replay does in the browser and React Native SDKs. An app that
  left it unset now records the screen on the device (with a token;
  standalone mode records nothing), each captured exception uploads its
  replay clip, and replay is streamed when a capture, trigger or Data
  Collection rule asks for it. Pass `screenCapture: false` to keep replay
  off; no rule can turn it back on. An app that runs `TracewayReplay` next to
  `Traceway.initialize` passes `screenCapture: false` to
  `Traceway.initialize`, or `TracewayReplay.start` returns false.

## Migrating from 0.1.x

- **Server**: 2.x sends OTLP to `/api/otel/v1/logs`, `/api/otel/v1/traces` and
  `/api/otel/v1/metrics`, polls `/api/otel/v1/opamp` and uploads replays to
  `/api/recordings`. There is no fallback to the 0.1.x `/api/report` protocol.
- **Start**: `Traceway.start(connectionString:options:)` becomes
  `Traceway.initialize(token:baseUrl:options:)`: the part of the connection
  string before the `@` is the token, and the server is `baseUrl` when it is
  not Traceway Cloud. The old call still works (see
  [Upgrading from a 2.0 pre-release](#upgrading-from-a-20-pre-release)). Without a token the SDK runs
  [standalone](#standalone-without-traceway).
- Older crash, fatal hang and unsent report files lack a destination identity.
  The SDK discards these files on the next start with disk persistence enabled.
  New crash and hang files are recovered only for the project and receivers
  that recorded them.
- **Removed options**: `debounceMs`, `retryDelayMs`, `maxPendingExceptions`,
  `maxLocalFiles`, `localFileMaxAgeHours`.
- **API**: `flush(timeout:)` now waits at most 10 seconds by default.
  `capture(_:)`, `capture(error:)` and `capture(message:)` still work and are
  deprecated in favor of `captureException(_:attributes:)` and
  `captureMessage(_:attributes:)`; `sessionId` in favor of
  `currentSessionId`; `log(_:severity:)` and `TracewayLogSeverity` in favor of
  `log(_:level:attributes:)` and `TracewayLogLevel`. New: `track`, `log`,
  `recordAction`, `recordNavigation`, `setRoute`, `startInteraction`,
  `setAttribute(s)`, `removeAttribute`, `clearAttributes`,
  `reportFullyDisplayed`, `metric`, `count`, `setMetricDimension`, `shutdown`,
  `refreshConfig`, `instanceId`, `currentSessionId`, `tracer`, privacy masks,
  `.tracewayScreen` and `.tracewayIdentifier`.
- **Issues regroup once**: 2.x reports exceptions as OpenTelemetry `exception`
  events (`exception.type`, `exception.message`, `exception.stacktrace`).

## Testing

```sh
swift test            # every platform-neutral suite, on macOS or Linux
./Scripts/test.sh     # + the iOS Simulator XCTest run and a device-arch build
```

CI (`.github/workflows/tests.yml`) runs the suite on Linux and macOS, the
XCTest suite on the iOS Simulator, and, on manual dispatch, on a real iPhone
via Firebase Test Lab. See [CI/README.md](CI/README.md).

- **Wireframe components.** `UIKitWireframeTests` and `SwiftUIWireframeTests`
  hold one test per wireframe topic shared with the Android SDK (48 topics,
  from boxes and corners to SwiftUI inside UIKit): what each kind of view
  becomes, where its node is against the view's frame in the window, what is
  masked, and that the frames replay through a strict model of rrweb's
  replayer.
- **Wireframe gallery.** `WireframeGalleryTests` records the 28 gallery
  scenarios shared with the Android SDK (`layout`, `positioning`,
  `transforms`, `clipping`, `stacks`, `constraints`, `text`, `rich-text`,
  `buttons`, `controls`, `forms`, `keyboard`, `images`, `images-off`,
  `lists`, `grids`, `carousel`, `navigation`, `tabs`, `dialogs`, `sheets`,
  `menus`, `privacy`, `declarative`, `native`, `motion`, `rtl`, `dark-mode`;
  70 checkpoints) on the iOS Simulator with the real recorder while it
  scrolls, taps, types, presents and navigates. At every checkpoint it saves
  the app's own picture and the window frames of the labelled views.
  `python3 CI/wireframe/run.py --gh-run <run id>` then checks the recording
  (structure, every mutation, texts, secrets), renders every checkpoint in
  rrweb-player and compares it with the app's picture and the committed
  baseline, and holds every label's replayed box within 1.5 pt (position)
  and 2 pt (size) of its native frame. With `--dashboard` it uploads the run
  as a session to a running Traceway and checks the dashboard's own player
  the same way. See [CI/README.md](CI/README.md#wireframe-gallery).
- **End to end.** `python3 CI/e2e/run.py --base http://127.0.0.1:8082 --email
  .. --password ..` runs the real client (on macOS or Linux) against a running
  Traceway with an iOS project and checks through the dashboard API what the
  server holds after each phase: buffered breadcrumbs, the exception with its
  breadcrumbs, tap selector, request span, session and replay, a recording
  trigger, a capture from the dashboard, a remote rule built from a recorded
  selector, and a session that survives a kill with an earlier crash reported.
  `--gallery DIR` requires a recording in `DIR/events.json` and replays
  it as the app's screen. Omit the option for a synthetic screen.

## Links

- [Docs/Wireframe.md](Docs/Wireframe.md): how the wireframe replay works
- [CHANGELOG.md](CHANGELOG.md)
- [CI/README.md](CI/README.md): test layers, running them locally, the
  wireframe gallery, the e2e harness
- [Scripts/upload_symbols.sh](Scripts/upload_symbols.sh): dSYM upload
- [Traceway documentation](https://docs.tracewayapp.com), [Traceway](https://tracewayapp.com)

## License

See [LICENSE](LICENSE).
