# Greed

## Versions and releases

- Versions started at 1.0. A small update adds 0.0.1 (1.0 to 1.0.1), a medium one adds 0.1 (1.0.1 to 1.1), a major one adds 1.0 (1.1 to 2.0).
- Before tagging, add the version's section to `CHANGELOG.md` (`## X.Y` then what changed, written for someone who uses the apps, not a list of commits). It is published as the text of the release, and a tag without one fails. `scripts/release-notes.sh X.Y` prints what will be published.
- The changelog says what changed and how to use it. No notes about what was or was not tested, on a real phone or anywhere else.
- A release is a pushed tag `vX.Y` or `vX.Y.Z` on a commit that is on `main`: `git tag -a v1.0.1 -m "Greed 1.0.1" && git push origin v1.0.1`. The `build` workflow then attaches the unsigned IPA, the Mac zip and `SHA256SUMS.txt` to a GitHub release. The version in the apps and file names comes from the tag.
- When a change is pushed that the owner will want on the phone or the Mac, tag it with the next version by that rule, and say which size of update it was taken to be.
- After tagging, check the release exists and carries both files before saying it is out.

## Before a push

- `make test` and `make mac-test` must pass. A change to the phone app also needs `make ipa`, and a look at it in the iOS simulator if it changes what is on screen.
- The IPA is unsigned on purpose. The owner re-signs and installs it; do not sign it or install it on a device.
