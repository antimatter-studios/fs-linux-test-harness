### Fixed

- **Boot retries keep CI output short.** Failed attempts preserve their full
  console logs under `tmp/logs`, and the console tail prints when retries run out.
