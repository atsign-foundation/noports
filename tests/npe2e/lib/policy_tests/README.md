# policy_tests

## Usage

```bash
dart run tests/npe2e/bin/policy_tests.dart \
    --client-atsign "@denise" \
    --daemon-atsign "@don" \
    --relay-atsign "@relay1" \
    --npp-atsign "@xavier" \
    --npp-atserver-atsign "@jeremy" \
    --root-domain "vip.ve.atsign.zone" \
    --base-directory "npe2e_policy_tests" \
    --batch-size 2
```

`--daemon-versions` picks the daemons the flow runs against: `d:current` by
default, `c:current` for the C daemon built from this checkout.
`--client-versions` picks the clients: `d:current` by default, or a release
such as `d:v5.20.0`. CI runs the flow against released and current Dart and C
daemons, one job per daemon version, and two more jobs run the client from the
highest full `v` release against the current Dart and C daemons.

`--batch-size` caps how many tests run at once, but tests that administer the
same policy atSign run one at a time whatever it says, since each one's setup
stops every other client of that atSign; a test that timed out holds its
policy atSign until its run has ended. Every npp test administers
`--npp-atsign` and every npp_atserver test `--npp-atserver-atsign`, so each
flow runs one test at a time.

The flow waits 20 seconds after each rule change, which is also the longest any
daemon reuses a policy decision, so each stage gets a fresh check.

## General Test Flow

0. Set up actors
   0a. Run `npp_atserver|npp -a <policy_atsign> -v`
   0b. Run `sshnpd -a <atsign> -p <policy_atsign> --permit-open "localhost:22"`
   0c. Tear down `npp_atserver|npp` rules

1. try a session with no rules in place for the client - verify denied
   1a. Run `npt`
   1b. Verify fail

2. try a session with rules in place for the client but not for the required
   port - verify denied
   2a. Place policy rules for @client, but for localhost:222
   2b. Run `npt --rp 22`
   2c. Verify failed because permitOpen is localhost:22 and the policy rule
       is for localhost:222 (wrong port)

3. try a session with rules in place for the client which cover the required
   port - verify permitted
   3a. Place policy rules for @client, but for localhost:22
   3b. Run `npt --rp 22`
   3c. Verify success because policy allows localhost:22 for @client, and
       sshnpd has permit open localhost:22

4. try a session where allowed by policy but restricted by daemon's permitOpen
   - verify denied
   4a. Place policy rules for @client, but for localhost:2233
   4b. Run `npt --rp 2233`
   4c. Verify fail because the policy rules are localhost:22, localhost:222,
       and lolcahost:2233, but permitOpen is only localhost:22 on sshnpd

5. Tear down `npp_atserver|npp` rules

regarding 2a, 3a, and 4a:

- depending on if we're running `npp_atserver` or `npp`, there is a different
  way of putting policy rules in place.
