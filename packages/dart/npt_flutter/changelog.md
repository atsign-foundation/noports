## 1.9.7+34

- FEAT: Connection folders, saved with the atSign and ordered by drag and drop.
- FEAT: A folder's Start all starts the chosen connections one at a time.
- FEAT: Favorite folders in the menu bar menu.
- FEAT: Search and sort connections, with favorites first.
- FEAT: A Folder field in the connection form.
- FEAT: Exported profiles keep their favorites.
- FIX: When activating an atSign fails, from the activation dialog or an
  activation file, the app log names the type of error.
- FIX: When an activation file can't be read, the app log gives the number of
  the entry at fault, or the line where the file isn't valid YAML.
- FIX: When the atServer refuses an activation key, the error says the key may
  have already been used, whether it came from a file or the activation dialog.
- FIX: Signing in with an atKeys file that isn't valid JSON says so, and gives
  the position where it stops being valid.
- FIX: The activation dialog no longer stays on its spinner when the registrar
  fails or doesn't answer: after an error, or 30 seconds without an answer, it
  says the request failed and closes or returns to the PIN step.
- FIX: Tunnels reconnect automatically after the daemon's device reboots,
  instead of leaving the profile stuck on "starting" until the app is
  relaunched.
- FIX: Keep-alive retry now covers startup failures too, not just drops after a
  successful connection.
- FIX: Keep-alive backs off when a tunnel keeps failing to start, from 5
  seconds up to a minute between attempts, and stopping takes effect at once
  rather than after the wait.
- FIX: A profile that is connecting, or waiting to retry, can be stopped from
  its status indicator in the main window, not only from the tray.
- FIX: Signing out stops every profile, including ones still connecting or
  waiting to retry, instead of leaving them retrying in the background.
- FIX: The enrollment dialog keeps a request until it is approved, denied or
  expires. Leaving the waiting screen or quitting the app keeps it, and the
  next sign-in through the Authenticator waits on it again. Cancel asks first,
  then abandons the request and returns to the OTP prompt, which says a new
  OTP from another enrollment is needed and asks for the old request to be
  denied in the Authenticator. A request the manager revokes returns to the
  OTP prompt and says so. A wait that ends because the atServer can't be
  reached keeps the request instead of reporting it denied.
- FIX: Signing in with an atKeys file backs its keys up to the keychain even
  when the keychain still holds an enrollment request this device was waiting
  on, once the atServer has accepted the file's keys. The request's pending
  keys are dropped, and the app log names it so it can be denied in the
  Authenticator. Until now every later sign-in went back to the old request.
- CHORE: at_client_flutter is now 2.0.0, bringing at_client 4.0.0. Signing in,
  activating and enrolling keep using the app's existing local store.
- FIX: Deleting the selected profiles leaves running ones alone, including a
  keep-alive profile waiting to retry and one started while the delete was
  being confirmed.
- FIX: Confirming the connected profiles prompt when switching, adding or
  signing out of an atSign stops keep-alive profiles, instead of them
  reconnecting a few seconds later.
- FIX: Deleting a profile that is still connected stops its connection,
  instead of leaving it running in the background.
- FIX: The tray menu updates when a favourite profile's name or status
  changes, instead of waiting for another change to refresh it.
- FIX: Stopping a connection ends the sessions open through it within 30
  seconds, even one whose program has stopped reading. A session closes once
  data has waited two minutes for either end to read it.
 - FIX: The Authenticator no longer lists a request that was approved or denied
  elsewhere: the Requests list and its badge are read again from the Atsign
  Server when the window regains focus, and keep what they showed if a read
  fails.
- FIX: Policy logs take a heartbeat's device name from its key.
- BUILD: at_client 4.7.0, at_auth 4.2.1, at_chops 3.11.0 and at_client_cli
  1.4.0

## 1.9.6+33

- FIX: Two operations that need the app's keys at the same moment no longer fail
  with "Self encryption key is not set for current atSign". at_client_flutter is
  now 2.0.0-rc5, bringing at_client 3.15.0-rc6.
- FIX: An atSign field shows an error for an atSign longer than 55 characters,
  the most an atSign can have, and Sign in and Next go ahead only once the
  atSign field holds a valid atSign.
- FIX: Connections act on the device's first response and ignore any later ones,
  and act on the first response from the relay they asked, ignoring any later
  responses.
- FIX: Connections work when the device or the relay shares the app's atSign.

## 1.9.5+32

