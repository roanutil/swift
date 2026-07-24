// RUN: %target-typecheck-verify-swift

// Regression test: a `do`/`catch` whose body contains a throwing result-builder
// closure used to crash the constraint solver with
//   Assertion failed: (sites.size() >= potentialThrowSites.size()),
//   function replaySolution
// once `do`/`catch` thrown-error-type inference became active in the default
// language mode. When the solver splits the expression into independent
// components (SplitterStep) and merges their partial solutions, each component
// contributes its own disjoint set of potential throw sites, so a replayed
// solution's throw sites are not a prefix of the ones already recorded.

@resultBuilder
struct TupleBuilder {
  static func buildBlock<T1>(_ t1: T1) -> T1 { t1 }
  static func buildBlock<T1, T2>(_ t1: T1, _ t2: T2) -> (T1, T2) { (t1, t2) }
}

func tuplify<T>(_ cond: Bool, @TupleBuilder body: (Bool) throws -> T) rethrows {}

enum BuilderError: Error { case boom }

func throwingResultBuilderClosureInDoCatch() {
  do {
    try tuplify(true) { c in
      "ready to throw"
      throw BuilderError.boom
    }
  } catch BuilderError.boom {
    // ok, matches the concrete inferred error type
  } catch {
    // exhaustive
  }
}
