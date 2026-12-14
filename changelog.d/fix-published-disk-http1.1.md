### Fixed

- A published guest disk downloads over HTTP/1.1. ghcr.io drops a long blob
  stream over HTTP/2 with `curl: (92) … PROTOCOL_ERROR` part-way, and every
  retry restarts from the first chunk: run 49150229479's debian-13 core smoke
  spent 69 minutes on three tries that each ended that way, then ran out of its
  90-minute budget before the guest had finished its checks. The same fault
  failed the `zfs-gated` and both TCG legs of run 49142270666. HTTP/1.1
  transfers the same verified disk in seconds.
