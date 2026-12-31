# Test scripts

Every script that tests or measures something in this repository, what it proves, and how it is run. The Swift test targets are in [testing](05-testing.md); this is the index of what is *not* a Swift test.

| Script | What it proves | Run it | Needs | Part of `make check` |
|---|---|---|---|---|
| [`ci/layers.sh`](../ci/layers.sh) | That `PurchaseCore`'s layers hold: a Domain or Port file names nothing above it, every file names its layer, and Core imports no Apple UI or store framework. Every Swift file under the directory, however deep. | `make layers` | A POSIX shell, `grep`, `find` | Yes |
| [`ci/layers-test.sh`](../ci/layers-test.sh) | That `ci/layers.sh` catches what it is there to catch: 33 small source trees, the clean ones passing and each violation failing with its reason. An import in every spelling, a name at the end of a line, a file in a subfolder, and a directory with nothing in it. | `make layers-test` | The same | Yes |
| [`ci/release-check-refusals.sh`](../ci/release-check-refusals.sh) | That `swift package release-check` refuses what it cannot check, where it once printed "clean": an unknown argument, a flag given twice or with no value, one app without the other, an app that is not there, and a Mach-O file `nm` cannot read. | `make release-check-refusals` | The Swift toolchain (`swift`, `nm`, `strings`) | Yes |
| [`Plugins/ReleaseCheck`](../Plugins/ReleaseCheck/ReleaseCheck.swift) | That the simulated store is in a debug build and absent from a release one, of the package and of a built app ([release safety](07-release-safety.md)). | `make release-check`; `swift package release-check --app <Release .app> --debug-app <Debug .app>` | The Swift toolchain; for an app, both builds | Yes, both forms |

Each script's header says what it does, how to run it, what it needs and where its results go. Results go to stdout; none of them writes anything into the repository, and the two test scripts work in a temporary directory they remove.

The measurements against real StoreKit are Swift tests hosted by an app, not scripts. `Demo/Tests/RealOfferLengthTests.swift` measures how long an offer's first period runs, from `Demo/OfferLengths.storekit`, a file of its own that no scheme sells from; `habitRebuyWithAutoRenewOff` in `RealSubscriptionTests.swift` measures the plan held bought again with auto-renew off. The rest: `spike/` (how each was measured, and what was found, in [spike/README.md](../spike/README.md)) and `Demo/Tests` (`make integration`, `make integration-ios`, `make ui-tests`).
