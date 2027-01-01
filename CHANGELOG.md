# Changelog

All notable changes to the AmarWave Swift SDK will be documented in this file.

## 1.7.0

- Ready for audio and video calls, for two people or a group. They are in the package [amarwave-swift-calls](https://github.com/amarwave/amarwave-swift-calls); apps without calls do not change.
- `beams.start(fcmToken:)` takes `nil` for an iPhone that only rings for calls.
- New: `apiUrl`, the address of the API that the client uses.

## 1.6.0

- The client never gives up. Before, it stopped after 6 failed tries and stayed offline. `maxRetries` still sets a limit; its default is now 0, no limit.
- It comes back at once when the app is opened again and when the network returns or changes. `aw.checkConnection()` does the same by hand.
- A dead connection is noticed after about 40 seconds. Before, it took up to 150 seconds. The defaults are now `activityTimeout: 25` and `pongTimeout: 15`.
- New: `connectTimeout`, 20 seconds. Connecting, or asking your auth endpoint, no longer waits forever on a bad network.
- The login of a private channel and the user sign-in are tried again when your server cannot be reached or answers 5xx, 408 or 429. A refusal, such as 403, is final.
- The wait between tries is partly random, so that not everybody comes back at the same moment.
- New: a channel gets the event `error` when its login fails.

## 1.5.0

- New: `subscriptionCount` and the event `subscription_count` on a channel, the live number of subscribers. Turn it on in the settings of your app.
- New: `aw.user.watchlist` tells which users are online, with `onOnline` and `onOffline`. Your server says whom a user may watch.

## 1.4.0

- New: `beams.opened()` tells AmarWave that somebody opened a notification. You see the numbers in the dashboard.

## 1.3.0

- New: `aw.signin()` says which user is on the connection, and `aw.user` gets the events your server sends to this user.
- New: when your server disconnects the user, the client stays away until `connect()`.
- New: cache channels tell `cache_miss` when there is no last event.
- New: `connect()` connects again after `disconnect()`.
- Fix: the client now reconnects every time. Before, it did so only once.

## 1.2.0

- New: Beams, push notifications for your app through your own Firebase project. See `aw.beams()`.

## 1.1.1

- TLS is now also off by default for these local servers: `*.localhost`, `127.x.x.x`, `10.x.x.x`, `172.16.x.x` to `172.31.x.x` and `192.168.x.x`. Before, only `localhost`, `127.0.0.1` and `::1` counted as local.
- For all other servers TLS stays on by default. Do you connect to a public host without TLS? Set `useTLS: false`.
- Do you use TLS on a local network address? Set `useTLS: true`.

## 1.1.0

- Presence channels: `members`, `memberCount` and `me` now work, with the events `member_added` and `member_removed`.
- `sendClientEvent` sends a client event on a private or presence channel.
- After a lost connection, the package gets the events it missed.

## 1.0.3

- Fix: TLS (`wss://`) is now on by default. Before, `AmarWaveConfiguration(cluster: "default")` connected with
  plain `ws://`, which iOS blocks, so the Quick Start example never connected on a device or simulator.
- The default stays plain `ws://` for a local server: `cluster: "local"`, or a `wsHost` of `localhost`,
  `127.0.0.1` or `::1`.
- An explicit `useTLS:` argument or `AMARWAVE_WS_TLS=true|false` still wins. If you connect to another host
  over plain `ws://`, pass `useTLS: false`.

## 1.0.2

- Docs: correct the Swift Package Manager version and cluster list.

## 1.0.0

- Initial stable release.
- Native URLSession WebSocket — zero external dependencies.
- iOS 14+ / macOS 11+ / watchOS 7+ / tvOS 14+.
- Public, private (`private-`), and presence (`presence-`) channel support.
- `AmarWavePresenceChannel` with live `members` dict, `memberCount`, and `me`.
- `channel.publish(event:data:completion:)` with pre-subscription queue.
- Named cluster support (`cluster: "default"` / `"eu"` etc.) — auto-resolves host and port.
- Client-side HMAC-SHA256 auth via `appSecret` (dev/testing only).
- Server-side channel auth via `authEndpoint`.
- Exponential-backoff reconnect with configurable `maxRetries`.
- Ping/pong keepalive with `activityTimeout` and `pongTimeout`.
- Thread-safe with `NSLock` throughout.
- `AmarWaveConnection` proxy with `bind(event:handler:)` for lifecycle events.
- `bind<T: Decodable>(event:as:handler:)` for type-safe event decoding.
