# WattPulse cost calculator (PWA)

An installable, offline calculator for what a device costs to run. It uses the same integer arithmetic
as `wattpulse --cost` and is tested against the same golden cases in
[../tests/cost/cases.tsv](../tests/cost/cases.tsv).

There is no backend, no build step, no account and no analytics. The app makes no network requests
after the first load.

## Run it locally

From the repository root:

```bash
make web
```

That serves the app on <http://localhost:18650/>. 18650 is the size of a lithium-ion cell, and it is not
a port anything else on a normal machine claims. Any free port works if you prefer another:

```bash
python3 -m http.server 18650 -d web
```

Open <http://localhost:18650/>. A plain `file://` open will not register the service worker, and module
imports may be blocked, so use a server even for a quick look.

## Deploy it

Copy the contents of this directory to any static host. On Forgejo, enable Pages for the repository and
publish this directory, or serve it from a subpath of an existing site. All URLs are relative, so a
subpath such as `/wattpulse/cost/` works without changes.

## Install on a phone

Open the hosted page, then use the browser's "Add to home screen" or "Install app". It opens without
browser chrome and keeps working with no connection.

## Updating

Bump `CACHE` in `sw.js` whenever the shell changes. The activate handler deletes the old cache, so a
phone picks up the new version on the next load. There is no other release step.

## Test

```bash
tests/cost/run-cost-tests.sh
```

This runs the browser arithmetic against the shared cases, and `make check` includes it. Node is the
only requirement; the suite is skipped when Node is not installed.

## Privacy

Watts, currency and schedule values are kept in `localStorage` on the device. Share links carry the
same values in the query string, so a link contains only what you typed. Nothing is sent anywhere.
