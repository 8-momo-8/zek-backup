# Keystore across devices

## What cannot travel

State an app binds to its hardware: Android Keystore keys held in a TEE or StrongBox, Play Integrity
verdicts, and biometric enrolment. A key that lives in trusted hardware never leaves the source device -
the blob is sealed by that device's keymaster, and the keystore rejects it when an app on other hardware
tries to use it (`KM_ERROR_INVALID_KEY_BLOB`, reported by keystore2 as `Error::Km(ErrorCode(-33))` during
`create_operation`).

An alias that exists but cannot be used is therefore worse off than an absent one, which the app simply
re-creates. Even so, the rows and their metadata are the app's data, so the restore imports them and says
what to expect instead of dropping them.

## Two layouts, and the device decides

Android stores app keys in one of two layouts, and a restore has to move the right one:

- **keystore2** (Android 10 and newer) keeps one row per alias in `/data/misc/keystore/persistent.sqlite`.
- **keystore1** (Android 9 and older, and builds that still run the v1 daemon) keeps one file per key under
  `/data/misc/keystore/user-N`, named `<uid>_USRPKEY_<alias>` with a `<uid>_chr_<alias>` characteristics
  companion.

Rows are readable only by keystore2 and files only by keystore1, so the layout is asked of the database
rather than guessed from the version string: `zek doctor` prints `database=present schema=keystore1|keystore2`.

| snapshot | device | what restore does |
| --- | --- | --- |
| keystore2 | keystore2 | merges the app's key rows - every blob, metadata, parameter and grant row - under the installed UID |
| keystore1 | keystore1 | copies the app's key files and renames the UID inside each name |
| either | same layout, another device | imports the keys under the installed UID, warns that the blobs may be rejected when the app uses them, and regenerates the encrypted preferences under a key this device creates; `--keystore-if-same-instance` keeps them archived instead |
| keystore1 | keystore2 | reports that the snapshot's files are in a format keystore2 cannot read; the encrypted preferences are still re-wrapped |
| keystore2 | keystore1 | reports that the snapshot's rows cannot be imported, and stops before touching the live keystore |

Both refusals still end on a real screen, because the app re-creates the keys it owns - the same thing it
does after signing in on new hardware.

## Device identity

The tool identifies the key hardware by identity, not by build fingerprint: `sha256(Settings.Secure
android_id)` is generated once per device, survives OS updates, and is cleared by the same factory reset
that clears the keystore, so it follows the key material's lifetime on every Android version.

- `zek doctor` prints it as `instance=`.
- Backups record it in the snapshot note as `keystore_instance=`.
- Matching identity means imported blobs are used as they are. Differing identity means the keys are still
  imported and the keystore-encrypted preferences are regenerated under a key this device creates.
- Two containers built from the same image report different instance hashes, so a copy between them is
  treated as foreign key hardware even when the build fingerprint is identical.
- Snapshots written before the instance was recorded fall back to the build-identity note.

## Encrypted preferences

`EncryptedSharedPreferences` (written by `androidx.security`) is the case the tool carries across hardware
itself.

At backup, the engine becomes the app's UID, unwraps the file's Tink key sets with the app's own keystore
key, and records them in the snapshot's `keystore_prefs/` directory using the same compression and
encryption as the data archives - because what is recorded is key material rather than ciphertext.

At restore those recorded keys are re-wrapped under a key belonging to the target device: created under the
recorded alias when the app has not run yet, and replaced when the row the snapshot merged names a key this
device cannot actually use - starting a cipher with it is what proves that. Preference names use AES-SIV and
values use AES-GCM, both under the Tink keys inside the key set, so replacing only the wrapping key leaves
every stored value readable. The file is rewritten in place, so the app reads the values it restored instead
of starting again at its sign-in screen.

Detection is by the marker `androidx.security` writes, so plain preference files are never touched. A file no
recorded key can reach is set aside as `<name>.zek-foreign-key` - kept on disk rather than deleted - and
`--keep-encrypted-prefs` leaves the files exactly as restored.

Getting this right needed measuring, because a bare `app_process` has no keystore access at all: an app's
keystore key is visible only to a process running as that app's UID, the framework's keystore provider is not
registered for a process started this way, and on current Android that provider lists no `Cipher` service even
though its AES/GCM class is present in the framework. Releases before keystore2 store each key as a file and
refuse to hand out a `KeyStore` to a process with no `Application`. The engine now registers the provider and
its service, reads both key layouts, and drops to the app's UID for the crypto.

## When the app keeps its own store

Some apps keep their own keystore-like store on disk, opened with a key alias of their own rather than through
a keystore row. That state is not a keystore row, so importing the rows does not carry it. `--skip-path` exists
for exactly this: name the app's paths (shell globs allowed) and every match is renamed to `*.zek-skipped` after
restore and kept on disk, which lets the app re-create its own device registration instead of failing on state
that belongs to the source device.

## Reporting

When the target ends up holding fewer of the app's keystore keys than the snapshot recorded, restore reports
both counts, because the keys it does not hold cannot be carried and the app has to re-establish that part of
its state - usually by signing in again.

## Measured bugs that were in the way

- A real keystore1 device writes `<uid>_USRPKEY_...` files, not the `*_<uid>.der` names the copy looked for,
  so it silently moved nothing.
- The key count used for reporting read only keystore2 rows, so a keystore1 backup claimed the app had no keys
  at all.

Both are fixed, and the engine's own self-test asserts all four directions (`ok`, `snapshot-v1`, `target-v1`,
`both-v1`) on whatever runtime it runs on.
