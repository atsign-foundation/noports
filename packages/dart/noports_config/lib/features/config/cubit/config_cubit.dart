import 'dart:io';

import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:noports_config/features/config/config_repository.dart';
import 'package:noports_config/features/keys/keys_repository.dart';
import 'package:noports_config/features/config/model/config_schema.dart';
import 'package:noports_config/features/config/model/sshnpd_config_document.dart';
import 'package:noports_config/platform/atsigns.dart';
import 'package:noports_config/platform/device_names.dart';
import 'package:noports_core/sshnpd.dart';

enum ConfigStatus { initial, loading, ready, error }

class ConfigState extends Equatable {
  ConfigState({
    this.status = ConfigStatus.initial,
    this.doc,
    this.savedSource,
    this.existed = false,
    this.error,
    this.yamlError,
    this.showAdvanced = false,
    this.saving = false,
  }) : source = doc?.source ?? '';

  final ConfigStatus status;

  /// Working copy. Mutated in place by the cubit.
  final SshnpdConfigDocument? doc;

  /// Snapshot of [doc]'s text taken when this state was created. It must be
  /// a stored value, not a getter: consecutive states share the same [doc]
  /// object, so a getter would make old and new states compare equal and
  /// the bloc would swallow the emit.
  final String source;

  /// Text as last loaded from or written to disk, for dirty tracking and
  /// revert.
  final String? savedSource;

  /// Whether the file existed on disk when loaded.
  final bool existed;
  final String? error;

  /// Set when the raw YAML editor holds text that does not parse.
  final String? yamlError;
  final bool showAdvanced;
  final bool saving;

  bool get isDirty => doc != null && source != savedSource;
  bool get isUnconfigured => doc?.isUnconfigured ?? true;
  List<ConfigProblem> get problems => doc?.validate() ?? const [];

  ConfigState copyWith({
    ConfigStatus? status,
    SshnpdConfigDocument? doc,
    String? savedSource,
    bool? existed,
    String? error,
    String? yamlError,
    bool? showAdvanced,
    bool? saving,
    bool clearError = false,
    bool clearYamlError = false,
  }) {
    return ConfigState(
      status: status ?? this.status,
      doc: doc ?? this.doc,
      savedSource: savedSource ?? this.savedSource,
      existed: existed ?? this.existed,
      error: clearError ? null : error ?? this.error,
      yamlError: clearYamlError ? null : yamlError ?? this.yamlError,
      showAdvanced: showAdvanced ?? this.showAdvanced,
      saving: saving ?? this.saving,
    );
  }

  @override
  List<Object?> get props => [
    status,
    source,
    savedSource,
    existed,
    error,
    yamlError,
    showAdvanced,
    saving,
  ];
}

/// Owns the working copy of sshnpd.yaml for the whole app.
class ConfigCubit extends Cubit<ConfigState> {
  ConfigCubit(this._repo) : super(ConfigState());

  final ConfigRepository _repo;

  ConfigRepository get repository => _repo;

  Future<void> load() async {
    emit(state.copyWith(status: ConfigStatus.loading, clearError: true));
    try {
      final r = await _repo.load();
      emit(
        ConfigState(
          status: ConfigStatus.ready,
          doc: r.doc,
          savedSource: r.existed ? r.doc.source : null,
          existed: r.existed,
          showAdvanced: state.showAdvanced,
        ),
      );
    } catch (e) {
      emit(state.copyWith(status: ConfigStatus.error, error: e.toString()));
    }
  }

  void toggleAdvanced([bool? value]) =>
      emit(state.copyWith(showAdvanced: value ?? !state.showAdvanced));

  /// Sets one form field. [value] is already of the right Dart type for the
  /// field kind (String, int, bool, `List<String>` or null).
  void setField(ConfigField field, Object? value) {
    final doc = state.doc;
    if (doc == null) return;
    doc.set(field.path, normalizeForField(field, value));
    emit(state.copyWith(clearYamlError: true));
  }

  /// Atsign fields always store the "@name" form, whatever was typed, so
  /// a bare "alice" becomes "@alice" rather than an invalid value in the
  /// YAML (and a keys file the app then cannot find). Anything that is not
  /// an atsign at all is kept as typed so validation can name it.
  static Object? normalizeForField(ConfigField field, Object? value) {
    switch (field.kind) {
      case FieldKind.atsign:
        if (value is! String) return value;
        return Atsigns.normalize(value) ?? value.trim();
      case FieldKind.atsignList:
        if (value is! List) return value;
        return [
          for (final v in value)
            Atsigns.normalize(v.toString()) ?? v.toString().trim(),
        ];
      default:
        // The daemon snakifies the device name before checking it, so the
        // file holds what clients will have to type.
        if (field.option == SshnpdOption.device && value is String) {
          return DeviceNames.snakify(value);
        }
        return value;
    }
  }

