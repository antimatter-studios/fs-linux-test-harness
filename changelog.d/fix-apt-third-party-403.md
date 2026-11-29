### Fixed

- Runner setup refreshes only the Ubuntu package index and, when installing Vagrant, the HashiCorp index. Outages from unrelated apt sources cannot block QEMU or Vagrant installation (#307).
