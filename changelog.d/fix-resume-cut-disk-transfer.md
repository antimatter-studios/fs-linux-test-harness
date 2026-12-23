### Fixed

- **A published disk download that is cut continues where it stopped.** The next
  attempt asks only for the bytes after the last verified chunk, and the log says
  how long each cut attempt took. Every chunk and the whole disk are still checked.