  /// Convenience used by the wizard and keys import.
  void update(void Function(SshnpdConfigDocument doc) edit) {
    final doc = state.doc;
    if (doc == null) return;
    edit(doc);
    emit(state.copyWith(clearYamlError: true));
  }

  /// Replace the whole document from the raw YAML editor. Invalid YAML is
  /// reported through [ConfigState.yamlError] and leaves the document as is.
  void replaceYaml(String yaml) {
    try {
      final doc = SshnpdConfigDocument.parse(yaml);
      emit(state.copyWith(doc: doc, clearYamlError: true));
    } catch (e) {
      emit(state.copyWith(yamlError: e.toString()));
    }
  }

  /// Returns true on success. Validation problems are exposed through
  /// [ConfigState.problems]; the caller decides whether to show them.
  ///
  /// [andThen] is a shell script run right after the file is written, in
  /// the same privileged call where the write itself needs one, so the
  /// user sees a single prompt for "save and restart" (Linux: pkexec).
  /// [ownerGroup] as on [ConfigRepository.save].
  /// What [save] reports when the file changed on disk and [save] was not
  /// told to overwrite it; callers match on it to offer the choice.
  static const changedOnDiskError =
      'sshnpd.yaml changed on disk since the app loaded it.';

  /// The start of the error [save] reports when sshnpd's own resolution
  /// refuses the staged text; callers match on it to offer "save anyway"
  /// (the installed daemon may be older or newer than this app's rules).
  static const daemonRefusalPrefix = 'sshnpd would refuse this configuration';

  /// Set before [_save]'s first await and cleared when it returns.
  /// [ConfigState.saving] cannot stand in for it: that is only emitted
  /// after the gates, and the gates themselves await the disk.
  var _saveInFlight = false;

  /// Whether a [save] is running right now. Callers that would report a
  /// refused save to the user check this first: the attempt already
  /// running reports for itself.
  bool get saveInFlight => _saveInFlight;

  Future<bool> save({
    bool force = false,
    bool overwrite = false,
    String? andThen,
    String? ownerGroup,
  }) async {
    // A second call while one runs (a double-click) would pass every
    // gate and write — and prompt for a password — twice. The attempt
    // already running reports for both.
    if (_saveInFlight) return false;
    _saveInFlight = true;
    try {
      return await _save(
        force: force,
        overwrite: overwrite,
        andThen: andThen,
        ownerGroup: ownerGroup,
      );
    } finally {
      _saveInFlight = false;
    }
  }

  Future<bool> _save({
    required bool force,
    required bool overwrite,
    required String? andThen,
    required String? ownerGroup,
  }) async {
    final doc = state.doc;
    if (doc == null) return false;
    // Each attempt speaks for itself: every gate below either emits its
    // own error or leaves none, so a caller that reads [state.error]
    // after a false return never acts on a leftover from an earlier
    // attempt.
    emit(state.copyWith(clearError: true));
    // The raw YAML editor holds text that does not parse: the document is
    // whatever last parsed, and writing that while saying "saved" would
    // silently discard what the user typed.
    if (state.yamlError != null) {
      emit(
        state.copyWith(
          error:
              'The YAML tab holds text that does not parse '
              '(${state.yamlError}). Fix it, or revert, before saving.',
        ),
      );
      return false;
    }
    _nameKeysForService(doc);
    if (!force && doc.validate().isNotEmpty) {
      emit(
        state.copyWith(
          // "the form": the Configuration tab's or the wizard's, whichever
          // the user is looking at.
          error:
              'The configuration has problems; fix the fields the '
              'form marks before saving.',
        ),
      );
      return false;
    }
    if (!force) {
      final refusal = await daemonRefusal(doc);
      if (refusal != null) {
        emit(state.copyWith(error: refusal));
        return false;
      }
    }
    // Every caller, not only the Configuration tab: an editor or a
    // package upgrade touched the file behind the app, and writing over
    // that unasked loses somebody's work. [force] does not skip this;
    // it answers a different question.
    if (!overwrite && await changedOnDisk()) {
      emit(
        state.copyWith(
          error:
              '$changedOnDiskError Reload to pick up those changes, '
              'or overwrite them.',
        ),
      );
      return false;
    }
    emit(state.copyWith(saving: true, clearError: true));
    try {
      await _repo.save(doc, andThen: andThen, ownerGroup: ownerGroup);
      emit(
        state.copyWith(saving: false, savedSource: doc.source, existed: true),
      );
      return true;
    } on PostSaveException catch (e) {
      // The file is on disk: the save succeeded. Only what was asked to
      // run after it failed; the caller reads it from [ConfigState.error].
      emit(
        state.copyWith(
          saving: false,
          savedSource: doc.source,
          existed: true,
          error: e.detail,
        ),
      );
      return true;
    } catch (e) {
      emit(state.copyWith(saving: false, error: e.toString()));
      return false;
    }
  }

