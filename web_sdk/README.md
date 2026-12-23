# @citadel/arm-web

ARM for the browser — Feature 1.6.2, on the Citadel Core SDK. Sends to
Citadel's one shared ARM ingest, which groups what it receives and writes it
into the client's own `citadel-arm` (decided 23/09/26).

## Install

The tag, its options and the consent banner are in
`citadel_docs/guides/arm-on-a-website-or-server.md`. It is a loader: two plain
`<script src>` tags hold the page up, and left a site blank while the ingest
hung. It also keeps errors from before `arm.js` arrives, in
`window.citadelArmEarly`.

On a page that also runs Conduit, each tag loads its own copy of Core (7 KB);
the second finds the first's instance and uses it.

npm: `init({ clientId, ingestKey, ingestUrl })`, then
`arm.captureException(error, { feature, operation, severity })`.

`consentMode: 'gated'` waits for `getCore().consent.grant()`; `linkServer: true`
names the visit in requests to the page's own origin, for `@citadel/arm-node`.

## What it captures

| Operation | What | Severity |
| --- | --- | --- |
| `window_error` | an uncaught error | serious |
| `unhandled_rejection` | a promise nobody caught | serious |
| `http_error` | 5xx, or a request that never completed, to a watched host | moderate / low |
| `resource_load` | an image, script or stylesheet that failed to load | low |
| `csp_violation` | the site's Content-Security-Policy blocked something | low |
| (yours) | `captureException` | low unless you say |

Every capture carries Core's session id and breadcrumbs, the release and
environment, and the page address without its query string. **URLs inside a
stack or message lose their query too** — an inline script's frame names the
page it ran on, and a reset token was seen reaching the database that way
before this was added.

A repeat of one fault within a minute is counted and carried on the next
report rather than sent (the Flutter SDK's rule), and a page sends at most 30.

## The contract

`@citadel/arm-contract` (`arm/contract/js`) is `arm/tooling_core`'s
fingerprint and sanitiser, held to `arm/contract/conformance.json` by its own
`npm test`, and shared with `@citadel/arm-node`. The ingest computes the
fingerprint that is stored; this copy only recognises a repeat on the page.

## Not yet

No source-map symbolication; no release-health session counts (Feature 1.6.2). See `citadel_docs/operator/10-known-limits.md`.
