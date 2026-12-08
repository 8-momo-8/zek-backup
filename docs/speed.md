# Speed

A run is dominated by how many times the engine process is started, not by how much data moves: a single
engine start costs 470-650 ms on the reference device, while copying an 80 MB APK takes 178 ms and tarring
the app's whole data tree takes 443 ms. Everything here was measured on a phone (Android 16) and two
containers with real apps, and every speed change had to produce identical output to be kept.

## How the speed is achieved

- **Few engine starts.** Everything the engine can answer in one start is answered in one start: a
  `package-info` call carries the package facts and, with `--with-keystore`, the keystore layout for the
  same uid; `keystore-prefs --files` unwraps or re-wraps a whole directory of encrypted preference files
  in one start; `versions` and `snapshots-scan` answer for many packages at once. A backup of the bank
  app costs three engine starts in total; an app without encrypted preferences costs two. Answers are
  cached in files - per package, per database and uid - so a second question, or a question from a
  `$( )` subshell, costs nothing.
- **The system tools move the bytes.** `gzip`, `zstd` and a plain copy go straight to the system binary
  or `tar`; the engine's codec runs only when encryption is on. The same compression the engine measured
  at 436 ms costs about 20 ms with the system tool.
- **Buckets run concurrently.** The data, device-protected, external, OBB, media and keystore trees are
  archived - and on restore, extracted - at the same time, so the wall time of a run is the slowest
  bucket instead of the sum of all buckets. Each job reports through a marker file inside the snapshot
  directory, and a job that dies without writing one fails the run.
- **One pass over lists.** Digests for a whole trace list are one `sha256sum` call - 97 files in 20 ms,
  against 539 ms hashed one file at a time. Licence detection reads every dex once with a single
  alternation instead of two passes per dex name, and the state hints scan their candidate files with one
  `grep` over the directory instead of one per file.
- **A restore skips provably redundant work.** When the installed APK files are byte for byte the
  snapshot's (names and digests from one batched `sha256sum` per side - 208 ms for an 80 MB pair), the
  reinstall and the pre-install compatibility check are skipped; the reinstall itself costs 4.5 s.

## What a run costs

Measured with the current build on the phone (Android 16):

| | time |
| --- | --- |
| bank-app backup (105 MB APK, all data buckets, keystore) | 7.7 s |
| bank-app restore over an existing install | 10.1 s |
| small-app backup | 5.8 s |

On an Android 13 container the same class of app backs up in 3.0-3.4 s and restores in 2.6 s.

The data is not the limit. What is left in a default run is process spawning and the default forensic
trace, which adds about 1.4 s to a backup.

## One optimisation that was measured and dropped

Running the engine as one process per command, with the questions sent over a fifo instead of a fresh
`app_process` each time, removed four of the five starts but made the phone slower: backup went from
12.3 s to 13.3 s and restore from 10.5 s to 11.0 s, with both modes run back to back on the same build.
A resident ART process costs about what its starts save; only the container's restore improved
(2.6 s -> 2.3 s), which does not pay for the regression everywhere else. It was removed rather than
kept on belief.

## Same results, measured

The speed work never changed what a snapshot is:

- archive entry lists identical across builds (Android 13 container: `94` data / `7` device-protected /
  `3` external / `5` keystore entries; Android 11 container: `149 / 5 / 3 / 24`),
- extracted trees compare clean under `diff -rq`,
- snapshot metadata differs only in `backupDate`.