  /// Whether the file changed on disk (another program, an editor) since
  /// it was loaded or last saved by this app. Callers ask before saving
  /// over it; a file this user cannot read without a privilege prompt is
  /// not checked.
  Future<bool> changedOnDisk() async {
    final baseline = state.savedSource;
    final onDisk = await _repo.currentText();
    // No baseline means the load found no file. A file on disk now was
    // created behind the app (a package install, say) and is as much an
    // outside change as an edit to one the app had read.
    if (baseline == null) return onDisk != null;
    return onDisk != null && onDisk != baseline;
  }

  /// Why the daemon would refuse to start on [doc], or null when it would
  /// not. This is sshnpd's own configuration resolution
  /// ([SshnpdConfigBroker.resolve]), run on the staged text before it
  /// reaches disk, so a value the daemon's parser refuses never gets
  /// saved with that refusal left for the next restart to discover.
  /// [SshnpdConfigDocument.validate] stays as the form's early, per-field
  /// warnings; this is the daemon's last word. Visible for tests.
  Future<String?> daemonRefusal(SshnpdConfigDocument doc) async {
    final Directory dir;
    try {
      dir = await Directory.systemTemp.createTemp('noports_config');
    } on FileSystemException {
      // Nowhere to stage the check. The gate not running is not the
      // daemon refusing: let the save proceed.
      return null;
    }
    final staged = File('${dir.path}${Platform.pathSeparator}sshnpd.yaml');
    try {
      await staged.writeAsString(doc.source);
      SshnpdConfigBroker().resolve(
        SshnpdOption.parseArgs(['--config', staged.path]),
      );
      return null;
    } on SshnpdConfigurationError catch (e) {
      // The message may name the staged file; the user knows it as their
      // sshnpd.yaml.
      return 'sshnpd would refuse this configuration: '
          '${e.message.toString().replaceAll(staged.path, 'sshnpd.yaml')}';
    } catch (_) {
      // The check itself broke (not the configuration): see above.
      return null;
    } finally {
      try {
        await dir.delete(recursive: true);
      } catch (_) {
        // A staging directory left behind in the system temp is harmless.
      }
    }
  }

  /// The daemon resolves `~/.atsign/keys` in its own account's home. Where
  /// that account's home is not this user's (Windows, whose MSI registers
  /// the service as LocalSystem; a Linux unit left on another account), a
  /// usable keyfile in this user's directory has to be named in the file,
  /// or the daemon looks in its own profile and finds nothing. Enrolling
  /// and importing write `keys:` themselves; this covers keys that were
  /// already on the machine when the app first ran. Only a file the
  /// daemon's account can read is named: LocalSystem reads everything,
  /// but a Linux unit on another account may not, and naming a path it
  /// cannot open breaks a daemon that would have found keys of its own.
  void _nameKeysForService(SshnpdConfigDocument doc) {
    if ((doc.keysFile ?? '').trim().isNotEmpty) return;
    final atsign = doc.atsign;
    if (atsign == null) return;
    final paths = _repo.paths;
    final serviceHome = paths.serviceHomeDir;
    if (serviceHome == null || serviceHome.path == paths.userHomeDir.path) {
      return;
    }
    final managed = paths.keysFileFor(atsign);
    if (!KeysRepository.looksLikeAtKeys(managed)) return;
    final uid = paths.serviceUid;
    if (uid != null && KeysRepository.readableBy(managed, uid) != true) {
      return;
    }
    doc.keysFile = managed.path;
  }

  void revert() {
    final saved = state.savedSource;
    if (saved == null) {
      load();
      return;
    }
    emit(
      state.copyWith(
        doc: SshnpdConfigDocument.parse(saved),
        clearYamlError: true,
      ),
    );
  }
}
