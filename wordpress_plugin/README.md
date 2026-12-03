# Citadel ARM — WordPress plugin

`citadel-arm/` is the plugin. It installs ARM on a WordPress site with no code:

- the **server half** is the ARM PHP SDK, run at plugin load. It reports
  uncaught exceptions, fatal errors and 5xx answers, tagged `php.version`,
  `wp.version`, `wp.theme` and `wp.plugins`. Release is `theme@version`.
  It does not report warnings or slow requests, because WordPress plugins
  produce too many of both to be useful as cases.
- the **browser half** is two deferred script tags for `citadel-core.js` and
  `citadel-arm.js`, served by the ingest, with the optional ticket prompt.
- **Settings → Citadel ARM** holds the client id, ingest key, ingest URL,
  target and environment. Saving checks the ingest's `GET /v1/config` and
  shows whether it is ready.

The SDK is not copied into this tree. `tool/build_zip.mjs` bundles
`../php_sdk` into `citadel-arm/sdk/` when it builds the zip, so the SDK has
one source. The ARM Cloud Build (`citadel_core/cloudbuild.arm.yaml`) writes
the zip to the ingest's assets, where it is served as
`/sdk/v1/citadel-arm.zip`.

## Tests

```sh
php tests/run.php                          # unit checks, no WordPress needed
node tool/build_zip.mjs /tmp/citadel-arm.zip
```

## End to end (Docker WordPress)

`tool/wordpress_site/` runs WordPress at http://localhost:8796 with the built
zip installed. It also adds the `tests/e2e` mu-plugin, so that
`?citadel_arm_e2e=throw|die|js` raises a fault. Run a local ingest against
the Firestore emulator first; see `citadel_arm_service/bin/citadel_arm_ingest_local.dart`.
Set `ARM_LOCAL_TARGETS` and `ARM_LOCAL_BIND=0.0.0.0` so the container can
reach it.

```sh
cd tool/wordpress_site && ./e2e.sh   # builds, installs, activates, configures
docker compose -p citadel-arm-wordpress down -v
```
