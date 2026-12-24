### Fixed

- **A stopped session or `up` does not wait for a process that is already dead.** Where
  nothing reaped a dead member of the command's process group, as under a container's
  init that reaps nothing, the stop took five seconds longer than it had to.
