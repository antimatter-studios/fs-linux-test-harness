### Fixed

- **`install-virtiofsd` and `install-chore` run on Node.js 24.** They ran
  `actions/cache@v4`, which targets the deprecated Node.js 20, so every job
  that called them was annotated. They now run `actions/cache@v6`, which needs
  Actions runner 2.327.1 or newer (#449).
