## What this changes

<!-- One or two sentences. If it fixes an issue, link it. -->

## Why

<!-- The problem this solves, or the behaviour it makes possible. -->

## Checks

- [ ] `./scripts/check.sh` passes (gofmt, vet, tests, shell syntax, integration tests)
- [ ] `bash -n install.sh uninstall.sh deploy/install.sh deploy/scripts/*.sh` passes
- [ ] If a unit, timer or installer step changed, the matching test in `scripts/` was
      updated or extended
- [ ] Documentation and `--help` text describe the new behaviour, if it is user-visible

## Compatibility

- [ ] Existing installations keep working: configuration keys, policy files,
      certificates, service names and the `/network-config` contract are unchanged
      (or the migration is described below and is reversible)
- [ ] Nothing new is required on the server for an update

## Notes for reviewers

<!-- Anything that needs a live server or infrastructure to verify, and what
     could not be checked here. -->
