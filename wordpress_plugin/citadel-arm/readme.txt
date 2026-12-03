=== Citadel ARM ===
Requires at least: 5.7
Requires PHP: 8.1
Stable tag: 0.1.0
License: Proprietary

Citadel's application monitoring for this site.

== Description ==

Reports errors to Citadel ARM, where the site's operator sees and triages
them:

* in visitors' browsers: script errors, unhandled promise rejections, failed
  requests and resources that did not load;
* on the server: uncaught exceptions, fatal errors and any request that ends
  in a 5xx, including a `wp_die()` with a 500 — each with the WordPress, PHP,
  theme and active-plugin versions.

PHP warnings and slow requests are not reported on WordPress.

Optionally, a visitor who hits an unhandled error is asked once per page
whether to open a support ticket, when the client's helpdesk is on.

The plugin never breaks the site: scripts are deferred, the server half sends
once at the end of a request with a two-second ceiling, and every failure to
reach Citadel is swallowed.

== Installation ==

Upload `citadel-arm.zip` (Plugins → Add New → Upload Plugin), activate it,
and fill in Settings → Citadel ARM from the Citadel Console. Saving checks
the values against the ARM ingest and says what it answered.

== Limits ==

* A fault in a plugin WordPress loads before this one (plugins load in
  alphabetical order of their folder) is not caught on the server.
* A browser error thrown while the page is still being parsed, before the
  deferred scripts run, is not caught.
* On PHP older than 8.1 the server half does not start; the browser half
  still runs.
