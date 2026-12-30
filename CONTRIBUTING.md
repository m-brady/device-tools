# Contributing

Issues and pull requests are welcome: bug reports, fixes for new Xcode or iOS versions,
new scripts, and better docs.

- Run the tests before you open a pull request. None of them needs a simulator; see
  "Tests" in the README.
- Add a test for a change to `bin/sim`, `bin/emu`, `android/` or `skills/ios/scripts/sim-remote.sh`.
- A new field in the usage log goes at the end: readers take fields by position.
- Don't rename the lock, lease, queue, companion stamp or log paths without a
  migration: every copy of `sim` that a user runs must agree on them.
- Keep one Mac's or one app's facts out of the code: a Mac's go in the config file, an
  app's in its own project.
- Keep the scripts on the Python standard library.

By contributing, you agree that your contribution is licensed under the MIT License in
[LICENSE](LICENSE).
