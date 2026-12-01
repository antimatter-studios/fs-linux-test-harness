### Fixed

- Guest shutdown detaches the mounts that pin test namespaces without waiting for their users. A mount that stalls during detach is named in the guest log after a bounded wait.
