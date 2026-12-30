Feature: An endpoint runs the tunnels its configuration lists

  Each endpoint has a configuration: a short list saying whether its NoPorts
  daemon (sshnpd) should run, and which tunnels (npt) it should keep open.
  The command `atsc services apply` reads that configuration and starts or
  stops services until the endpoint matches it. Then it writes a status
  saying what is running, when that differs in more than its time from the
  accepted status the endpoint keeps, or when the accepted one is four hours
  old. Last, it sends its config Atsign a heartbeat, which says that the
  endpoint is alive and which status it keeps; what is running is said only by
  the status. It runs by itself shortly after the endpoint boots and again as
  each run ends, and anyone can run it by hand.

  A run then stays: it watches for a change of the configuration and of the
  services, and acts on each within seconds; a service that goes down again
  after the run started it waits for the run's next heartbeat, or its next read
  of the configuration. It ends 10 minutes after its start, or when the settings
  file changes, and the timer starts the next. After a change of the settings
  file that can be up to about 6 minutes later. A run keeps in memory nothing
  that the next one needs. When the settings file says services: stay: false, a
  run ends as soon as it has applied the configuration, written its status if
  due and sent its heartbeat, and one runs every 5 to 6 minutes.

  In these scenarios the endpoint is @endpoint_1, with device name
  "endpoint_1". It needs to reach an MQTT broker on port 1883 of another
  device, @hub. The broker can only be reached through a NoPorts tunnel.

  Where things live:
  - The endpoint knows who it is (its Atsign, device name and keys) and its
    config Atsign from its own settings file, /etc/noports/sshnpd.yaml: the
    config Atsign is the setting services: config-atsign. It may be the
    same Atsign as the policy Atsign (access: policy) or another. The
    configuration cannot change any setting of the endpoint or the daemon.
    In these scenarios the config Atsign is @vault.
  - The configuration is a record the config Atsign shares with the
    endpoint: @endpoint_1:config.endpoint_1.fleet.atsc@vault. It lives on
    @vault's atServer, which no enrollment of @endpoint_1 can write. The
    endpoint's enrollment holds endpoint_1.fleet.atsc for reading and
    writing, beside the namespaces NoPorts needs. The endpoint keeps a copy
    of the last one it ran, for when it cannot be read.
  - The status is a record the endpoint shares with its config Atsign:
    @vault:status.endpoint_1.fleet.atsc@endpoint_1, in the same namespace.
    No other device's enrollment on @endpoint_1 can read or write it. Once
    @endpoint_1's atServer accepts a status, the endpoint keeps a copy of it,
    with the time, until it next writes one, to tell whether a later status
    has changed or the accepted one is four hours old.
  - The heartbeat is not a record. It is a notification to @vault only, named
    @vault:heartbeat.endpoint_1.fleet.atsc@endpoint_1, which expires after 2
    minutes and is marked ephemeral where @endpoint_1's atServer supports
    that; an atServer that supports it holds it in memory until it expires and
    never writes it to its store. Its value is the id of the accepted status the
    endpoint keeps, 32 random hex digits made new each time a status is written,
    the four-hourly one included. @vault compares it with the id in the status
    it holds, and reads the status again when they differ. @vault knows which
    endpoint sent it from the notification's sender and the device in its name.
  - Keys: Control Center publishes @endpoint_1's namespace key at
    endpoint_1.fleet.atsc before it approves the device, and @vault seals
    the configuration to it. @vault publishes one namespace key at
    fleet.atsc, and every endpoint seals its status to it, keeping its own
    copy of the status's content key under endpoint_1.fleet.atsc.
  - The NoPorts package notes when it was installed, upgraded or reinstalled in
    the file /var/lib/noports/installed, which only root can change.

  Races: only one run works at a time, so two runs can never mix their changes.
  A run that stays holds the lock until it ends, and does one thing at a time:
  a notification, a look at the services and a request to stop that come
  together never overlap, and a notification that comes while the
  configuration is being read has it read once more. systemd's stop also ends
  the systemctl calls a run has in hand, so a run tells nobody what it saw of
  the services once it is asked to stop. @endpoint_1's atServer can send the
  notification of a new configuration before it replaces its own copy of the
  old one, so a read that a notification prompts goes to @vault's atServer.
  A tunnel that starts after the settings file has changed uses the new
  settings, so a run that stays ends when it finds the file changed, rather than
  restart the tunnel for not matching the old ones.
  A read by @vault that bypasses the cache while a run is writing can leave the
  older status as the copy on @vault's atServer until the next status reaches
  it, which is after the status next changes, or when the accepted one is four
  hours old.
  Replay: only @endpoint_1's atServer or @vault's could hand back an old
  configuration, and we do not design against that. @endpoint_1's atServer
  may answer from its copy of @vault's record for as long as the ttr @vault
  sets on it, so a run that does not stay picks a new configuration up at the
  first run after that copy expires. @vault's atServer keeps its copy of a
  status until the next one reaches it. A status's time says when it was made, not when the
  endpoint last ran: an unchanged status is written again only
  once it is four hours old, so a time some hours old does not say the
  endpoint has stopped, and a recent one does not say it is still running. A
  status write that is refused, fails, gets no answer or is interrupted leaves
  the endpoint with no accepted status, so its next run writes the status even
  if it has returned to an earlier one.
  DoS: the only writer of the configuration is the config Atsign, which
  already decides what the endpoint runs. Any Atsign can share a record with
  @endpoint_1; the endpoint reads only the one its config Atsign shares, by
  name. Each run that does not stay shares at most one status with the config
  Atsign, and none when only its time would differ from the accepted one it
  keeps, until that one is four hours old. One that stays shares a status in
  which more has changed as soon as it finds it, but one in which only totals of
  restarts have risen no sooner than its next heartbeat. So a service that keeps
  restarting has it share one status as the service turns failing, and then at
  most one every 5 minutes.
  The config Atsign's atServer stores one copy per endpoint, replaced by each
  status shared with a write and a commit that the config Atsign's syncing
  clients pull.
  Forgery: every part of a tunnel is checked before anything is started, so
  nothing in a configuration can add options to a command.
  Impersonation: the endpoint's Atsign, keys and device name are its own.
  Forgery (configuration): the endpoint's own keys cannot change what its
  config Atsign shares, because @endpoint_1's atServer refuses a write of a
  record whose sharer is another Atsign, and a delete reaches only the
  endpoint's own storage, never @vault's; another device enrolled on
  @endpoint_1 cannot read it. A record another Atsign shares is a different
  record, which the endpoint never reads. Only root on the endpoint can
  change config-atsign, and root already holds the endpoint's keys.
  Impersonation (configuration): another device enrolled on the same Atsign
  cannot read this endpoint's configuration; this holds only while its
  enrollment holds nothing on "atsc", "fleet.atsc" or "*".

  Races (version and install time): an upgrade ends a run of the old version
  before it notes the install time. A run that overlaps an upgrade can report
  the new value of one beside the old value of the other; the first run after
  the upgrade has finished reports both right.
  Replay (version and install time): only @endpoint_1's atServer or @vault's
  could hand back an old status, and we do not design against that.
  Forgery and impersonation: the status can be written only by the
  endpoint's own enrollment and by enrollments approved for every namespace
  on @endpoint_1, which already control the endpoint. Another device on the
  same Atsign cannot write or read it, so it cannot report for this one. Nor
  can it replace or remove the copy @vault's atServer keeps, because
  @endpoint_1's atServer refuses to send its notifications of this endpoint's
  status. This holds only while the other device's enrollment holds nothing
  on "atsc", "fleet.atsc" or "*".
  DoS: the version is at most 64 characters. Only root can write the install
  file, and root already controls the endpoint.

  Could not be read: the status says only whether the endpoint lacked the
  configuration's key, or could not read it for another reason, never the
  reason itself, which stays in the local status and the journal. Neither says
  that waiting will help: some endpoints are never given the key.
  Forgery (could not be read): the writers of the status, named under
  "Forgery and impersonation" above, can already write any of it; the field
  gives them nothing new.

  Heartbeat (what it says): that atsc services apply has just run and reached
  @endpoint_1's atServer. It says nothing about whether any service is working.
  Heartbeat (who can read it): it is unencrypted, so @endpoint_1's atServer and
  @vault's can read its value and the endpoint's device name. The value is a
  random id that says nothing about what the status holds.
  Forgery and impersonation (heartbeat): it carries no signature; @vault goes by
  its sender. @endpoint_1's atServer sends a notification only as @endpoint_1,
  and one of this name only for an enrollment that may write under
  endpoint_1.fleet.atsc, as the writers of the status may.
  DoS (heartbeat): a run sends one, and one that stays another every 5 minutes.
  It waits at most 30 seconds for its connection to open and 30 more for
  @endpoint_1's atServer to take the heartbeat, and nothing sends it again.
  Nothing @vault or any other Atsign does makes the endpoint send more.

  Forgery and replay (notifications to a run that stays): a notification is
  only a prompt to read the configuration record again. The run never opens
  its value and never acts on what it holds.
  Impersonation (notifications): the run goes by the notification's sender and
  its whole name, which only @vault's enrollments that may write the record,
  @vault's atServer and @endpoint_1's can give it, and all it can have the run
  do is read.
  DoS (notifications): however many come, the run reads the record at most
  once every 5 seconds and still sends its heartbeat on time. atsc services
  logs nothing for one that is not the record's own.
  DoS (a run that stays): it holds two connections to @endpoint_1's atServer
  and one more process on the endpoint, for 10 minutes at a time.
  Looking at the services, every 5 seconds, uses no network and starts two
  systemctl processes, however many tunnels there are, and a third when the run
  has started something, beside one for each start or stop. A run that does not
  end is ended by systemd 15 minutes after its start.

  Forgery and impersonation (record names): atsc services records prints
  what the NoPorts installed on the endpoint uses; whoever could make it
  print other names already controls the endpoint.

  DoS (key housekeeping): the wait is bounded at 30 seconds, so a stalled
  atServer delays a run by at most that.
  Races (keys): sshnpd and atsc services both keep the namespace keys of the
  endpoint's enrollment, taking turns, with the daemon's key settings. Both
  find the first key at endpoint_1.fleet.atsc already published when whoever
  approved the enrollment published it, as Control Center does; a later key,
  after a revocation or a year, may be made by the device. atsc services
  publishes the daemon's namespace keys when they are not there yet. When
  @vault has published no key that covers the status, atsc services writes
  none and says so; it never writes its status under legacy encryption,
  whatever the daemon's allow-legacy-encryption setting says. It finishes its
  key housekeeping before it stops, unless the 30 second bound runs out.

  Background:
    Given a Linux endpoint whose settings file names Atsign @endpoint_1, device "endpoint_1" and config Atsign @vault
    And NoPorts is installed on it, and atsc services records lists the record names these scenarios use

  # What a configuration does

  Scenario: A tunnel that is switched on is opened
    Given the configuration lists a tunnel called "mqtt" to port 1883 on @hub, switched on
    And the tunnel listens on local port 11883 and goes through the relay @relay
    When atsc services apply runs
    Then the tunnel "mqtt" is running
    And a program on the endpoint that connects to localhost:11883 reaches the MQTT broker on @hub

  Scenario: A tunnel that is switched off is closed
    Given the tunnel "mqtt" is running and a program is using it
    And the configuration now has "mqtt" switched off
    When atsc services apply runs
    Then the tunnel "mqtt" is stopped and the program's connection is closed

  Scenario: A tunnel taken out of the configuration is closed and forgotten
    Given the tunnel "mqtt" is running
    And the configuration no longer lists "mqtt"
    When atsc services apply runs
    Then the tunnel "mqtt" is stopped and nothing about it is left on the endpoint

  Scenario: The daemon runs when the configuration says so
    Given the configuration says the daemon is on
    And the daemon is stopped
    When atsc services apply runs
    Then the daemon is running
    And its settings file is unchanged

  Scenario: The daemon is stopped when the configuration says so
    Given the configuration says the daemon is off
    And the daemon is running
    When atsc services apply runs
    Then the daemon is stopped

  Scenario: Nothing is restarted when nothing has changed
    Given the configuration has not changed since the last run
    When atsc services apply runs
    Then nothing is started, stopped or restarted

  Scenario: Changing one tunnel leaves the others alone
    Given the tunnels "mqtt" and "database" are running, both to @hub
    And the configuration changes "database" to reach @hub_2 instead, and nothing else
    When atsc services apply runs
    Then "database" is restarted and now reaches @hub_2
    And "mqtt" keeps running without a break

  Scenario: A tunnel changed by hand on the endpoint is put back
    Given someone on the endpoint has changed how the tunnel "mqtt" is run
    When atsc services apply runs
    Then "mqtt" runs as the configuration says again

  Scenario: Nothing the endpoint keeps about a tunnel holds the keys passphrase
    Given the settings file sets a passphrase for the endpoint's keys
    And the configuration lists the tunnel "mqtt", switched on
    When atsc services apply runs
    Then "mqtt" runs, unlocking the keys with the passphrase
    And no file the endpoint keeps about "mqtt" holds the passphrase

  Scenario: A new passphrase is used when a tunnel next starts
    Given the tunnel "mqtt" is running
    And the passphrase in the settings file has changed, and nothing else has
    When atsc services apply runs
    Then "mqtt" is not restarted
    And when "mqtt" next starts, it uses the new passphrase

  # Where the configuration comes from

  Scenario: The endpoint reads the configuration its config Atsign shares with it
    Given @vault has shared a configuration as @endpoint_1:config.endpoint_1.fleet.atsc@vault
    When atsc services apply runs
    Then the endpoint runs that configuration

  @forgery
  Scenario: The configuration comes from the config Atsign, whatever the policy Atsign is
    Given the settings file names @policy as the policy Atsign and @vault as the config Atsign
    And @policy has shared a configuration as @endpoint_1:config.endpoint_1.fleet.atsc@policy
    And @vault has shared another as @endpoint_1:config.endpoint_1.fleet.atsc@vault
    When atsc services apply runs
    Then the endpoint runs the configuration @vault shared

  @forgery
  Scenario: A configuration another Atsign shares is not read
    Given @hub has shared a configuration as @endpoint_1:config.endpoint_1.fleet.atsc@hub
    And @vault has shared no configuration with @endpoint_1
    When atsc services apply runs
    Then the endpoint runs as an endpoint with no configuration yet

  @forgery
  Scenario: An endpoint cannot change or delete the configuration its config Atsign shares
    Given @vault has shared a configuration as @endpoint_1:config.endpoint_1.fleet.atsc@vault
    When a program with the endpoint's keys writes that record, and then deletes it
    Then the write is refused
    And @endpoint_1's atServer refuses the write when it is sent to it directly
    And neither changes the configuration @vault shares
    And the endpoint, and @vault, still read the configuration @vault shared

  @forgery @impersonation
  Scenario: Another device on the same Atsign can neither read nor change this endpoint's configuration
    Given a second device "endpoint_1b" enrolled on @endpoint_1, granted endpoint_1b.fleet.atsc for reading and writing
    And @vault has shared a configuration as @endpoint_1:config.endpoint_1.fleet.atsc@vault
    When a program with the second device's keys reads that record, writes it, and deletes it
    Then @endpoint_1's atServer refuses all three
    And the endpoint still reads the configuration @vault shared

  Scenario: A new configuration is picked up at the next run
    Given the endpoint is running version 4 of its configuration
    And @vault has since shared version 5
    When atsc services apply runs
    Then the endpoint is running version 5

  Scenario: An endpoint with no configuration yet runs the daemon and no tunnels
    Given @vault has shared no configuration with @endpoint_1
    When atsc services apply runs
    Then sshnpd is running and no tunnel is running
    And the status says the endpoint has no configuration yet
    And the status says nothing about a configuration that could not be read

  Scenario: After a restart with no network, the endpoint runs its last configuration
    Given the endpoint was running version 4 of its configuration
    And the endpoint restarts while the network is down
    When atsc services apply runs
    Then everything version 4 lists is running

  Scenario: A machine enrolled as another device does not run the earlier device's configuration
    Given an endpoint that applied version 2 of the configuration of device "pump" on @endpoint_1,
      with its tunnel "echo" running
    And its settings now name device "valve" on @endpoint_2, with which @vault has shared no configuration
    When atsc services apply runs
    Then it stops the tunnel "echo"
    And the status it writes for "valve" names no configuration
    And atsc services status prints "Configuration: none yet"

  Scenario: A tunnel does not start from another device's saved configuration
    Given the same endpoint, before atsc services apply has run
    When the tunnel "echo" restarts
    Then it does not start, and says the saved configuration is another device's

  Scenario: A machine enrolled as another device runs the daemon again
    Given an endpoint that applied the configuration of device "pump" on @endpoint_1, with the daemon switched off
    And its settings now name device "valve" on @endpoint_2, with which @vault has shared no configuration
    When atsc services apply runs
    Then the daemon is running, as it is on an endpoint with no configuration yet

  Scenario: A tunnel atsc services refuses to run waits for the next apply
    Given atsc services tunnel refuses to run the tunnel "ssh": there is no saved configuration, it is another device's, it lists no tunnel "ssh", or it has "ssh" switched off
    When systemd starts npt@ssh
    Then atsc services tunnel exits 78 and systemd does not start it again
    And the next atsc services apply that wants the tunnel "ssh" starts it

  # The config Atsign setting

  Scenario Outline: Without a usable config Atsign, atsc services apply does nothing and says why
    Given the settings file's /services/config-atsign <is>
    And the endpoint was running version 4 of its configuration
    When atsc services apply runs
    Then nothing is started or stopped
    And it reads no configuration and shares no status
    And it says <what is wrong>, and exits 1

    Examples:
      | is                    | what is wrong                                                      |
      | is missing            | the settings file names no config Atsign at /services/config-atsign |
      | is not a valid Atsign | /services/config-atsign is not a valid Atsign                      |
      | is @endpoint_1        | the config Atsign must be another Atsign than the endpoint's own   |

  Scenario: Without a usable config Atsign, a tunnel does not start
    Given the settings file names no usable config Atsign
    When systemd starts the tunnel "mqtt"
    Then atsc services tunnel says what is wrong with /services/config-atsign and exits 78
    And systemd does not start it again until atsc services apply next runs with a usable config Atsign

  Scenario: Without a usable config Atsign, atsc services status says what is wrong
    Given the settings file names no usable config Atsign
    When someone runs atsc services status
    Then it says what is wrong with /services/config-atsign

  Scenario: A configuration saved from another config Atsign is not run
    Given an endpoint that applied version 2 of the configuration @vault shared, with its tunnel "echo" running
    And its settings now name config Atsign @vault2, which has shared no configuration with @endpoint_1
    When atsc services apply runs
    Then it stops the tunnel "echo"
    And the status it shares with @vault2 names no configuration

  # Configurations that are turned down

  Scenario: A configuration with something the endpoint does not understand is turned down
    Given the endpoint is running version 4 of its configuration
    And version 5 has a setting this version of NoPorts does not know
    When atsc services apply runs
    Then nothing changes: everything version 4 lists is still running
    And the status says version 5 was turned down, and why

  Scenario Outline: A configuration with a badly formed tunnel is turned down
    Given the stored configuration has a tunnel whose <part> is <value>
    When atsc services apply runs
    Then nothing changes
    And the status says the configuration was turned down, and why

    Examples:
      | part            | value                |
      | name            | my tunnel            |
      | Atsign to reach | hub                  |
      | device to reach | a name with spaces   |
      | host to reach   | localhost --srvd @x  |
      | port to reach   | 70000                |
      | local port      | 70000                |
      | relay           | relay1               |

  Scenario: Two tunnels cannot share a name or a local port
    Given the stored configuration has two tunnels that both listen on local port 11883
    When atsc services apply runs
    Then nothing changes
    And the status says the configuration was turned down, and why

  # Configurations that cannot be read

  Scenario: An endpoint that does not hold its configuration's key says so, and keeps running the last one
    Given the endpoint is running version 4 of its configuration
    And @vault has shared version 5, sealed with a key the endpoint's enrollment does not hold
    When atsc services apply runs
    Then nothing changes: everything version 4 lists is still running
    And the status says version 4 is running
    And the status says the configuration could not be opened because the endpoint does not hold its key

  Scenario: A new endpoint that does not hold its configuration's key starts nothing, and says why
    Given the endpoint has never run a configuration
    And @vault has shared a configuration, sealed with a key the endpoint's enrollment does not hold
    When atsc services apply runs
    Then nothing is started or stopped
    And the status says no configuration is running
    And it says the configuration could not be opened because the endpoint does not hold its key

  Scenario: Once the configuration can be read again, the status stops saying it could not
    Given the last status said the configuration could not be opened because the endpoint does not hold its key
    And the endpoint's enrollment now holds that key
    When atsc services apply runs
    Then the endpoint runs the stored configuration
    And the status says nothing about a configuration that could not be read

  # Runs that cannot read or share

  Scenario: When the configuration cannot be read, the endpoint carries on and the next run tries again
    Given the endpoint is running version 4 of its configuration
    And reading the configuration @vault shares fails, or gets no answer within 30 seconds, for any reason but a missing key
    When atsc services apply runs
    Then everything version 4 lists is still running
    And atsc services status and the journal say the configuration could not be read in this run, with the error as it was given
    And it still tries to share a status saying the configuration could not be read, and not why, unless the accepted status it keeps already says so and is less than four hours old
    And it exits 0

  Scenario: When the status cannot be shared, the run says so and the next run tries again
    Given the endpoint is running version 4 of its configuration
    And its status differs from the accepted status it keeps
    And sharing the status with @vault fails, or gets no answer within 30 seconds, for any reason
    When atsc services apply runs
    Then everything version 4 lists is still running
    And atsc services status and the journal say the status was not shared in this run, with the error as it was given
    And it exits 0
    And the endpoint keeps no accepted status, and the next run shares its status even if nothing else changed

  # Runs

  Scenario: Two runs at the same time take turns
    Given atsc services apply is already running, and ends within a minute
    When it is started a second time
    Then the second run waits until the first has finished

  Scenario: A run that has to wait more than a minute gives up
    Given atsc services apply has been running for more than a minute
    When it is started a second time
    Then the second run stops without changing anything, and says why

  Scenario: systemd does not stop a run while it waits for the lock or the atServer
    Given atsc services apply waits its full minute for another run
    And each of its four requests to @endpoint_1's atServer takes its full 30 seconds
    And its wait for key housekeeping takes its full 30 seconds
    When it runs on its timer
    Then systemd does not stop the run during those waits

  Scenario: A run lets its Atsign's key housekeeping finish before it stops
    Given the endpoint's configuration has the daemon switched off
    When atsc services apply runs
    Then before it stops, it waits at most 30 seconds for the key housekeeping its connection to @endpoint_1's atServer started
    And the journal does not say that housekeeping was stopped part way

  Scenario: A run does not wait more than 30 seconds for the key housekeeping
    Given the key housekeeping its connection to @endpoint_1's atServer started is still going after 30 seconds
    When atsc services apply runs
    Then it stops its connection after 30 seconds, and exits as it would have
    And the journal says the housekeeping had not completed

  Scenario: One tunnel that will not start does not stop the others
    Given the configuration lists the tunnels "mqtt" and "database"
    And "mqtt" cannot be started
    When atsc services apply runs
    Then "database" is running
    And the status says "mqtt" is failing

  Scenario: atsc services apply does not run as root
    When atsc services apply runs by itself, on its timer
    Then it runs as the same user as the daemon
    And it can start and stop the daemon and the tunnels, and no other service on the endpoint

  Scenario: atsc services stops when it cannot tell which user it runs as
    Given the endpoint cannot tell atsc services which user it runs as
    When atsc services apply runs, or a tunnel starts
    Then it stops without changing anything, and says it could not tell which user it runs as

  # Runs that stay

  Scenario: By default a run stays
    Given the settings file sets no services: stay
    When atsc services apply runs
    Then it applies the configuration, writes its status if due and sends its heartbeat
    And it watches until 10 minutes after its start, and exits 0

  Scenario: stay: false makes a run one-shot
    Given the settings file says services: stay: false
    When atsc services apply runs
    Then the run ends as soon as it has applied the configuration, written its status if due and sent its heartbeat
    And it watches for nothing

  Scenario: stay: true is the same as saying nothing, and any other value but false is refused
    Given the settings file says services: stay: true
    When atsc services apply runs
    Then the run stays as it does when the file says nothing there
    And with a value that is neither true nor false, atsc services apply starts and stops nothing, says /services/stay must be true or false, and exits 1

  Scenario: A run that stays ends by itself after ten minutes
    Given a run is staying
    When atsc services apply has applied the configuration, written its status if due and sent its heartbeat
    Then it watches until 10 minutes after its start, whatever the endpoint's clock is set to meanwhile
    And it closes its connection to @endpoint_1's atServer and exits 0

  Scenario: A run whose connection never opened does not stay
    Given the run cannot open its connection to @endpoint_1's atServer, or cannot watch the configuration
    When it has started and stopped services as the last configuration it kept asks
    Then the journal says why it does not stay, and it exits 0
    And the timer starts the next run when it would after a run that does not stay

  Scenario: A configuration change applies in seconds while a run stays
    Given a run is staying
    When @vault writes the configuration it shares with @endpoint_1
    Then the run reads the configuration from @vault's atServer, not a copy, and applies it as a new run would
    And it does so for a write that comes at any time after the run's first read began

  @forgery @impersonation
  Scenario: Only the configuration record's own notification makes a staying run read it
    Given a run is staying
    When a notification comes from another Atsign, or from @vault for another record
    Then the run does nothing

  @dos
  Scenario: Notifications cannot make a staying run busy
    Given a run is staying
    When notifications of the configuration record come faster than one every 5 seconds
    Then the run reads the configuration at most once every 5 seconds, and once after the last of them

  Scenario: A staying run sees a service change in seconds
    Given a run is staying
    When a service stops, restarts or is started by hand
    Then within 5 seconds the run starts or stops it as the configuration asks
    And it writes the status if more than the time and the totals of restarts has changed

  Scenario: A service that keeps restarting has a staying run write its status only with the heartbeat
    Given a run is staying, and systemd restarts a service over and over
    When the run looks at the services
    Then it writes the status once as the service turns failing
    And while only the totals of restarts rise, it writes the status no sooner than its next heartbeat, however often it reads the configuration
    And atsc services status shows the latest totals

  Scenario: A service that goes down again is started once for each heartbeat
    Given a run is staying and has started a service
    When it finds the service down again
    Then the status says the service is failing
    And the run starts it again with its next heartbeat, or as it next reads the configuration, and not sooner
    And a start, a restart or a stop that is refused is tried again no sooner than that either

  Scenario: A staying run that finds nothing changed writes nothing
    Given a run is staying
    When it looks at the services and nothing has changed
    Then it writes no status, and no file on the endpoint
    And with each heartbeat atsc services status shows a new time

  Scenario: A staying run sends a heartbeat every five minutes
    Given a run is staying
    When 5 minutes have passed since its last heartbeat
    Then it sends another
    And it sends none as it ends

  Scenario: A status write that fails in a staying run is tried again at the next heartbeat
    Given a run is staying and its last status write was refused or got no answer
    When it looks at the services before its next heartbeat
    Then it writes no status that differs only in its time from the one that was not accepted
    And it writes one that differs in more at once
    And at its next heartbeat it tries the write again

  Scenario: A staying run that loses its atServer goes on watching its services
    Given a run is staying
    When it can no longer reach @endpoint_1's atServer
    Then it goes on starting and stopping services as the last configuration it read asks
    And it reads the configuration again when a notification next comes, and with its next heartbeat

  Scenario: A staying run reads the configuration with every heartbeat
    Given a run is staying
    When its next heartbeat is due
    Then it first reads the configuration, whatever its last read found, and applies it as a new run would
    And as in a new run, @endpoint_1's atServer may answer from its copy

  Scenario: Stopping a staying run is clean
    Given a run is staying
    When systemd stops it
    Then it closes its connection to @endpoint_1's atServer and exits 0 within seconds
    And the services it manages keep running

  Scenario: A pass during which a stop is asked reports nothing
    Given atsc services apply is running, whether it is to stay or not
    When systemd stops the run while it is reading the configuration or looking at the services
    Then it finishes starting and stopping services, writes no status, sends no heartbeat and exits 0
    And it exits 0 too when the stop ends the write of one of its files
    And atsc services status still shows the last status kept
    And the next run finds what that one left undone, and does it

  Scenario: systemd ends a run that has not ended after fifteen minutes
    Given a run has not ended 15 minutes after its start
    Then systemd ends it, and the timer starts the next

  Scenario: The next run follows a staying run at once
    Given a run is staying and the timer is enabled
    When the run ends by itself
    Then the timer starts the next within seconds, and never a second beside it

  Scenario: A run started while another stays gives up after a minute
    Given a run is staying
    When someone runs atsc services apply by hand
    Then after 60 seconds it says that another run holds the lock, that a run that stays holds it until it ends, and that nothing was changed
    And it exits 1

  Scenario: A staying run ends when the settings file changes
    Given a run is staying
    When someone changes what the settings file holds
    Then before it next looks at the services or reads the configuration, the run says in the journal that the settings file has changed, and exits 0
    And the timer starts the next run when it is next due, up to about 6 minutes later, and that run uses the new settings

  # Status

  Scenario: The status is shared with the config Atsign
    When atsc services apply runs
    Then the status is stored as @vault:status.endpoint_1.fleet.atsc@endpoint_1

  Scenario: A run that finds nothing changed shares no status
    Given a run's status differs only in its time from the accepted status the endpoint keeps
    And that status was accepted less than four hours ago
    When the run ends
    Then it writes no status to the atServer
    And atsc services status shows this run's time

  Scenario: An unchanged status is shared again after four hours
    Given the endpoint keeps an accepted status that the atServer accepted 4 hours ago or more
    When atsc services apply runs and nothing but the time has changed
    Then it shares its status, with a new id

  Scenario: A status that has changed is shared once
    Given something other than the time of a run's status differs from the accepted status the endpoint keeps
    When the run ends
    Then it writes the status once, with a new random id
    And the endpoint keeps it as the accepted status only once the atServer accepts it

  Scenario: The first run after an install or an upgrade shares the status
    Given NoPorts was installed or upgraded, and the endpoint keeps no accepted status
    When atsc services apply runs
    Then it writes the status to the atServer

  Scenario: Another device on the same Atsign cannot change this endpoint's status
    Given a second device "endpoint_2" is enrolled on @endpoint_1 with its own device's namespaces
    And the endpoint has shared its status
    When endpoint_2 writes to @vault:status.endpoint_1.fleet.atsc@endpoint_1, and then deletes it
    Then @endpoint_1's atServer refuses both
    And the status is unchanged

  Scenario: Another device on the same Atsign cannot replace or remove the config Atsign's copy of this endpoint's status
    Given a second device "endpoint_2" is enrolled on @endpoint_1 with its own device's namespaces
    And @vault's atServer keeps a copy of the endpoint's status
    When endpoint_2 sends @vault a notification that would replace that copy, and then one that would remove it
    Then @endpoint_1's atServer refuses both
    And the copy on @vault's atServer is unchanged

  Scenario: Another device on the same Atsign cannot read this endpoint's status
    Given a second device "endpoint_2" is enrolled on @endpoint_1 with its own device's namespaces
    And the endpoint has shared its status
    When endpoint_2 reads @vault:status.endpoint_1.fleet.atsc@endpoint_1
    Then @endpoint_1's atServer refuses it
    And a listing of @endpoint_1's keys by endpoint_2 does not show the record

  Scenario: The config Atsign can read the first status a new endpoint shares, without the endpoint online
    Given the endpoint has just been enrolled through Control Center and has never shared a status
    When atsc services apply runs for the first time
    And the endpoint then goes offline
    Then @vault reads that status

  Scenario: The config Atsign reads the last status while the endpoint's atServer cannot be reached
    Given atsc services apply has shared a status, and @vault's atServer has received it
    And @endpoint_1's atServer can no longer be reached
    When @vault reads the status
    Then it reads the last status the endpoint shared, from the copy @vault's atServer keeps

  Scenario: The endpoint's status is sealed to the key its config Atsign published, and the next run cuts no new key
    Given @vault has published a namespace key at "fleet.atsc" and none for this device
    When atsc services apply runs, and then runs again with a changed status
    Then each status is sealed to @vault's key at "fleet.atsc", and @vault reads it
    And the endpoint keeps the status's content key under "endpoint_1.fleet.atsc"
    And the second run writes no new content key

  Scenario: The endpoint's own key is still the one Control Center published
    Given Control Center approved the device, having published the namespace key of "endpoint_1.fleet.atsc"
    When sshnpd and atsc services apply have each run on the endpoint
    Then the key published at "endpoint_1.fleet.atsc" is still the one Control Center published

  Scenario: atsc services and sshnpd make the endpoint's keys alike
    Given a newly approved endpoint on which sshnpd has not run
    When atsc services apply runs, and then sshnpd starts
    Then the namespace keys atsc services published for the daemon's namespaces use the key algorithms the settings file names
    And sshnpd uses those keys rather than making others

  Scenario: The endpoint never writes its status under legacy encryption
    Given @vault has published no namespace key that covers the status record
    When atsc services apply runs
    Then it writes no status
    And it says @vault has published no key for its status
    And it exits 0

  Scenario: The status reports what the endpoint is running
    When atsc services apply runs with a changed status and can reach @endpoint_1's atServer and @vault's
    Then the status on the atServer says when that run happened and which version of the configuration is running
    And for the daemon and for each tunnel it gives the state and how many restarts have been seen in total
    And it lists the configuration schemas this NoPorts build reads

  Scenario Outline: Each service is in one of three states
    Given <what happened>
    When atsc services apply runs
    Then the status says that service is "<state>"

    Examples:
      | what happened                                                                                           | state   |
      | the service is switched on, is active at the end of the run and has not restarted in the last 10 minutes | running |
      | the service is switched on and is not active at the end of the run                                       | failing |
      | the service is switched on and has restarted in the last 10 minutes                                      | failing |
      | starting, stopping or restarting the service is refused or fails                                         | failing |
      | the service is switched off and has not failed to stop                                                   | off     |

  Scenario: A service the run started is looked at again
    Given atsc services apply has started or restarted a service that has not restarted in the last 10 minutes
    When 5 seconds have passed
    Then the status says that service is "running" if systemd shows it active and its restart count has not risen, and "failing" if not
    And no status says a service is starting

  Scenario: A restart shows for ten minutes
    Given the tunnel "mqtt" is up and systemd's restart count for it has risen
    When atsc services apply runs
    Then the status says "mqtt" is failing, and its total of restarts is higher by the rise
    And a run 10 minutes or more later, with no restart in between, says "mqtt" is running, with the same total

  Scenario: With no restarts file every total starts at 0
    Given the endpoint keeps no restarts file
    When atsc services apply runs
    Then every total of restarts starts at 0 and no restart is recent, whatever systemd has already counted
    And the same holds for a service systemd could not report on in that run, when it next does

  Scenario: A tunnel that keeps stopping and restarting is reported as failing
    Given the tunnel "mqtt" stops straight after every start, and is started again each time
    When atsc services apply runs twice, 5 minutes apart
    Then the second status says "mqtt" is failing
    And it says how many restarts of "mqtt" have been seen

  Scenario: The status reports which NoPorts version is installed
    When atsc services apply runs with a changed status and can reach @endpoint_1's atServer and @vault's
    Then the status gives the version of the NoPorts package that atsc is part of

  Scenario: The status says when NoPorts was last installed or upgraded
    Given NoPorts was installed on the endpoint from its deb or rpm package
    When atsc services apply runs
    Then the status gives the time the package was installed

  Scenario Outline: An upgrade or a reinstall moves the install time
    Given the status gives the time NoPorts was installed from its <package> package
    When the package is <changed>, and atsc services apply next runs
    Then the status gives the time of that change

    Examples:
      | package | changed     |
      | deb     | upgraded    |
      | deb     | reinstalled |
      | rpm     | upgraded    |
      | rpm     | reinstalled |

  Scenario: An endpoint with no note of its install reports the version and no install time
    Given /var/lib/noports/installed is missing, or does not hold a time
    When atsc services apply runs
    Then the status gives the version of NoPorts
    And it says the install time is not known

  Scenario: The version and install time are reported when no configuration is running
    Given nothing has been stored as @endpoint_1's configuration
    When atsc services apply runs
    Then the status says the endpoint has no configuration yet
    And it gives the version of NoPorts and the time it was installed

  Scenario: Removing NoPorts removes the note of its install
    Given NoPorts was installed on the endpoint from its deb or rpm package
    When the package is removed
    Then /var/lib/noports/installed is gone

  Scenario: Anyone on the endpoint can see what should run and what does
    Given the endpoint is running version 5 of its configuration and "mqtt" is failing
    When someone runs atsc services status
    Then it shows the version and each service's state beside what the configuration asks for
    And it works with no network

  # The heartbeat

  Scenario: Each run sends one heartbeat
    Given atsc services apply can use the settings file, has taken the lock, can write its files and does not stay
    When the run ends, having reached @endpoint_1's atServer
    Then it has sent one heartbeat, after any status write, whether or not it wrote a status
    And it does so whether a configuration is in force, none is, one was turned down or it could not be read

  Scenario: The heartbeat is an unencrypted notification to the config Atsign that says which status the endpoint keeps
    When atsc services apply runs
    Then it sends a notification to @vault only, named heartbeat.endpoint_1.fleet.atsc
    And the notification is unencrypted, expires after 2 minutes and is marked ephemeral where @endpoint_1's atServer supports that
    And its value is the id in the accepted status the endpoint keeps, or it has no value when the endpoint keeps none
    And nothing but a well-formed id or no value is ever sent

  Scenario: After a status write that was not accepted, the heartbeat has no value
    Given a run's status write is refused or gets no answer
    When the run ends
    Then the endpoint keeps no accepted status
    And that run's heartbeat has no value

  Scenario: A heartbeat that cannot be sent does not fail the run
    Given the heartbeat cannot be sent to @vault
    When atsc services apply runs
    Then the journal warns, and atsc services status says, that the heartbeat was not sent to @vault, with the error as it was given
    And it exits 0, and the status record is unaffected
    And nothing sends that heartbeat again

  Scenario: An endpoint that cannot read its configuration is still alive
    Given @endpoint_1's atServer is reached and the configuration cannot be read
    When atsc services apply runs
    Then it sends the heartbeat

  Scenario: An endpoint whose config Atsign has published no key for its status still sends a heartbeat
    Given @vault has published no namespace key that covers the status record
    When atsc services apply runs
    Then it writes no status
    And it sends a heartbeat with no value

  Scenario: A run that does not run sends no heartbeat
    Given atsc services apply cannot use the settings file, or cannot take the lock
    When it is started
    Then it sends no heartbeat

  Scenario: A first run that cannot write its files fails, and shares no status and sends no heartbeat
    Given atsc services apply has not run on the endpoint before
    And @vault has shared a valid configuration with it
    And it cannot write its files in /var/lib/noports/services
    When it runs, whether it is to stay or not
    Then it says which file it could not write, and exits 1
    And it does nothing after the first file it cannot write, so it shares no status and sends no heartbeat

  Scenario: A run that finds nothing changed sends its heartbeat before it fails to write its files
    Given the endpoint keeps an accepted status less than four hours old, and nothing has changed since its last run
    And atsc services apply cannot write its files in /var/lib/noports/services
    When it runs
    Then it shares no status, and sends a heartbeat with the id in the accepted status
    And it says which file it could not write, and exits 1

  Scenario: Each heartbeat a staying run cannot send is logged
    Given a run is staying and its last heartbeat could not be sent
    When its next heartbeat cannot be sent either, for the same reason
    Then the journal warns of it again

  # Record names

  Scenario: atsc services records names the two records without the endpoint's settings
    Given the settings file has been removed
    When someone who is not root runs atsc services records
    Then it prints the two lines "config @<atsign>:config.<device>.fleet.atsc@<config>" and "status @<config>:status.<device>.fleet.atsc@<atsign>", and nothing else
    And it exits 0 without reading the settings file, opening a client, reaching the network or touching the state directory
