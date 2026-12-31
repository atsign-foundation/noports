Feature: The NoPorts package retries a daemon that cannot run every five minutes, not every three seconds

  sshnpd.service restarts the daemon 3 seconds after it stops, so that a
  daemon that lost its network or its atServer comes back by itself. A daemon
  that cannot run as installed (its options and /etc/noports/sshnpd.yaml do
  not resolve, or the user its unit names does not exist) is not restarted at
  once: it fails, says why, and is started again every 5 minutes until it
  runs or something stops it. A daemon its atServer refuses still exits with
  status 1 and restarts every few seconds.

  The deb and rpm packages ship the sshnpd, npt@ and atsc-apply units with the
  placeholder `User=1000`. The package names uid 1000's account where the host
  has one; otherwise the installer (universal.sh, Control Center's
  provisioning script, or the operator) names the user. An install or an
  upgrade enables sshnpd and starts the installed version; when the upgrade
  ends, sshnpd is enabled. Only removing the package leaves it stopped and
  disabled. The first upgrade from 6.0.1 or earlier runs the old package's
  script, which stops and disables sshnpd before the new package puts it
  back; if that upgrade is interrupted in between, sshnpd stays disabled.

  This covers the unit the package installs in /lib/systemd/system, which
  universal.sh also installs there, with its retry timer, when it installs
  from the release archive as root on a systemd host. A unit of the same name
  in /etc/systemd/system replaces it and gets none of this. universal.sh from
  6.0.1 or earlier, given a newer archive with --local, installs the unit
  without the timer, and a daemon that cannot run is then not retried. The
  unit and the retry timer are not configuration files, and the package
  changes no shipped byte of any configuration file.

  Races: the package manager's lock lets one install or upgrade run at a
  time. atsc-apply.timer or the retry timer can start sshnpd while the package
  is being installed or upgraded; a start of a daemon that cannot run fails in
  the same way, whoever starts it. A retry that meets /etc/noports/sshnpd.yaml
  part-written fails, and the next one reads the finished file. On an upgrade
  the package starts sshnpd on an endpoint whose services configuration wants
  it off, until the next "atsc services apply" stops it, as at a boot; with no
  usable config-atsign, apply cannot run and sshnpd stays up until the endpoint
  is set up again. Only root and the services user (through the polkit rule)
  can start or stop the unit, and only root can enable it.
  Replay: nothing here is received from another party.
  DoS: the endless restart loop, and the journal it fills, is the defect fixed
  here. A daemon that cannot run costs one start every 5 minutes. Writing the
  configuration or the unit's user needs root already; a user from a network
  directory that cannot be looked up at boot is retried like any other.
  Forgery and impersonation: no Atsign acts here; the user the units run as
  comes from root-owned files. On a host that has a uid 1000, the package
  gives that account, as in 6.0.1: sshnpd and the tunnels running as it; the
  right to start, stop, restart and reset-failed sshnpd and the tunnels; and
  ownership of /var/lib/noports/services. It holds them until someone names
  another user.

  Scenario Outline: A daemon whose configuration does not resolve is retried every 5 minutes
    Given the NoPorts deb or rpm package is installed on a systemd host
    And the user sshnpd's override names exists
    And /etc/noports/sshnpd.yaml <shape>
    When sshnpd.service starts
    Then sshnpd prints the error and where to find its usage, and exits with status 78
    And systemd does not start it again 3 seconds later
    And systemd starts it again 5 minutes later, and every 5 minutes after that

    Examples:
      | shape                                               |
      | names no Atsign                                     |
      | names an Atsign but no manager and no policy Atsign |
      | is not valid YAML                                   |
      | names an Atsign that is not valid                   |
      | names a manager Atsign that is not valid            |
      | names a root server that is not valid               |

  Scenario: After a reboot an unconfigured daemon is still retried every 5 minutes
    Given sshnpd.service is enabled
    And the user sshnpd's override names exists
    And /etc/noports/sshnpd.yaml names no Atsign
    When the host boots
    Then sshnpd starts once and exits with status 78
    And systemd starts it again every 5 minutes

  Scenario: Once configured, the daemon runs after a restart and at every boot
    Given an unconfigured sshnpd.service that has failed with status 78
    When the operator names its Atsign and a manager or policy Atsign in /etc/noports/sshnpd.yaml and runs "sudo systemctl restart sshnpd"
    Then sshnpd runs
    And it is started again at the next boot

  Scenario: Once configured, the daemon runs within 5 minutes without a restart
    Given an unconfigured sshnpd.service that has failed with status 78
    When the operator names its Atsign and a manager or policy Atsign in /etc/noports/sshnpd.yaml
    Then sshnpd runs within 5 minutes
    And nothing starts it again while it runs

  Scenario: Stopping a failed daemon ends its retries
    Given sshnpd.service has failed with status 78 and its next retry is due
    When root runs "systemctl stop sshnpd"
    Then the command exits with 0
    And sshnpd is not started again until something starts it

  Scenario: A services configuration that turns sshnpd off ends a failed daemon's retries
    Given sshnpd.service has failed with status 78 and its next retry is due
    And the endpoint's services configuration says sshnpd is off
    When "atsc services apply" runs
    Then sshnpd is not started again

  Scenario Outline: A daemon that could run later keeps retrying every 3 seconds
    Given /etc/noports/sshnpd.yaml names its Atsign and a manager or policy Atsign
    And <condition>
    When sshnpd.service starts
    Then sshnpd exits with status 1
    And systemd starts it again 3 seconds after it exits

    Examples:
      | condition                                 |
      | the keys file it names does not exist yet |
      | the atDirectory cannot be reached         |

  Scenario: A daemon whose user does not exist is retried every 5 minutes
    Given sshnpd.service.d/override.conf names a user the host does not have
    When sshnpd.service starts
    Then systemd fails it with status 217/USER and does not start it again 3 seconds later
    And systemd starts it again every 5 minutes
    And once that user exists, sshnpd runs within 5 minutes without a restart

  Scenario: Installing on a host that lacks the daemon's user says how to name one
    Given sshnpd.service.d/override.conf names a user the host does not have (the shipped "User=1000" on a host with no uid 1000)
    And /etc/noports/sshnpd.yaml names its Atsign and a manager or policy Atsign
    When the NoPorts deb or rpm package is installed or upgraded
    Then the install prints "NoPorts: sshnpd has no user to run as on this host. Name the user that holds its keys with: sudo /usr/lib/noports/set-services-user.sh <user>, then run: sudo systemctl restart sshnpd"
    And it does not print "there is no user 1000"
    And it does not print "atsc services apply cannot manage units"
    And the sshnpd, npt@ and atsc-apply overrides are unchanged

  Scenario: Installing on a host with user 1000 gives that user the services
    Given the host has a user 1000
    And the sshnpd, npt@ and atsc-apply overrides say "User=1000"
    When the NoPorts deb or rpm package is installed
    Then sshnpd, the npt@ tunnels and atsc-apply run as that user
    And sshnpd.service.d/override.conf, the npt@ and atsc-apply overrides and the polkit rule name that user's account

  Scenario: Installing on an unconfigured host says what to do next
    Given the user sshnpd's override names exists
    And the "atsign:" setting in /etc/noports/sshnpd.yaml has no value
    When the NoPorts deb or rpm package is installed or upgraded
    Then the install prints "NoPorts: sshnpd is not configured yet. Name its Atsign and a manager or policy Atsign in /etc/noports/sshnpd.yaml, then run: sudo systemctl restart sshnpd"

  Scenario: Installing on an unconfigured host that lacks the daemon's user prints both lines, the user first
    Given sshnpd.service.d/override.conf names a user the host does not have
    And the "atsign:" setting in /etc/noports/sshnpd.yaml has no value
    When the NoPorts deb or rpm package is installed or upgraded
    Then the install prints "NoPorts: sshnpd has no user to run as on this host. Name the user that holds its keys with: sudo /usr/lib/noports/set-services-user.sh <user>"
    And then "NoPorts: sshnpd is not configured yet. Name its Atsign and a manager or policy Atsign in /etc/noports/sshnpd.yaml, then run: sudo systemctl restart sshnpd"

  Scenario: The install says nothing about configuration when the yaml names an Atsign, though the daemon may still fail
    Given /etc/noports/sshnpd.yaml names an Atsign but no manager and no policy Atsign
    When the NoPorts deb or rpm package is installed or upgraded
    Then the install does not print "sshnpd is not configured yet"
    And sshnpd exits with status 78 and is retried every 5 minutes

  Scenario: Naming the services user names the daemon's user too
    Given sshnpd.service.d/override.conf says "User=1000"
    When root runs "/usr/lib/noports/set-services-user.sh npsvc"
    Then sshnpd.service.d/override.conf says "User=" and npsvc's uid
    And every other line of it is unchanged
    And the npt@ and atsc-apply overrides say the same, and the polkit rule names npsvc
    And sshnpd keeps running as the user it started as until it is restarted

  Scenario Outline: Naming the services user refuses a daemon override it cannot change
    Given sshnpd.service.d/override.conf <state>
    When root runs "/usr/lib/noports/set-services-user.sh npsvc"
    Then it exits non-zero, naming sshnpd.service.d/override.conf
    And it changes no file

    Examples:
      | state               |
      | has no User= line   |
      | does not exist      |

  Scenario: Naming a services user leaves the daemon's settings file alone and says how to check the daemon
    Given /etc/noports/sshnpd.yaml is owned by root and "npsvc" cannot read it
    When set-services-user.sh names "npsvc", whose account sshnpd's override does not already name
    Then sshnpd's, the npt@ tunnels' and atsc-apply's units name npsvc
    And /etc/noports/sshnpd.yaml keeps its owner, group and mode
    And the script prints one line saying to restart sshnpd and check it with "systemctl status sshnpd"

  Scenario: The tarball installer gives the settings file its group before it names the services user
    Given a host where the tarball installer set up sshnpd for "alice"
    When the installer is run again for "carol"
    Then /etc/noports/sshnpd.yaml has carol's group before the services user is named
    And sshnpd, running as carol, can read it

  Scenario Outline: An upgrade leaves a configured daemon enabled and running the new version
    Given a configured host with sshnpd enabled and running from the <format> package of <old>
    When the package manager upgrades NoPorts to a newer <format> package
    Then sshnpd is enabled and running the newer version
    And the package manager asks nothing about a configuration file

    Examples:
      | format | old                                   |
      | rpm    | a version with this fix               |
      | rpm    | 6.0.1 or earlier                      |
      | deb    | a version with this fix               |
      | deb    | 6.0.1 or earlier                      |

  Scenario: During an upgrade from a version with this fix sshnpd keeps running until the new version restarts it
    Given a configured host with sshnpd enabled and running from a deb or rpm package with this fix
    When the package manager upgrades NoPorts
    Then sshnpd is stopped only when the new package restarts it

  Scenario: An upgrade stops the restart loop of a host that was never configured
    Given a host installed with the 6.0.1 deb or rpm package and never configured, with sshnpd restarting every 3 seconds
    When the package manager upgrades NoPorts
    Then sshnpd is enabled, has failed with status 78 (or 217/USER when its user does not exist), and is retried every 5 minutes
    And the install prints the line of "Installing on an unconfigured host says what to do next"

  Scenario: An upgrade enables a daemon the operator had disabled
    Given a configured host where root ran "systemctl disable --now sshnpd"
    When the package manager upgrades NoPorts
    Then sshnpd is enabled and running the newer version

  Scenario: An upgrade leaves a masked daemon masked and succeeds
    Given a host where root ran "systemctl mask --now sshnpd"
    When the package manager upgrades NoPorts
    Then the upgrade succeeds
    And sshnpd is still masked and is not running

  Scenario Outline: Removing the package stops and disables the daemon
    Given a host with sshnpd enabled and <state>
    When the package manager removes NoPorts
    Then sshnpd is stopped and disabled
    And "systemctl --failed" does not list sshnpd

    Examples:
      | state                  |
      | running                |
      | failed with status 78  |

  Scenario: A daemon universal.sh installed from the release archive is retried every 5 minutes
    Given universal.sh installed sshnpd from the release archive as root on a systemd host
    And /etc/noports/sshnpd.yaml names no Atsign
    When sshnpd.service starts
    Then sshnpd exits with status 78
    And systemd does not start it again 3 seconds later
    And systemd starts it again 5 minutes later, and every 5 minutes after that

  Scenario: universal.sh installs from an archive that has no retry timer
    Given a release archive from 6.0.1 or earlier
    When universal.sh installs sshnpd from it with --local as root on a systemd host
    Then the install succeeds and installs no retry timer

  Scenario: An upgrade ends a run of atsc services apply that the old version started
    Given a configured host with sshnpd running, on which a run of atsc services apply is staying
    When the package manager upgrades NoPorts
    Then the run is asked to stop, and ends, before the install time is noted and before sshnpd and the tunnels are restarted
    And atsc-apply.service has not failed
