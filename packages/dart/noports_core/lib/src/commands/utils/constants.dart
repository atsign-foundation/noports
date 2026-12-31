const defaultAppName = 'noports';
// const, not final: as a final map, any importer could change the grants
// that `noports activate` requests.
const defaultEnrollmentNamespaces = {
  'sshnp': 'rw',
  'sshrvd': 'rw',
  'noports': 'rw',
};
