/// The schema numbers a configuration may carry.
const Set<int> supportedSchemas = {1};

/// The schema numbers a status may carry.
const Set<int> supportedStatusSchemas = {1};

/// The most bytes of JSON text either record's `parse` accepts.
const int maxRecordBytes = 256 * 1024;

/// The most tunnels a configuration may hold.
const int maxTunnels = 64;

/// The most tunnels a status may report.
const int maxStatusTunnels = 64;

/// The most relays a tunnel may name.
const int maxRelays = 8;

/// The most configuration schemas a status may list as read.
const int maxReadsSchemas = 16;

/// The most characters a turned-down reason may hold.
const int maxReasonCharacters = 500;

/// The most characters a NoPorts package version may hold.
const int maxPackageVersionCharacters = 64;

/// The largest configuration version.
const int maxVersion = 2147483647;

/// The largest restart total a status may report.
const int maxRestarts = 2147483647;
