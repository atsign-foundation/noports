# 0.1.0

- The configuration and status records of a NoPorts endpoint, with the rules
  that check them
- A status lists the configuration schemas the endpoint reads, and the README
  says how both records may change
- A status says which NoPorts version is installed and when the package was
  last installed or upgraded
- The names of the records an endpoint and its config Atsign share, and the
  grant an endpoint needs for them
- `configAtsignSetting`, the pointer at which `atsc services` reads the config
  Atsign in an endpoint's settings file
- `statusRecordDevice`, the device a status record's name is for
