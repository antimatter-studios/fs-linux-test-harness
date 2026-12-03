### Changed

- **A disposable guest writes less to the host's drive.** Changed pages wait in
  memory for up to 10 minutes and the root commits every 10 minutes, so a file
  deleted before that is never written. `fsync` and direct writes are as before.
