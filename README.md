# lts-watch

This branch only holds an automatic submitter for [Left to Solve](https://lefttosolve.com).
The fork's working copy of `open-math-agents` is on `main`.

Every 5 minutes, `.github/workflows/lts-watch.yml` runs `.lts/watch.sh`. When a statement listed in `.lts/problems.txt` is merged upstream, the script submits the proof prepared for it. The proofs are encrypted until they are sent.
