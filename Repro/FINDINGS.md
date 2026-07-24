# Typed-throws `do`/`catch` inference inside closures — investigation

**Branch:** `fix-typed-throws-docatch-in-closure`
**Date:** 2026-07-24
**Status:** Investigation complete. The code changes on this branch are a
*candidate* fix that is **not mergeable as-is** (see "Why this can't just be
fixed" below). This document is the deliverable.

---

## 1. Symptom

A `do`/`catch` whose body calls a function declared with typed throws
(`throws(ClientError)`) should catch the error with its concrete type
(`ClientError`). This works when the `do`/`catch` is written directly in a
function body, but **fails when the same `do`/`catch` is written inside a
closure** — there the caught `error` is widened to `any Error`:

```
error: cannot convert value of type 'any Error' to expected argument type 'ClientError'
```

The original report used swift-composable-architecture / swift-dependencies,
but none of that is relevant; the trigger is purely *closure vs. function body*.

## 2. Minimal reproduction (no dependencies)

Both files use only shipped, default-mode typed-throws syntax
(`throws(E)` — SE-0413, available without any experimental flag).

### `broken.swift` — fails to compile

```swift
enum ClientError: Error {
  case empty
}

func setup() throws(ClientError) {}

func want(_ e: ClientError) {}

func run() {
  let closure: () -> Void = {
    do {
      try setup()
    } catch {
      want(error)   // ❌ error is inferred as `any Error`, not `ClientError`
    }
  }
  closure()
}
```

```
$ swiftc -typecheck broken.swift
broken.swift:12:12: error: cannot convert value of type 'any Error' to expected argument type 'ClientError'
```

### `working.swift` — compiles cleanly

Byte-for-byte identical except the `do`/`catch` is **not** wrapped in a closure:

```swift
enum ClientError: Error {
  case empty
}

func setup() throws(ClientError) {}

func want(_ e: ClientError) {}

func run() {
  do {
    try setup()
  } catch {
    want(error)     // ✅ error is correctly inferred as `ClientError`
  }
}
```

## 3. Root cause

There are **two independent implementations** of "what type does the `catch`
binding get," and they diverge when the experimental `FullTypedThrows` feature
is off (the default):

| Context | Path | Behavior (feature off) |
|---|---|---|
| Function body | `TypeChecker::catchErrorType` — `lib/Sema/TypeCheckEffects.cpp:5106`, via `lib/Sema/TypeCheckStmt.cpp:2014` | ✅ Infers the concrete thrown type (`ClientError`) |
| Inside a closure | `ConstraintSystem::getCaughtErrorType` — `lib/Sema/ConstraintSystem.cpp:527`, via `lib/Sema/CSSyntacticElement.cpp` (`visitCaseStmt`) | ❌ Hard-returns `any Error` |

A `do`/`catch` in a plain function body is checked by the statement checker,
which types the catch pattern via the **effect-based** `TypeChecker::catchErrorType`
(not gated behind the feature). A `do`/`catch` inside a **multi-statement
closure** is solved as a syntactic element of the enclosing constraint system,
so its catch-pattern type comes from the **constraint-system**
`getCaughtErrorType`, which bails to `any Error` when `FullTypedThrows` is off:

```cpp
// lib/Sema/ConstraintSystem.cpp  (getCaughtErrorType, before this branch's edits)
if (!ctx.LangOpts.hasFeature(Feature::FullTypedThrows))
  return ctx.getErrorExistentialType();      // ← forces `any Error` in a closure
```

The inference below that line is further dead code because the throw-site
recorder (`recordPotentialThrowSite`, `lib/Sema/ConstraintSystem.cpp:469`) is
gated on the same feature.

Confirmed empirically: building the compiler from source and typechecking
`broken.swift` with `-enable-experimental-feature FullTypedThrows` makes it
compile. That flag is exactly what unlocks the working inference in the closure
path.

## 4. Why this can't just be fixed (the important part)

This is **not an oversight bug** — it is a **deliberately deferred, unimplemented
feature.** SE-0413 (Typed Throws) was accepted and shipped in Swift 6, but the
type-inference portion was removed before release. From the current proposal:

> "the originally accepted version of this proposal included type inference
> changes intended for Swift 6.0 that were behind the upcoming feature flag
> `FullTypedThrows`. These type inference changes **did not get implemented in
> Swift 6.0, and have therefore been removed from this proposal and placed into
> 'Future Directions'** so they can be revisited once implemented."

The deferred work is exactly closure / `do`-`catch` thrown-type inference, and
it was postponed partly for **source compatibility**:

> a closure like `{ throw CatError.asleep }` would shift from inferred `throws`
> to inferred `throws(CatError)` … To prevent source compatibility breaks, this
> feature was postponed.

In-tree corroboration: `test/stmt/typed_throws.swift` places **all** closure
`do`/`catch` inference tests under `// REQUIRES: swift_feature_FullTypedThrows`,
and even references one of the tracking issues by name (`// issue-77718`).

## 5. What a naive gate-flip does — full test suite results

The changes committed on this branch relax the `FullTypedThrows` gates so the
constraint-system path infers `do`/`catch` types like the effects path, and fix
a genuine latent `replaySolution` crash the inference exposed. `broken.swift`
then compiles, `working.swift` still compiles, and a 401-test targeted suite
passes.

But the **full suite (13,189 tests)** run against the from-source compiler
reveals the approach is unsafe. Result: **12,424 passed, 22 failed.** A baseline
built from pristine `main` shows **19 of the 22 are pre-existing/environmental**
(CAS/caching, reflection, SIL-optimizer, SourceKit module-cache, benchmark
tooling, stdlib runtime on the macOS 26.5 host). **3 are regressions caused by
the gate-flip:**

1. **`attr/ApplicationMain/attr_main_dynamicMemberLookup.swift` — crash.**
   `recordPotentialThrowSite` calls `getStartLoc()` on a **null AST anchor**
   produced by the synthesized `@main` entry point; the old early-return
   shielded this. *(Fixable with a null-anchor guard.)*

2. **`stdlib/ErrorBridged.swift` — spurious type error.**
   `do { throw e } catch let e as NSError {} catch {}` in a closure now reports
   *"thrown expression type 'any Error' cannot be converted to error type
   'NSError'"*. Cause: the effects checker's `removeErasureToExistentialError`
   (`lib/Sema/TypeCheckEffects.cpp:892`) is **also** gated on `FullTypedThrows`,
   so a bare `throw` stays `any Error` there while the constraint system inferred
   a concrete type. **This is precisely the source-compatibility break the
   proposal cites.** *(Workaround: make `ExplicitThrow` sites contribute
   `any Error` when the feature is off.)*

3. **`PerformanceHints/untyped-throws.swift` — duplicate diagnostic.**
   The untyped-throws performance hint is emitted **twice** for a throwing
   closure. Bisected to the `recordPotentialThrowSite` gate-move, which now runs
   `lookupCatchNode` / catch-node resolution in default mode. *(Not resolved.)*

Each layer un-gated surfaced another piece of the same unfinished machinery —
which is the concrete demonstration of why the feature is gated.

## 6. Conclusion & recommendation

- The closure `do`/`catch` gap is a **known, intentionally-unimplemented part of
  SE-0413** (`FullTypedThrows`, Future Directions), held back for source
  compatibility. It is tracked by existing issues (see references).
- A gate-flip PR is **not appropriate**: it partially enables deferred work and
  reintroduces the exact source-compatibility break the proposal deferred, plus
  a crash and a duplicate-diagnostic regression.
- A proper fix means **completing the `FullTypedThrows` inference** (closure
  thrown-type inference + `throw`-statement inference, with the source-compat
  story handled), which is a larger, evolution-tracked effort — not a local
  patch.
- The durable deliverables from this investigation are this document, the
  minimal reproduction above, and the root-cause mapping to
  `getCaughtErrorType` / `recordPotentialThrowSite` /
  `removeErasureToExistentialError`. These are worth attaching to the tracking
  issues below.

## 7. References

- SE-0413: Typed throws — https://github.com/swiftlang/swift-evolution/blob/main/proposals/0413-typed-throws.md
- "Where is FullTypedThrows?" (Swift Forums) — https://forums.swift.org/t/where-is-fulltypedthrows/72346
- Issue #75260 — do/catch rethrow infers `any Error` instead of concrete — https://github.com/swiftlang/swift/issues/75260
- Issue #76165 — closure typed-throws inference — https://github.com/swiftlang/swift/issues/76165
- Issue #77718 — typed-throws inference in async closures (referenced in `test/stmt/typed_throws.swift`) — https://github.com/swiftlang/swift/issues/77718

## Appendix: relevant source locations

- `lib/Sema/ConstraintSystem.cpp:527` — `ConstraintSystem::getCaughtErrorType` (constraint-system path; gated)
- `lib/Sema/ConstraintSystem.cpp:469` — `ConstraintSystem::recordPotentialThrowSite` (throw-site recorder; gated)
- `lib/Sema/TypeCheckEffects.cpp:5106` — `TypeChecker::catchErrorType` (effect-based path; not gated)
- `lib/Sema/TypeCheckEffects.cpp:886` — `removeErasureToExistentialError` (gated; the source-compat lever)
- `lib/Sema/TypeCheckStmt.cpp:2014` — function-body catch-pattern typing
- `lib/Sema/CSSyntacticElement.cpp` — `visitCaseStmt` (closure catch-pattern typing)
- `lib/Sema/CSSolver.cpp:406` — `replaySolution` throw-site accounting (latent crash fixed on this branch)
- `include/swift/Basic/Features.def:352` — `EXPERIMENTAL_FEATURE(FullTypedThrows, false)`
