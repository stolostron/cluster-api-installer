# Release Branch Management

Release branches follow the `backplane-X.Y` naming scheme. Work happens on `main`, which is fast-forwarded into the tracked backplane branches by the [FFWD from main branch](../.github/workflows/ffwd-branch.yaml) workflow. The list of branches receiving fast-forwards is kept in [.github/ffwd-branches](../.github/ffwd-branches).

## Generating a Release Branch

The **Generate Release Branch** workflow ([generate-release-branch.yaml](../.github/workflows/generate-release-branch.yaml)) automates cutting a new backplane branch. Trigger it manually from the **Actions** menu on GitHub:

1. Select **Generate Release Branch** and click **Run workflow**.
2. Enter the next version in `major.minor` form (e.g. `5.3`), and run it from `main`.

The **next version** is the version whose development will start after this one — not the version currently being developed (the *current* version). The workflow freezes the oldest tracked branch, promotes the current version, and pre-stages a branch for the one after it. For example, if `backplane-5.1` is the oldest tracked branch (and is being frozen) and `backplane-5.2` is the current version, then `5.3` is the next version: running the workflow with `5.3` freezes `5.1`, promotes `5.2` to current, and creates `backplane-5.3` as the next development target.

The workflow:

* Creates (or resets) `backplane-<next_version>` from `main` and adds it to the fast-forward targets.
* Freezes the oldest tracked branch: it goes out of scope, stops receiving fast-forwards from `main`, and is handed over to renovate for direct dependency updates.
* Promotes the highest remaining branch to the current release, which `main` then tracks.
* Opens a pull request against `main` with the resulting changes to the fast-forward target list, the chart version variables in `charts/Makefile`, and the renovate configuration.

Merge the pull request after reviewing it. Provider tracking branches are not modified; each provider updates its own target.

## Fast-Forwarding

On every push to `main`, the FFWD workflow fast-forwards each branch listed in `.github/ffwd-branches` to the pushed commit. When a branch is frozen (goes out of scope), the Generate Release Branch workflow removes it from this list, so it stays behind and diverges from `main` from that point on.