- FEAT: A dot beside the atSign shows whether its atServer connection is online, offline or refused, with the reason in its tooltip.
- FEAT: Onboarding errors say what went wrong, rather than reporting a generic authentication failure.
- FEAT: Connections use the stronger ESCR relay authentication wherever the relay and the device support it.
- REFACTOR: Sign-in, activation and enrollment run through at_client. A pending enrollment request expires when the atServer says it has, rather than 48 hours after the app sent it.
- REFACTOR: at_client_flutter is the app's only direct atSign dependency, now 2.0.0-rc4. It brings at_client 3.15.0-rc5, with its fixes for upgrading from the at_client 3.14.0 that 1.9.4+31 shipped, and at_auth 4.0.0-rc4.
- FIX: atSigns saved by 1.9.3 or earlier sign in.
- FIX: Stopping a connection also ends the sessions already open through it.
- FIX: The policy log's summary shows why a request was denied, wrapping onto up to four lines rather than being cut off after one.
- FIX: A demo profile download that fails, or takes more than 30 seconds, says the import failed instead of leaving the progress indicator up for good.
- FIX: Exporting profiles says "File Saved" only once the file has been written, and says when it could not be saved.
- FIX: Switching to another atSign signs in the way the sign-in page does: a revoked or still-pending enrollment is picked up again, any other failure says what went wrong, and a switch that doesn't sign in ends on the sign-in page instead of silently leaving the app with no connection. It also uses that atSign's own root domain rather than the current one's.
- FIX: An atSign that has never saved settings gets the default settings, instead of a "Profile failed to load" error on the Settings page. A settings load that does fail is logged with its stack trace.

## 1.9.4+31

- FIX: Merged run/stop action into status indicator for resize-friendly profile rows.
- FIX: Connections screen uses full available space instead of fixed-size card overlay.
- FIX: Profile columns use flexible layout so device name and service mapping no longer truncate.
- FEAT: APKAM enrollment dialog with approval wait and revocation error handling.
- FEAT: Disable sign-in button while atsign activation is in progress.
- FEAT: Revoked enrollment error messaging.
- FEAT: Onboarding error dialog with improved error descriptions.
- FEAT: Authorization features restored (pending enrollment requests).
- FIX: Remove Atsign dialog now scrolls when the atsign list exceeds dialog height.
- FIX: Switching atsigns preserves the current nav bar tab selection.
- FIX: macOS sandbox error when writing .tmp backup key files.
- FIX: File picker and directory picker use correct default paths.
- FIX: OTP error messages surface faster during atsign activation.
- FIX: Enrollment pending requests count bug resolved.
- FIX: Better error messaging in activate_util.dart.
- FIX: profile_repository.dart error handling.
- FIX: settings_action_button layout wrap issue.
- FIX: custom_container.dart layout.
- FIX: file_picker breaking API change adapted.
- FIX: switch_atsign_button.dart uses AuthService directly instead of removed AtOnboarding.
- REFACTOR: Replaced the use of `String` atsign with the `Atsign` class.
- REFACTOR: Where a String atsign is hardcoded or retrieved, `.toAtsign()` is applied.
- REFACTOR: Rename all use of the old 'atSign, AtSign' spelling with new 'atsign, Atsign' spelling.
- REFACTOR: AtOnboardingConfig replaced with direct AuthService calls.
- REFACTOR: PendingRequestsCountCubit uses FlutterEnrollmentService with explicit lifecycle.
- CHORE: Migrate dependencies to at_client_flutter.
- CHORE: Remove at_client_mobile, at_onboarding_flutter, at_contacts, at_contacts_flutter.
- CHORE: Slim down pubspec.yaml dependencies and dev dependencies.
- CHORE: Remove win32 dev dependency (unused).
- CHORE: Override phosphor_flutter with Flutter 3.x compatibility fork.
- CHORE: Updated localization strings.

## 1.9.3+30

-FIX: Back Up Dialog Save button is centered when back button isn't shown.

## 1.9.2+29

-FIX: Activation Dialog Final Title Text changed and Title Icon removed.
-FIX: Back button added to the Save Back Up Dialog.
-FIX: Sign In occurs with the last Atsign in the activation file When Multi-Activation completes.

## 1.9.1+28

- FEAT: windows release automation in GitHub
- CHORE: dart pub get

## 1.9.0+27

- FEAT: Get Started Dialog Added
- FEAT: Sign In Dialog Added
- FEAT: MultiActivation Flow Added
- FIX: Added and Updated descriptions for better clarity along with their language translations.

## 1.8.1+26

- FIX: Backup Key Dialog is shown when user activate an atSign from the get started button.
- FIX: Properly dispose of pin controller and focus node in ActivateAtsignDialog.
- FIX: update error handling for invalid OTP in OnboardingApkamDialog.
- FIX: cursor doesn't jump to the end of the text field unless "@" was auto add to the atsign field.
- FIX: updated and completed localization strings for profile_connect_uri_field strings, removed legacy code.

