// RUN: %target-typecheck-verify-swift

// The caught error type of a `do`/`catch` without an explicit `throws` clause
// is inferred from the `do` body. This inference must behave the same whether
// the `do`/`catch` appears directly in a function body or inside a closure,
// and it does NOT require the experimental FullTypedThrows feature.

enum E1: Error { case a, b }
enum E2: Error { case c }

func f1() throws(E1) {}
func f2() throws(E2) {}
func g() throws {}

func takeE1(_: E1) {}
func takeAnyError(_: any Error) {}

func apply(_ body: () -> Void) { body() }

// Baseline: in a function body, `error` is inferred as the concrete type 'E1'.
func inFunctionBody() {
  do {
    try f1()
  } catch {
    takeE1(error) // ok
  }
}

// The same must hold when the `do`/`catch` is inside a closure.
func inClosureArgument() {
  apply {
    do {
      try f1()
    } catch {
      takeE1(error) // ok
    }
  }
}

// ... and for a closure assigned to a variable.
let closureVariable: () -> Void = {
  do {
    try f1()
  } catch {
    takeE1(error) // ok
  }
}

// Two different typed errors widen to 'any Error'.
func mixedErrorsInClosure() {
  apply {
    do {
      try f1()
      try f2()
    } catch {
      takeE1(error) // expected-error {{cannot convert value of type 'any Error' to expected argument type 'E1'}}
      takeAnyError(error) // ok
    }
  }
}

// An untyped `throws` call yields 'any Error'.
func untypedThrowsInClosure() {
  apply {
    do {
      try g()
    } catch {
      takeE1(error) // expected-error {{cannot convert value of type 'any Error' to expected argument type 'E1'}}
      takeAnyError(error) // ok
    }
  }
}

// Pattern-matching against the concrete inferred type works inside a closure.
func patternMatchInClosure() {
  apply {
    do {
      try f1()
    } catch .a {
    } catch {
      takeE1(error) // ok
    }
  }
}

// Nested closures each infer their own `do`/`catch` error type.
func nestedClosures() {
  apply {
    apply {
      do {
        try f1()
      } catch {
        takeE1(error) // ok
      }
    }
  }
}

// A non-throwing body: the catch is unreachable, but the pattern still
// type-checks as 'any Error' for source compatibility.
func nonThrowingBodyInClosure() {
  apply {
    do {
    } catch { // expected-warning {{'catch' block is unreachable because no errors are thrown in 'do' block}}
      takeAnyError(error) // ok
    }
  }
}
