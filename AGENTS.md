# Repository instructions

## Finishing a task

- After every task that changes this repository, commit the task's changes and push the commits to the branch's remote.
- Build MX Gesture with `make app`. Quit all running MX Gesture instances gracefully and wait for them to exit. Replace the existing app in Applications with `build/MX Gesture.app`, then launch the installed copy and verify it is running. Use the existing install location, which is `~/Applications/MX Gesture.app` on Hannes's Mac.

## Versions and releases

- For intermediate builds, display `<latest-release-version>-<commits-since-tag>` as the app version. Use the latest release tag reachable from the commit being built, omit the tag's leading `v`, and count commits with `git rev-list --count <tag>..HEAD` when building `HEAD`. For example, `1.0-35` means 35 commits after release `1.0`. Set the displayed version in the built app before final signing.
- For a release, use the release version without a commit-count suffix. Create an annotated `v<version>` Git tag on the release commit and push it to the remote. Publish a GitHub Release for that tag on `inndevs/mx-gesture` and attach the packaged macOS app.
