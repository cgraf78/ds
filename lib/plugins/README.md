# Plugins

Plugins add optional session behaviors such as remote connection helpers,
sharing, or profile-specific setup.

## Conventions

- Name plugins for the feature they provide, not the machine that first needed
  them.
- Keep host-specific values in user config; plugin scripts should stay reusable.
- Prefer small functions that `bin/ds` can compose instead of monolithic hooks.
- Add example config when a plugin needs non-obvious wiring.

Add focused plugin cases to the appropriate [suite in `tests/ds/`](../../tests/README.md)
and run them with `bash tests/ds-test`. Use CI smoke coverage for behavior
that depends on external tools.