## 1.8.0+25

- FEAT: App now supports IPv6 and IPv4 numeric entries for local and remote host.
- FIX: Local port and Remote port are aligned correctly.
- FIX: Info SnackBar prefix text now visible.
- FIX: No Error SnackBar is shown when user cancels backing up their key.
- FIX: Policy Screen layout update for better spacing.
- FIX: Standardize widget styles, enhance form validation and improve layout consistency across policy forms.
- FIX: enrollment appName set to `noports` to be consistent with noPorts cli tools.
- FIX: Enrollment Dialog cannot be dismissed once the enrollment process starts
- FIX: Policy and Authorization Screen refreshes after switching atsign.
- FIX: Added a default tool tip to prevent garbled tool tips on the Windows tray Icon
- FEAT: Added auto start of application via URI in configuration of connections
- FEAT: User can Add atsign from the switch atsign button.
- FIX: On Windows the tool tray now has Icons to indicate status (Windows cannot do color in tool tray)
- FIX: In the tool tray now when you click settings you get to the app and the settings page
- FEAT: On Windows clicking the tool tray Icon for a favourite will open the app and connect, if already connected will simply disconnect
- FIX: Updated copyright year to 2026.
- FEAT: Demo Profile uses http as the default protocol.

## 1.7.0+24

- FEAT: App now supports use of atDirectories other than root.atsign.org
- FEAT: App now supports use of atServer proxy services
- FIX: When policy rules are updated in the app, they are now picked up by
  the policy service in near-real-time
- FIX: Policy info being displayed on the policy view is now auto-refreshed
  after an edit has been saved.

## 1.6.4+23

- FIX: policy permit open host and port form validation

## 1.6.3+22

- **FIX**: atSigns are no longer removed from the keychain after an enrollment occurs on windows devices.

## 1.6.2+21

- **CHORE**: Temporarily Removed the policy status light and policy view logs button.

## 1.6.1+20

- **FIX**: Fixed a bug where policy status light timestamping was out of sync

## 1.6.0+19

- **FEAT**: New policy page for policy management and policy logs viewing
- **FEAT**: New app bar
- **FEAT**: New 443 checkbox in dashboard connections profile management which: 1. enables `--443` and 2. inherently forces use of relay ESCR auth mode (so that 443 mode can work).
- **TEST**: Unit and integration tests added.
- **FIX**: Localization added for unlocalized strings.
- **FIX**: Updated onboarding widget to reflect management portal website UI.
- **FIX**: Updated connection screen screen empty profile state UI.
- **FIX**: Moved version number, switch atSign and Sign Out button from settings page to the appbar.
- **FEAT**: Updated Profiles to set localHost property.
- **FIX**: Added export logs to the top right of the onboarding/start screen.
- **FIX**: Renamed "Reset atSign" to "Remove atSign and move it from the bottom right to the top right of the onboarding/start screen.
- **FIX**: Replaced simple and advance preview image from the settings screen.
- **FEAT**: New keep alive checkbox that keeps connection alive
- **FEAT**: Policy status light that indicates whether the policy server is alive or not

## 1.5.0+18

- **FIX**: changed imports for app_localization.dart

## 1.3.0+16

- **FIX**: Prevented MissingPluginException on Windows by calling setVisibleOnAllWorkspaces only on macOS in TrayManager initState
- **FIX**: Version number visible on settings navigation rail by making it scrollable on windows.
- **FIX**: Settings hint message widget removed since a failed profile load is an expected behavior and not a bug.
- **FIX**: authorization icon is now greyed out when it's not available to be pressed on a non-dashboard screen and primary color when app is on the authorization screen.
- **FEAT**: demo profile is downloaded and added to profile screen by pressing the try now button.
- **FEAT**: atSigns can be switched in the settings screen.
- **FIX**: NoPorts logo changed to the correct one.
- **CHORE**: Client atSign changed to NoPorts atSign.

## 1.2.0+15

- **FIX**: Authorization screen
- **FIX**: Backup Key is implemented correctly.
- **FIX**: Added Localization support for the authentication feature.
- **FIX**: Removed current atsign to settings screen side panel.
- **FIX**: Profiles below the deleted profile are now responsive.
- **FIX**: Tooltips messages are centered in the profile columns.
- **FEAT**: Added Version Number on the onboarding and settings screen.
- **FEAT**: New profile can be created by pasting Json and Yaml formatted information.
- **FEAT**: Added current atsign to app bar so it is available on all screens.
- **FEAT**: Profile buttons maintains responsiveness even when profiles are outside the scroll view for hours.

## 1.0.0

- Initial version
