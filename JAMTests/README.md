# Test data and version updates

## Test files

All paths below are relative to `JAMTests/`.

| Data path | Purpose | Test path |
| --- | --- | --- |
| `jamtestvectors/stf/` | Safrole, reports, assurances, accumulation and other state transitions | `Tests/JAMTests/w3f/` |
| `jamtestvectors/codec/`, `jamtestvectors/trie/`, `jamtestvectors/erasure/`, `jamtestvectors/shuffle/` | Encoding and primitives | `Tests/JAMTests/w3f/` |
| `jamtestvectors/traces/` | Full block import, including `fuzzy` and `fuzzy_light` | `Tests/JAMTests/jamtestnet/PolkajamTests.swift` |
| `fuzz/<gp-version>/<case>/` | Block import on fuzz-generated cases, checking the resulting state or rejection | `Tests/JAMTests/jamtestnet/FuzzTests.swift` |
| `javajam/` | Javajam STF and erasure coding | `Tests/JAMTests/jamtestnet/JavajamTests.swift` |
| `jamduna/` | Jamduna traces | `Tests/JAMTests/jamtestnet/JamdunaTests.swift` |
| `fuzz/crypto/ed25519/` | Crypto edge cases | `Tests/JAMTests/crypto/Ed25519Tests.swift` |

`jamtestvectors/traces/` comes from **jam-conformance/jam-test-vectors**, including its `fuzzy` and `fuzzy_light` suites. `fuzz/` contains separate cases copied from **jam-conformance/jam-fuzzing** or local fuzz runs. Updating the submodule does not update `fuzz/`.

The Swift loader uses `.w3f` for `jamtestvectors/` and `.fuzz` for `fuzz/`.

## Update released vectors

The `jamtestvectors` submodule points to [jam-conformance/jam-test-vectors](https://github.com/jam-conformance/jam-test-vectors).

Run from the boka root:

```sh
git submodule sync -- JAMTests/jamtestvectors
git -C JAMTests/jamtestvectors fetch origin <tag-or-commit>
git -C JAMTests/jamtestvectors switch --detach FETCH_HEAD
```

Replace `<tag-or-commit>` with a release tag or a chosen upstream commit SHA.

## Update copied fuzz cases

The [jam-conformance/jam-fuzzing reports guide](https://github.com/jam-conformance/jam-fuzzing/blob/main/reports/README.md) describes the trace layout and how to unpack archived versions.

1. Fetch `jam-fuzzing` separately. If the target version is archived under `reports/<gp-version>.tar.zst/`, unpack it first.
2. Copy the case directories unchanged, including available parent/genesis steps and JSON files:

   ```text
   jam-fuzzing/reports/<gp-version>/traces/<case>/
       → boka/JAMTests/fuzz/<gp-version>/<case>/
   ```

3. Keep only the current GP campaign under `fuzz/`. Remove older version directories when replacing the campaign. Keep `fuzz/crypto/` separate. Earlier campaigns remain in Git history.
4. In `FuzzTests.swift`, record the source commit, GP version, protocol configuration and number of numbered binary steps. For local runs, record the generator version and settings.
5. Update both replay test names. CI selects `v<digits>_interpreter` and `v<digits>_jit` for each mode.

If no matching fuzz reports exist:
- Use the new vectors and their bundled block-import traces.
- Remove the obsolete campaign and its replay tests together. Keep the crypto fixtures and tests.
- Add new-version tests when matching cases become available. Until then, that fuzz coverage is missing.

## Other sources

- **Javajam** (`javajamio/javajam-trace`) and **Jamduna** (`jam-duna/jamtestnet`): fetch each submodule separately and select a commit matching our GP version and configuration. Disable incompatible suites with a reason.
- **Crypto fixtures:** update independently from their source; they do not depend on a new GP fuzz corpus.
- **[paritytech/jam-m2-conformance](https://github.com/paritytech/jam-m2-conformance):** M2 test integration TBD.
