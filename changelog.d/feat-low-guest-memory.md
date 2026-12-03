### Changed

- The low resource profile, used by default in CI, boots with 1536 MiB of guest RAM. This caps how much host RAM the guest can fill with processes and caches. Hosts can still set `FLTH_SHARED_MEMORY` when a workload needs a different size.
